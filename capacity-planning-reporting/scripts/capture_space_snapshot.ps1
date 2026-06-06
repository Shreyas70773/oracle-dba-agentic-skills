<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Capacity Planning & Reporting — daily space-metrics capture (L3 forecasting feed).
  Appends ONE measurement row per tablespace per calendar day into the skill's
  metrics repository table CPR_SPACE_SNAPSHOT, via the SQLcl saved connection
  dba_ai_conn (wallet-backed). Behaviour-equivalent to capture_space_snapshot.sh.

  This is the ONLY mutating mechanism in the skill and it is deliberately additive
  + idempotent:
    - The SQL (sql/capture_space_snapshot.sql) MERGEs on (snap_day, tablespace_name):
      re-running on the same day UPDATEs the day's row, never duplicates it.
    - It performs NO DDL. If CPR_SPACE_SNAPSHOT is absent it prints a NOTE and
      exits 0 (noop). The table is created ONCE by a human via the T3 runbook
      references/runbooks.md#metrics-repo (DDL is structural).

  The captured history powers space_trend_report.sql, growth_forecast.sql and
  capacity_recommendation.sql. Without it those reports fall back to AWR
  (DBA_HIST_*, Diagnostics Pack) and lose long-term retention.

  Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).

.PARAMETER Execute
  Perform the MERGE for real. Without it, the script previews and changes nothing.
.PARAMETER DryRun
  Explicit preview (the default behaviour).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'capacity'
$Task  = 'capture-space-snapshot'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$SqlFile = Join-Path $SqlDir 'capture_space_snapshot.sql'

if ($Help) {
    Write-Host "Usage: capture_space_snapshot.ps1 [--execute|--dry-run]"
    Write-Host "  (default)  dry-run preview — describes the capture; makes NO changes."
    Write-Host "  --execute  MERGE one space-snapshot row per tablespace for today into CPR_SPACE_SNAPSHOT."
    Write-Host "  T2 (reversible/additive). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    Write-Host "  The repo table is created once by a human via runbook #metrics-repo (DDL is T3)."
    exit $script:EX_OK
}

# Accept POSIX-style flags too (behaviour-equivalent with the .sh).
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'capture daily space snapshot ; --dry-run default ; --execute to act'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

# ---- DRY-RUN (default) ------------------------------------------------------
if ($script:ODB_DRY_RUN) {
    $today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    [Console]::Error.WriteLine("----- [dry-run] would run: @$SqlFile (MERGE one row/tablespace for $today) -----")
    [Console]::Error.WriteLine('(idempotent: MERGE on snap_day+tablespace_name; re-run updates today''s rows, never duplicates)')
    [Console]::Error.WriteLine('(if CPR_SPACE_SNAPSHOT is absent the capture SQL no-ops with a NOTE — create it via runbook #metrics-repo)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run preview; --execute to capture today''s space snapshot'
    exit $script:EX_OK
}

# ---- EXECUTE ----------------------------------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'capturing daily space snapshot (additive MERGE)'

$out = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'space snapshot capture failed'
    exit $rc
}
Write-Output $outText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$outcome = Get-KeyVal $outText 'snapshot_outcome'
$rows    = Get-KeyVal $outText 'snapshot_rows'
if ($rows) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'snapshot_rows' -Value $rows }

switch ($outcome) {
    'noop_no_repo' {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
            -Extra @{ reason = 'no_repo' } -Msg 'CPR_SPACE_SNAPSHOT absent; create via runbook #metrics-repo, then re-run'
        exit $script:EX_OK
    }
    'ok' {
        $poc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "today's snapshot rows present" -ScriptBlock {
            $o = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT COUNT(*) c FROM cpr_space_snapshot WHERE snap_day = TRUNC(SYSDATE);' | Out-String)
            if ($o -notmatch '[1-9][0-9]*') { throw 'no snapshot rows for today after capture' }
        }
        if ($poc -ne $script:EX_OK) { exit $poc }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ rows = $(if ($rows) { $rows } else { '?' }) } -Msg 'daily space snapshot captured'
        exit $script:EX_OK
    }
    default {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_GENERAL } -Msg "unexpected capture outcome '$(if ($outcome) { $outcome } else { 'unknown' })'"
        exit $script:EX_GENERAL
    }
}
