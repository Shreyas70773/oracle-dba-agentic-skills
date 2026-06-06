# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# manage_blackout.ps1 - OEM (Cloud Control) blackout management via emcli.
# Behaviour-equivalent to manage_blackout.sh. Dot-sources oracle-dba-common helpers.
# Blackouts are inherently REVERSIBLE (create <-> stop). emcli must be logged in
# out-of-band (wallet). No credentials on argv.
#
# Usage:
#   manage_blackout.ps1 list
#   manage_blackout.ps1 create -Name NAME -Targets "t1:type;t2:type" [-Reason "R"] [-Duration HH:MM | -Indefinite] --execute
#   manage_blackout.ps1 stop   -Name NAME --execute
#
# 19c & 23ai: emcli blackout verbs are EM-version-driven; identical on either repo DB.

param(
    [Parameter(Position = 0)][ValidateSet('list', 'create', 'stop', '-h', '--help')]
    [string]$Action = '',
    [string]$Name,
    [string]$Targets,
    [string]$Reason = 'Planned maintenance (oracle-dba-oem)',
    [string]$Duration,
    [switch]$Indefinite,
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
  manage_blackout.ps1 list
  manage_blackout.ps1 create -Name NAME -Targets "t1:type;t2:type" [-Reason "R"] [-Duration HH:MM | -Indefinite] --execute
  manage_blackout.ps1 stop   -Name NAME --execute
T2: --dry-run is DEFAULT (prints the emcli plan, changes nothing). --execute to act.
emcli must already be logged in out-of-band (wallet). No credentials on argv.
"@ | ForEach-Object { [Console]::Error.WriteLine($_) }
}

if ($Action -in @('', '-h', '--help')) { Show-Usage; if ($Action -eq '') { exit $script:EX_USAGE } else { exit $script:EX_OK } }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OEM blackout management via emcli ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

$Task = "blackout-$Action"

$probe = @($Name, $Targets, $Reason) -join ' '
if ($probe -match '.+/.+@' -or $probe -match '(?i)(password|passwd)=' -or $probe -match '(?i)identified by ') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext credential pattern in argument'
    exit $script:EX_SECRET
}
if (-not (Get-Command $EmcliBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "emcli binary '$EmcliBin' not found on PATH"
    exit $script:EX_CONNECT
}

function Invoke-Emcli { param([string[]]$EmcliArgs)
    $out = & $EmcliBin @EmcliArgs 2>&1; $script:LastEmcliRc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ } }
function Test-EmcliSession { try { & $EmcliBin sync *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }
function Test-BlackoutExists { param([string]$N) try { & $EmcliBin get_blackouts -name="$N" *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }
function Test-BlackoutActive {
    param([string]$N)
    try { $out = & $EmcliBin get_blackouts -name="$N" 2>&1 | Out-String } catch { return $false }
    return ($out -match '(?i)Started|In Effect')
}
function Require-Arg { param([string]$FlagName, [string]$Value)
    if (-not $Value) { [Console]::Error.WriteLine("ERROR: $FlagName required for action '$Action'"); Show-Usage; exit $script:EX_USAGE } }
function Confirm-Session {
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'emcli session active' -ScriptBlock {
        if (-not (Test-EmcliSession)) { throw 'no active emcli session' } }
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg "no active emcli session; run 'emcli login' (wallet) out of band first"
        exit $script:EX_PRECHECK
    }
}

switch ($Action) {
    'list' {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'listing OEM blackouts (read-only)'
        Invoke-Emcli -EmcliArgs @('get_blackouts')
        exit $script:EX_OK
    }
    'create' {
        Require-Arg '-Name' $Name; Require-Arg '-Targets' $Targets
        Confirm-Session
        if (Test-BlackoutActive -N $Name) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ blackout = $Name } -Msg 'blackout already active; nothing to create (idempotent noop)'
            exit $script:EX_OK
        }
        $a = @('create_blackout', "-name=$Name", "-add_targets=$Targets", "-reason=$Reason")
        if ($Indefinite) { $a += '-schedule=duration:-1' }
        elseif ($Duration) { $a += "-schedule=duration:$Duration" }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin $($a -join ' ')")
            [Console]::Error.WriteLine("[dry-run] (reversible: 'manage_blackout.ps1 stop -Name $Name --execute' ends it early)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ blackout = $Name } -Msg 'dry-run: printed create_blackout plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs $a
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; blackout = $Name } -Msg 'create_blackout failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'blackout now exists' -ScriptBlock {
            if (-not (Test-BlackoutExists -N $Name)) { throw 'blackout not visible after create' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'blackouts_created' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ blackout = $Name } -Msg 'blackout created/started (stop to reverse)'
        exit $script:EX_OK
    }
    'stop' {
        Require-Arg '-Name' $Name
        Confirm-Session
        if (-not (Test-BlackoutActive -N $Name)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ blackout = $Name } -Msg 'blackout not active; nothing to stop (idempotent noop)'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin stop_blackout -name=`"$Name`"")
            [Console]::Error.WriteLine("[dry-run] (reversible: re-create with 'manage_blackout.ps1 create ...' to re-blackout)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ blackout = $Name } -Msg 'dry-run: printed stop_blackout plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('stop_blackout', "-name=$Name")
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; blackout = $Name } -Msg 'stop_blackout failed'
            exit $script:EX_GENERAL
        }
        if (Test-BlackoutActive -N $Name) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; blackout = $Name } -Msg 'blackout still active after stop'
            exit $script:EX_POSTCHECK
        }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'blackouts_stopped' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ blackout = $Name } -Msg 'blackout stopped (monitoring resumed)'
        exit $script:EX_OK
    }
}
