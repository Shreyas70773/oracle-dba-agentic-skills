# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# active_data_guard.ps1 - Enable or disable Active Data Guard (real-time query) on a
# PHYSICAL STANDBY for Oracle 19c & 23ai, EE. Behaviour-equivalent to
# active_data_guard.sh. Reversible + idempotent:
#   enable   -> OPEN READ ONLY + real-time Redo Apply (Active Data Guard)
#   disable  -> back to classic MOUNTED + managed recovery
# In-DB statements run through the SQLcl saved connection dba_ai_conn (wallet).
#
#   --dry-run (DEFAULT) connect, report current role/open-mode, change NOTHING.
#   --execute           precheck (role=PHYSICAL STANDBY) -> apply -> postcheck.
#
# This only toggles the open mode + apply of an EXISTING standby (Data Guard fully
# supports reversing it). It is NOT a switchover/failover/rebuild. The DEEP setup
# guidance lives in references/runbooks.md#active-dg.
#
# LICENSING: Active Data Guard is a separately licensed EE option. Confirm licensing
# before --execute. This script warns; it does not enforce licensing.
#
# Secrets: wallet only. No SYSDBA, no plaintext. 19c & 23ai: identical statements.
#
# Usage:
#   .\active_data_guard.ps1 enable  [--execute]
#   .\active_data_guard.ps1 disable [--execute]

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'data-guard'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 40 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('enable','disable')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected enable|disable).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# Reject any unknown remaining argument (parity with the .sh unknown-argument guard).
foreach ($a in $Rest) {
    if ($a -ne '--execute' -and $a -ne '--dry-run') {
        [Console]::Error.WriteLine("ERROR: unknown argument '$a'")
        Show-Usage
        exit $script:EX_USAGE
    }
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "Active Data Guard $Subcommand ; --dry-run default ; --execute to act"

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Subcommand -eq 'enable') {
    $SqlFile = "$SqlDir/active_dg_enable.sql"
    $Task    = 'adg-enable'
    $Desired = 'READ ONLY WITH APPLY'
    [Console]::Error.WriteLine('********************************************************************************')
    [Console]::Error.WriteLine('LICENSING: Active Data Guard (real-time query on an OPEN standby) is a separately')
    [Console]::Error.WriteLine('           licensed EE option. Confirm your site is licensed BEFORE --execute.')
    [Console]::Error.WriteLine('********************************************************************************')
} else {
    $SqlFile = "$SqlDir/active_dg_disable.sql"
    $Task    = 'adg-disable'
    $Desired = 'MOUNTED'
}

function Get-CurrentState {
    $q = "SET HEADING OFF`nSELECT 'ROLE='||database_role||' OPEN='||open_mode FROM v`$database;"
    return (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] current state -----')
    try { [Console]::Error.WriteLine((Get-CurrentState)) } catch { }
    [Console]::Error.WriteLine("----- [dry-run] would run: @$SqlFile  (target open_mode -> $Desired) -----")
    [Console]::Error.WriteLine('(idempotent: if already in the target state, the action is a no-op; fully reversible)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg "dry-run preview; --execute to $Subcommand Active Data Guard"
    exit $script:EX_OK
}

# Precheck: role must be PHYSICAL STANDBY.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'role is PHYSICAL STANDBY' -ScriptBlock {
    $out = Get-CurrentState
    if ($out -notmatch 'ROLE=PHYSICAL STANDBY') { throw 'not a physical standby' }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('ERROR: this database is not a PHYSICAL STANDBY; refusing to toggle Active Data Guard.')
    exit $rc
}

$rc = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "Active Data Guard $Subcommand failed"
    exit $script:EX_GENERAL
}

# Postcheck: open_mode reached target.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "open_mode is $Desired" -ScriptBlock {
    $out = Get-CurrentState
    if ($out -notmatch [regex]::Escape("OPEN=$Desired")) { throw 'open mode did not reach target' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key "active_dg_$Subcommand" -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target_open_mode = $Desired } -Msg "Active Data Guard $Subcommand complete and verified"
exit $script:EX_OK
