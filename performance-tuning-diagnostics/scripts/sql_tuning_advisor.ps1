# TIER: T2 | REVERSIBLE | run SQL Tuning Advisor for a sql_id ; --dry-run default ; --execute to act
#
# SQL Tuning Advisor execution & review driver for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Behaviour-equivalent to sql_tuning_advisor.sh.
# (Tuning Pack license required.)
#
# Subcommands:
#   review                   (T1) print existing advisor tasks/findings. Read-only.
#   run -SqlId <ID>          (T2) create + execute a tuning task for ONE sql_id and
#                            print its RECOMMENDATIONS. Applies NOTHING. Idempotent
#                            (re-run drops/re-creates STA_<ID>). --dry-run default.
#
# Applying a profile / creating an index is structural = TIER 3:
#   references/runbooks.md#sql-tuning-advisor (approval-token gated, human-driven).
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials.
#
# Usage:
#   .\sql_tuning_advisor.ps1 review
#   .\sql_tuning_advisor.ps1 run -SqlId 7x9abcd1234ef [-TimeLimit 1800] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$SqlId,
    [int]$TimeLimit = 1800,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill   = 'performance-tuning'
$Runbook = 'references/runbooks.md#sql-tuning-advisor'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('review','run')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected review|run).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# ============================ REVIEW (T1) ==================================
if ($Subcommand -eq 'review') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'review SQL Tuning Advisor tasks/findings (read-only)'
    if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task 'sta-review' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
        exit $script:EX_CONNECT
    }
    $rc = Connect-Db -Skill $Skill -Task 'sta-review' -Sql "@$SqlDir/sql_tuning_advisor_review.sql"
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'sta-review' -Tier $Tier -DryRun $false -Outcome ok -Msg 'advisor review reported'
    exit $script:EX_OK
}

# ============================ RUN (T2) =====================================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $SqlId) {
    [Console]::Error.WriteLine("ERROR: -SqlId is required for 'run'.")
    Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -SqlId'
    exit $script:EX_USAGE
}
if ($SqlId -notmatch '^[0-9a-z]{13}$') {
    [Console]::Error.WriteLine("ERROR: -SqlId '$SqlId' is not a valid 13-char sql_id.")
    Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid sql_id'
    exit $script:EX_USAGE
}
if ($TimeLimit -le 0) {
    [Console]::Error.WriteLine('ERROR: -TimeLimit must be a positive integer (seconds).')
    Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid time-limit'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "run SQL Tuning Advisor for $SqlId (recommendations only) ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would CREATE + EXECUTE tuning task STA_$SqlId (scope=COMPREHENSIVE, time_limit=${TimeLimit}s) -----")
    [Console]::Error.WriteLine("(idempotent: an existing STA_$SqlId task is dropped and re-created on a real run)")
    [Console]::Error.WriteLine('(this PRODUCES RECOMMENDATIONS ONLY — it applies no profile/index/stat; applying = T3 runbook)')
    Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $true -Outcome noop -Extra @{ sql_id = $SqlId } -Msg 'dry-run preview; --execute to run advisor'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task 'sta-run' -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task 'sta-run' -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'probe failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ sql_id = $SqlId; time_limit = $TimeLimit } -Msg 'running SQL Tuning Advisor (analysis only)'

$sql = "DEFINE SQL_ID=$SqlId`nDEFINE TIME_LIMIT=$TimeLimit`n@$SqlDir/sql_tuning_advisor_run.sql"
$report = (Connect-Db -Skill $Skill -Task 'sta-run' -Sql $sql | Out-String)
Write-Output $report
if ($report -match '(?i)ORA-\d{5}' -and $report -notmatch '(?i)sql_tuning_advisor_run\.sql complete') {
    Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; sql_id = $SqlId } -Msg 'advisor task failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task 'sta-run' -Tier $Tier -Description "advisor task STA_$SqlId COMPLETED" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task 'sta-run' -Sql "SELECT status FROM dba_advisor_tasks WHERE task_name='STA_$SqlId' AND advisor_name='SQL Tuning Advisor';" | Out-String)
    if ($out -notmatch '(?i)COMPLETED') { throw 'advisor task not COMPLETED' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

if ($report -match '(?i)SQL PROFILE') {
    Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ sql_id = $SqlId; finding = 'profile_recommended' } -Msg "advisor recommends a SQL profile; apply via runbook ($Runbook)"
}

Write-LogEvent -Skill $Skill -Task 'sta-run' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ sql_id = $SqlId } -Msg 'advisor task complete; recommendations reported; nothing applied'
exit $script:EX_OK
