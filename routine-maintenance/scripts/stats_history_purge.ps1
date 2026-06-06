# TIER: T2 | REVERSIBLE-BY-POLICY | purge optimizer stats history older than retention
#
# stats_history_purge.ps1 - Purge optimizer stats history / manage its retention on
# Oracle 19c & 23ai (EE; single_instance / Data Guard). Behaviour-equivalent to
# stats_history_purge.sh. Runs sql/stats_history_purge.sql through the SQLcl saved
# connection dba_ai_conn (wallet) via Connect-Db. Run on PRIMARY.
#
# WHY T2 (reversible-by-policy): the stats HISTORY is the rollback buffer behind
# DBMS_STATS.RESTORE_TABLE_STATS. Purging removes only the ability to restore stats older
# than retention; CURRENT stats are untouched. The SQL never purges inside the window.
# Idempotent: nothing older than the floor -> no-op. Dry-run is DEFAULT.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials.
#
# Options:
#   -Action purge|set-retention   default purge
#   -RetentionDays N              default 31
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [ValidateSet('purge','set-retention')][string]$Action = 'purge',
    [int]$RetentionDays = 31,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'stats-history-purge'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 20 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}
if ($RetentionDays -lt 0) {
    [Console]::Error.WriteLine('ERROR: -RetentionDays must be a non-negative integer.')
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'optimizer stats-history purge / retention ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($script:ODB_DRY_RUN) {
    if ($Action -eq 'set-retention') {
        [Console]::Error.WriteLine("----- [dry-run] would set stats-history retention to ${RetentionDays}d (no-op if already set) -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would PURGE stats history older than ${RetentionDays}d (never inside the window; no-op if nothing older) -----")
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ action = $Action; retention_days = $RetentionDays } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'stats-history retention readable' -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'RET='||DBMS_STATS.GET_STATS_HISTORY_RETENTION FROM dual;"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'RET=-?\d') { throw 'stats-history retention not readable' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ action = $Action; retention_days = $RetentionDays } -Msg 'applying stats-history action'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE STATS_ACTION=$Action`nDEFINE STATS_RETENTION_DAYS=$RetentionDays`n@$SqlDir/stats_history_purge.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'stats_history_purge.sql failed'
    exit $script:EX_GENERAL
}

if ($Action -eq 'set-retention') {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "stats-history retention now ${RetentionDays}d" -ScriptBlock {
        $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'RET='||DBMS_STATS.GET_STATS_HISTORY_RETENTION FROM dual;"
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
        if ($out -notmatch "RET=$RetentionDays(\s|$)") { throw 'retention not applied' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'stats_action_done' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ action = $Action } -Msg 'stats-history action complete'
exit $script:EX_OK
