# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# manage_targets.ps1 - OEM (Cloud Control) target / agent management via emcli.
# Behaviour-equivalent to manage_targets.sh. Dot-sources oracle-dba-common helpers.
#
# Actions: list | add | sync | relocate | remove   (see manage_targets.sh header)
# Routing: emcli is a HOST-boundary tool (no SQLcl MCP path). Repository reads for
# idempotency go through dba_ai_conn. emcli must already be logged in out-of-band
# (wallet-backed). NEVER accepts a password on argv/env.
#
# Usage:
#   manage_targets.ps1 list   [-TargetType TYPE] [-Agent AGENT]
#   manage_targets.ps1 add     -Name NAME -Type TYPE -TargetHost HOST [-Props "k=v;.."] --execute
#   manage_targets.ps1 sync    -Agent AGENT[:PORT] --execute
#   manage_targets.ps1 relocate -Name NAME -Type TYPE -ToAgent AGENT --execute
#   manage_targets.ps1 remove  -Name NAME -Type TYPE --execute
#
# 19c & 23ai: emcli verbs are EM-version-driven, identical against either repo DB.

param(
    [Parameter(Position = 0)][ValidateSet('list', 'add', 'sync', 'relocate', 'remove', '-h', '--help')]
    [string]$Action = '',
    [string]$Name,
    [string]$Type,
    [string]$TargetHost,
    [string]$Props,
    [string]$Agent,
    [string]$ToAgent,
    [string]$TargetType,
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
  manage_targets.ps1 list   [-TargetType TYPE] [-Agent AGENT]
  manage_targets.ps1 add     -Name NAME -Type TYPE -TargetHost HOST [-Props "k=v;.."] --execute
  manage_targets.ps1 sync    -Agent AGENT[:PORT] --execute
  manage_targets.ps1 relocate -Name NAME -Type TYPE -ToAgent AGENT --execute
  manage_targets.ps1 remove  -Name NAME -Type TYPE --execute
T2: --dry-run is DEFAULT (prints the emcli plan, changes nothing). --execute to act.
emcli must already be logged in out-of-band (wallet). No credentials on argv.
"@ | ForEach-Object { [Console]::Error.WriteLine($_) }
}

if ($Action -in @('', '-h', '--help')) {
    Show-Usage
    if ($Action -eq '') { exit $script:EX_USAGE } else { exit $script:EX_OK }
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OEM target/agent management via emcli ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

$Task = "targets-$Action"

# Reject plaintext-credential patterns.
$probe = @($Name, $Type, $TargetHost, $Props, $Agent, $ToAgent) -join ' '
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
function Test-TargetExists { param([string]$N, [string]$T) try { & $EmcliBin get_targets -targets="${N}:${T}" *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }
function Test-AgentExists  { param([string]$A) try { & $EmcliBin get_targets -targets="${A}:oracle_emd" *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }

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
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'listing OEM targets (read-only)'
        if ($TargetType) { Invoke-Emcli -EmcliArgs @('get_targets', "-targets=$TargetType", '-format=name:csv') }
        elseif ($Agent)  { Invoke-Emcli -EmcliArgs @('get_targets', "-targets=${Agent}:oracle_emd", '-format=name:csv') }
        else             { Invoke-Emcli -EmcliArgs @('get_targets', '-format=name:csv') }
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'target listing complete'
        exit $script:EX_OK
    }

    'add' {
        Require-Arg '-Name' $Name; Require-Arg '-Type' $Type; Require-Arg '-TargetHost' $TargetHost
        Confirm-Session
        if (Test-TargetExists -N $Name -T $Type) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
                -Extra @{ target = $Name; type = $Type } -Msg 'target already managed; nothing to add (idempotent noop)'
            exit $script:EX_OK
        }
        $plan = "$EmcliBin add_target -name=`"$Name`" -type=`"$Type`" -host=`"$TargetHost`""
        if ($Props) { $plan += " -properties=`"$Props`"" }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $plan")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ target = $Name } -Msg 'dry-run: printed add_target plan; changed nothing'
            exit $script:EX_OK
        }
        $a = @('add_target', "-name=$Name", "-type=$Type", "-host=$TargetHost")
        if ($Props) { $a += "-properties=$Props" }
        Invoke-Emcli -EmcliArgs $a
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; target = $Name } -Msg 'add_target failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'target now managed' -ScriptBlock {
            if (-not (Test-TargetExists -N $Name -T $Type)) { throw 'target not visible after add' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'targets_added' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $Name; type = $Type } -Msg 'target added to monitoring'
        exit $script:EX_OK
    }

    'sync' {
        Require-Arg '-Agent' $Agent
        Confirm-Session
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin resyncAgent -agent=`"$Agent`"  (or 'emcli sync' for a ping)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ agent = $Agent } -Msg 'dry-run: printed agent resync plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('resyncAgent', "-agent=$Agent")
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; agent = $Agent } -Msg 'agent resync failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'agent still registered' -ScriptBlock {
            if (-not (Test-AgentExists -A $Agent)) { throw 'agent not visible after resync' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'agents_resynced' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ agent = $Agent } -Msg 'agent resynced'
        exit $script:EX_OK
    }

    'relocate' {
        Require-Arg '-Name' $Name; Require-Arg '-Type' $Type; Require-Arg '-ToAgent' $ToAgent
        Confirm-Session
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin relocate_targets -dest_agent=`"$ToAgent`" -target_name=`"$Name`" -target_type=`"$Type`" -copy_from_src")
            [Console]::Error.WriteLine('[dry-run] (reversible: relocate back to the source agent to undo)')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ target = $Name; to_agent = $ToAgent } -Msg 'dry-run: printed relocate plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('relocate_targets', "-dest_agent=$ToAgent", "-target_name=$Name", "-target_type=$Type", '-copy_from_src')
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; target = $Name } -Msg 'relocate_targets failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'target still managed after relocate' -ScriptBlock {
            if (-not (Test-TargetExists -N $Name -T $Type)) { throw 'target not visible after relocate' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'targets_relocated' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $Name; to_agent = $ToAgent } -Msg 'target relocated (reverse by relocating back)'
        exit $script:EX_OK
    }

    'remove' {
        Require-Arg '-Name' $Name; Require-Arg '-Type' $Type
        Confirm-Session
        if (-not (Test-TargetExists -N $Name -T $Type)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ target = $Name } -Msg 'target not managed; nothing to remove (idempotent noop)'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("[dry-run] would run: $EmcliBin delete_target -name=`"$Name`" -type=`"$Type`"")
            [Console]::Error.WriteLine("[dry-run] (reversible: re-add with 'manage_targets.ps1 add -Name $Name -Type $Type -TargetHost <host> --execute')")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ target = $Name } -Msg 'dry-run: printed delete_target plan; changed nothing'
            exit $script:EX_OK
        }
        Invoke-Emcli -EmcliArgs @('delete_target', "-name=$Name", "-type=$Type")
        if ($script:LastEmcliRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; target = $Name } -Msg 'delete_target failed'
            exit $script:EX_GENERAL
        }
        if (Test-TargetExists -N $Name -T $Type) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; target = $Name } -Msg 'target still present after delete'
            exit $script:EX_POSTCHECK
        }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'targets_removed' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $Name } -Msg 'target removed from monitoring (re-add to reverse)'
        exit $script:EX_OK
    }
}
