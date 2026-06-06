# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# manage_template.ps1 - OEM (Cloud Control) monitoring template management via emcli.
# Behaviour-equivalent to manage_template.sh. Dot-sources oracle-dba-common helpers.
#
# Actions: list | export | create | apply | delete   (see manage_template.sh header)
# A monitoring template is a reusable set of metrics/thresholds APPLIED to targets.
# All mutating actions are reversible/re-runnable (delete<->create, apply baseline).
#
# Routing: emcli is a HOST-boundary tool (no SQLcl MCP path). Repository reads for
# idempotency go through dba_ai_conn. emcli must already be logged in out-of-band
# (wallet-backed). NEVER accepts a password on argv/env.
#
# Usage:
#   manage_template.ps1 list   [-TargetType TYPE]
#   manage_template.ps1 export -Name NAME -Type TYPE -File C:\path\tmpl.xml --execute
#   manage_template.ps1 create -Name NAME -Type TYPE -File C:\path\tmpl.xml --execute
#   manage_template.ps1 apply  -Name NAME -Targets "t1:type;t2:type" [-Copy] --execute
#   manage_template.ps1 delete -Name NAME --execute
#
# 19c & 23ai: emcli template verbs are EM-version-driven, identical against either repo DB.

param(
    [Parameter(Position = 0)][ValidateSet('list', 'export', 'create', 'apply', 'delete', '-h', '--help')]
    [string]$Action = '',
    [string]$Name,
    [string]$Type,
    [string]$File,
    [string]$Targets,
    [string]$TargetType,
    [switch]$Copy,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'oem'
$Tier  = 'T2'
$EmcliBin = if ($env:ODB_EMCLI_BIN) { $env:ODB_EMCLI_BIN } else { 'emcli' }

function Show-Usage {
    @"
Usage:
  manage_template.ps1 list   [-TargetType TYPE]
  manage_template.ps1 export -Name NAME -Type TYPE -File C:\path\tmpl.xml --execute
  manage_template.ps1 create -Name NAME -Type TYPE -File C:\path\tmpl.xml --execute
  manage_template.ps1 apply  -Name NAME -Targets "t1:type;t2:type" [-Copy] --execute
  manage_template.ps1 delete -Name NAME --execute
T2: --dry-run is DEFAULT (prints the emcli plan, changes nothing). --execute to act.
emcli must already be logged in out-of-band (wallet). No credentials on argv.
  -Copy : apply with replace/copy semantics (template overwrites target settings).
"@ | ForEach-Object { [Console]::Error.WriteLine($_) }
}

if ($Action -in @('', '-h', '--help')) {
    Show-Usage
    if ($Action -eq '') { exit $script:EX_USAGE } else { exit $script:EX_OK }
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OEM monitoring template management via emcli ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

$Task = "template-$Action"

# Reject plaintext-credential patterns.
$probe = @($Name, $Type, $File, $Targets) -join ' '
if ($probe -match '.+/.+@' -or $probe -match '(?i)(password|passwd)=' -or $probe -match '(?i)identified by ') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext credential pattern in argument; emcli must use a wallet-backed session'
    exit $script:EX_SECRET
}

if (-not (Get-Command $EmcliBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg "emcli binary '$EmcliBin' not found on PATH"
    exit $script:EX_CONNECT
}

function Invoke-Emcli {
    param([string[]]$EmcliArgs)
    $out = & $EmcliBin @EmcliArgs 2>&1
    $script:LastEmcliRc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
}
function Test-EmcliSession { try { & $EmcliBin sync *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }
function Test-TemplateExists {
    param([string]$N)
    try { $out = & $EmcliBin list_templates 2>&1 | Out-String } catch { return $false }
    return ($out -match "(^|[\s`"])$([regex]::Escape($N))([\s`"]|`$)")
}

function Require-Arg { param([string]$FlagName, [string]$Value)
    if (-not $Value) { [Console]::Error.WriteLine("ERROR: $FlagName required for action '$Action'"); Show-Usage; exit $script:EX_USAGE } }

function Confirm-Session {
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'emcli session active' -ScriptBlock {
        if (-not (Test-EmcliSession)) { throw 'no active emcli session' }
    }
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_PRECHECK } -Msg "no active emcli session; run 'emcli login' (wallet) out of band first"
        exit $script:EX_PRECHECK
    }
}

switch ($Action) {
    'list' {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'listing OEM monitoring templates (read-only)'
        if ($TargetType) { Invoke-Emcli -EmcliArgs @('list_templates', "-target_type=$TargetType") }
        else             { Invoke-Emcli -EmcliArgs @('list_templates') }
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'template listing complete'
        exit $script:EX_OK
    }

    'export' {
        Require-Arg '-Name' $Name; Require-Arg '-Type' $Type; Require-Arg '-File' $File
        Confirm-Session
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin export_template -name=`"$Name`" -target_type=`"$Type`" -output_file=`"$File`"")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ template = $Name } -Msg 'dry-run: printed export_template plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('export_template', "-name=$Name", "-target_type=$Type", "-output_file=$File")
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; template = $Name } -Msg 'export_template failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'exported template file exists' -ScriptBlock {
            if (-not (Test-Path -LiteralPath $File) -or (Get-Item -LiteralPath $File).Length -le 0) { throw 'export file missing/empty' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'templates_exported' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ template = $Name; file = $File } -Msg 'template exported (definition saved for re-create)'
        exit $script:EX_OK
    }

    'create' {
        Require-Arg '-Name' $Name; Require-Arg '-Type' $Type; Require-Arg '-File' $File
        Confirm-Session
        if (-not (Test-Path -LiteralPath $File) -or (Get-Item -LiteralPath $File -ErrorAction SilentlyContinue).Length -le 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK; file = $File } -Msg 'template XML file not found / empty'
            exit $script:EX_PRECHECK
        }
        if (Test-TemplateExists -N $Name) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ template = $Name } -Msg 'template already exists; nothing to create (idempotent noop)'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin create_template -input_file=template:`"$File`" -name=`"$Name`" -target_type=`"$Type`"")
            [Console]::Error.WriteLine("[dry-run] (reversible: 'manage_template.ps1 delete -Name $Name --execute' removes it)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ template = $Name } -Msg 'dry-run: printed create_template plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('create_template', "-input_file=template:$File", "-name=$Name", "-target_type=$Type")
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; template = $Name } -Msg 'create_template failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'template now exists' -ScriptBlock {
            if (-not (Test-TemplateExists -N $Name)) { throw 'template not visible after create' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'templates_created' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ template = $Name; type = $Type } -Msg 'template created (delete to reverse)'
        exit $script:EX_OK
    }

    'apply' {
        Require-Arg '-Name' $Name; Require-Arg '-Targets' $Targets
        Confirm-Session
        if (-not (Test-TemplateExists -N $Name)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK; template = $Name } -Msg 'template does not exist; create/import it first'
            exit $script:EX_PRECHECK
        }
        $copyMode = if ($Copy) { 'true' } else { 'false' }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin apply_template -name=`"$Name`" -targets=`"$Targets`" -copy_mode=$copyMode")
            [Console]::Error.WriteLine('[dry-run] (reversible: apply a baseline/previous template to the same targets to revert)')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ template = $Name } -Msg 'dry-run: printed apply_template plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('apply_template', "-name=$Name", "-targets=$Targets", "-copy_mode=$copyMode")
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; template = $Name } -Msg 'apply_template failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'template still present after apply' -ScriptBlock {
            if (-not (Test-TemplateExists -N $Name)) { throw 'template not visible after apply' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'templates_applied' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ template = $Name } -Msg 'template applied (re-apply a baseline template to revert)'
        exit $script:EX_OK
    }

    'delete' {
        Require-Arg '-Name' $Name
        Confirm-Session
        if (-not (Test-TemplateExists -N $Name)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ template = $Name } -Msg 'template not present; nothing to delete (idempotent noop)'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin delete_template -name=`"$Name`"")
            [Console]::Error.WriteLine("[dry-run] (reversible: re-create from exported XML via 'manage_template.ps1 create -Name $Name -Type <type> -File <xml> --execute')")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ template = $Name } -Msg 'dry-run: printed delete_template plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('delete_template', "-name=$Name")
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; template = $Name } -Msg 'delete_template failed'
            exit $script:EX_GENERAL
        }
        if (Test-TemplateExists -N $Name) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; template = $Name } -Msg 'template still present after delete'
            exit $script:EX_POSTCHECK
        }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'templates_deleted' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ template = $Name } -Msg 'template deleted (re-create from exported XML to reverse)'
        exit $script:EX_OK
    }
}
