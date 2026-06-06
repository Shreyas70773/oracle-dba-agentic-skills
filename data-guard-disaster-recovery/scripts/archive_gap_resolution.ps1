# TIER: T1/T2 | OBSERVE+REVERSIBLE | detect=T1 read-only ; nudge=T2 (--dry-run default ; --execute to act)
#
# Archive / redo gap detection + (reversible) resolution for Oracle 19c & 23ai, EE,
# Data Guard. Run this ON THE STANDBY. Behaviour-equivalent to archive_gap_resolution.sh.
#
#   detect   (T1) report any gaps + FAL config. Read-only.
#   nudge    (T2) reversible: stop then restart Redo Apply so the standby re-requests
#            missing redo via FAL. No data destroyed. --dry-run default.
#
# NOT here (T3 -> references/runbooks.md#archive-gap-manual):
#   manual RMAN restore/catalog of missing archived logs; incremental-SCN roll-forward.
#
# In-DB SQL runs through SQLcl dba_ai_conn (wallet). No SYSDBA default, no plaintext.
#
# Usage:
#   .\archive_gap_resolution.ps1 detect
#   .\archive_gap_resolution.ps1 nudge [--execute]
#
# Exit codes: see _common conventions.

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

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 26 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('detect','nudge')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected detect|nudge).")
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

function Read-GapState {
    param([string]$Task)
    return (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/archive_gap_detect.sql" | Out-String)
}
function Get-Kv {
    param([string]$Text, [string]$Key)
    $m = [regex]::Match($Text, "KEYVAL $([regex]::Escape($Key))=(\S+)")
    if ($m.Success) { return $m.Groups[1].Value } else { return $null }
}

# ============================ DETECT (T1) ==================================
if ($Subcommand -eq 'detect') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'detect archive/redo gaps (read-only)'
    if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task 'gap-detect' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
        exit $script:EX_CONNECT
    }
    $out = Read-GapState -Task 'gap-detect'
    Write-Output $out
    $gaps = Get-Kv -Text $out -Key 'gap_count'
    Emit-Metric -Skill $Skill -Task 'gap-detect' -Tier $Tier -DryRun $false -Key 'archive_gap_count' -Value ($(if ($gaps) { $gaps } else { 'NULL' }))
    Write-LogEvent -Skill $Skill -Task 'gap-detect' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ gaps = ($(if ($gaps) { $gaps } else { 'NULL' })) } -Msg 'gap detection reported'
    exit $script:EX_OK
}

# ============================ NUDGE (T2) ===================================
$Tier = 'T2'
$Task = 'gap-nudge'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'nudge gap auto-resolution (restart apply) ; --dry-run default ; --execute to act'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$out  = Read-GapState -Task $Task
$role = Get-Kv -Text $out -Key 'database_role'
$gaps = Get-Kv -Text $out -Key 'gap_count'
$fal  = Get-Kv -Text $out -Key 'fal_server'

if ($role -ne 'PHYSICAL' -and $role -notmatch '(?i)STANDBY') {
    [Console]::Error.WriteLine("ERROR: 'nudge' must run on a PHYSICAL STANDBY (role reported: $($role)).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK; role = $role } -Msg 'not a standby'
    exit $script:EX_PRECHECK
}

if (-not $gaps -or $gaps -eq '0') {
    [Console]::Error.WriteLine('[noop] no archive gap detected (gap_count=0); apply machinery is healthy.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ gaps = 0 } -Msg 'no gap; idempotent no-op'
    exit $script:EX_OK
}

[Console]::Error.WriteLine("Detected gap_count=$gaps ; fal_server=$($(if ($fal) { $fal } else { 'UNSET' }))")
if (-not $fal -or $fal -eq 'UNSET') {
    [Console]::Error.WriteLine('WARNING: fal_server is not set - automatic FAL fetch may not work. Restarting')
    [Console]::Error.WriteLine('         apply re-requests redo via log_archive_config; if the gap persists,')
    [Console]::Error.WriteLine('         escalate to references/runbooks.md#archive-gap-manual (T3).')
}

$stopSql  = 'ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;'
$startSql = 'ALTER DATABASE RECOVER MANAGED STANDBY DATABASE DISCONNECT FROM SESSION USING CURRENT LOGFILE;'

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would run on dba_ai_conn (standby), in order -----')
    [Console]::Error.WriteLine($stopSql)
    [Console]::Error.WriteLine($startSql)
    [Console]::Error.WriteLine('(reversible: this restarts Redo Apply so the standby re-requests missing redo via FAL)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ gaps = $gaps } -Msg 'dry-run preview; --execute to restart apply and nudge FAL'
    exit $script:EX_OK
}

$rc = Connect-Db -Skill $Skill -Task $Task -Sql $stopSql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'could not cancel managed recovery'
    exit $script:EX_GENERAL
}
$rc = Connect-Db -Skill $Skill -Task $Task -Sql $startSql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'could not restart managed recovery'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'Redo Apply (MRP) running after nudge' -ScriptBlock {
    $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM v`$managed_standby WHERE process LIKE 'MRP%' AND status IN ('APPLYING_LOG','WAIT_FOR_LOG','WAIT_FOR_GAP');" | Out-String)
    if ($o -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'MRP not running after nudge' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ gaps_before = $gaps } -Msg 'apply restarted; FAL re-requesting missing redo (monitor with detect)'
exit $script:EX_OK
