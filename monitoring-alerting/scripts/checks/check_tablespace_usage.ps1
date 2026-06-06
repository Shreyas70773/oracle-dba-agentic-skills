<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only permanent tablespace space-usage check (self-executes freely)

.DESCRIPTION
  L1 monitoring: "Tablespace space usage monitoring". Runs sql/tablespace_usage.sql
  via the SQLcl saved connection dba_ai_conn (wallet-backed), emits per-DB metrics,
  and raises (non-fatal) findings when usage crosses warn/critical thresholds.
  Read-only: no DML/DDL. Mechanism: sqlcl-mcp. Behaviour-equivalent to the .sh.

  Runs on Oracle 19c and 23ai, Enterprise Edition. Findings are surfaced + logged
  but NOT fatal; remediation (add datafile / resize) is a separate action.

.PARAMETER WarnPct  Warn finding when a tablespace exceeds this percent (default 85).
.PARAMETER CritPct  Critical finding when a tablespace exceeds this percent (default 95).
#>
# TIER: T1 | OBSERVE | read-only tablespace usage report
[CmdletBinding()]
param(
    [int]$WarnPct = 85,
    [int]$CritPct = 95,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'tablespace-usage-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'tablespace_usage.sql'

if ($Help) {
    Write-Host "Usage: check_tablespace_usage.ps1 [-WarnPct N] [-CritPct N]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only tablespace usage report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ warn_pct = $WarnPct; crit_pct = $CritPct } -Msg 'collecting tablespace usage (read-only)'

# Pass thresholds as positional binds (&1=warn, &2=crit) consumed by the SQL.
$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile" -ExtraArgs @("$WarnPct", "$CritPct")
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'tablespace usage query failed'
    exit $rc
}
Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$maxPct   = Get-KeyVal $reportText 'ts_max_pct_used'
$maxName  = Get-KeyVal $reportText 'ts_max_used_name'
$overCrit = Get-KeyVal $reportText 'ts_over_crit_count'

if ($maxPct)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tablespace_max_pct_used' -Value $maxPct }
if ($overCrit) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tablespace_over_crit_count' -Value $overCrit }

$findings = 0
if ((Test-Num $maxPct) -and ([double]$maxPct -ge $CritPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'tablespace_critical'; tablespace = $maxName; pct_used = $maxPct; threshold = $CritPct } `
        -Msg 'tablespace at/over CRITICAL'
    $findings++
} elseif ((Test-Num $maxPct) -and ([double]$maxPct -ge $WarnPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'tablespace_warn'; tablespace = $maxName; pct_used = $maxPct; threshold = $WarnPct } `
        -Msg 'tablespace at/over WARN'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'tablespace usage report complete WITH findings'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'tablespace usage report complete; no threshold findings'
}

exit $script:EX_OK
