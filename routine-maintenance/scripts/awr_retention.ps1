# TIER: T2 | REVERSIBLE | AWR snapshot interval/retention management + manual snapshot
#
# awr_retention.ps1 - Manage AWR snapshot retention/interval or take a manual snapshot on
# Oracle 19c & 23ai (EE; single_instance / Data Guard). Behaviour-equivalent to
# awr_retention.sh. Runs sql/awr_retention.sql through the SQLcl saved connection
# dba_ai_conn (wallet) via Connect-Db.
#
# REQUIRES Diagnostic Pack licensing. Run on the PRIMARY only.
#
# WHY T2: MODIFY_SNAPSHOT_SETTINGS changes retention/interval (reverse with prior
# values); CREATE_SNAPSHOT is additive. Idempotent: already-at-target settings -> no-op.
# Dry-run is DEFAULT; --execute applies.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials.
#
# Options:
#   -Action settings|snapshot   default settings
#   -RetentionDays N            default 14
#   -IntervalMin N              default 30
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [ValidateSet('settings','snapshot')][string]$Action = 'settings',
    [int]$RetentionDays = 14,
    [int]$IntervalMin = 30,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'awr-retention'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 21 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}
if ($RetentionDays -lt 0 -or $IntervalMin -lt 0) {
    [Console]::Error.WriteLine('ERROR: retention/interval must be non-negative integers.')
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'AWR retention/interval + manual snapshot ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($script:ODB_DRY_RUN) {
    if ($Action -eq 'snapshot') {
        [Console]::Error.WriteLine('----- [dry-run] would run: DBMS_WORKLOAD_REPOSITORY.CREATE_SNAPSHOT() -----')
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would set AWR retention=${RetentionDays}d interval=${IntervalMin}min (no-op if already set) -----")
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ action = $Action; retention_days = $RetentionDays; interval_min = $IntervalMin } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'AWR repository control readable (primary, Diagnostic Pack)' -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'OK='||COUNT(*) FROM dba_hist_wr_control WHERE dbid=(SELECT dbid FROM v`$database);"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'OK=[1-9]') { throw 'AWR control not readable' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ action = $Action; retention_days = $RetentionDays; interval_min = $IntervalMin } -Msg 'applying AWR action'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE AWR_ACTION=$Action`nDEFINE AWR_RETENTION_DAYS=$RetentionDays`nDEFINE AWR_INTERVAL_MIN=$IntervalMin`n@$SqlDir/awr_retention.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'awr_retention.sql failed'
    exit $script:EX_GENERAL
}

if ($Action -eq 'settings') {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "AWR retention now ${RetentionDays}d" -ScriptBlock {
        $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'RET='||EXTRACT(DAY FROM retention) FROM dba_hist_wr_control WHERE dbid=(SELECT dbid FROM v`$database);"
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
        if ($out -notmatch "RET=$RetentionDays(\s|$)") { throw 'AWR retention not applied' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'awr_action_done' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ action = $Action } -Msg 'AWR action complete'
exit $script:EX_OK
