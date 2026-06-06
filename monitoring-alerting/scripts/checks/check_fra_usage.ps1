<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only Fast Recovery Area (FRA) usage check (self-executes freely)

.DESCRIPTION
  L1 monitoring: "FRA (Fast Recovery Area) usage monitoring". Runs sql/fra_usage.sql
  via the SQLcl saved connection dba_ai_conn (wallet-backed), emits metrics, and
  raises (non-fatal) findings when FRA effective usage crosses thresholds.
  Read-only: no DML/DDL. Mechanism: sqlcl-mcp. Behaviour-equivalent to the .sh.

  A full FRA STALLS the database (ORA-19809/19815). We alert on EFFECTIVE usage
  (used - reclaimable). Runs on Oracle 19c and 23ai, Enterprise Edition.

.PARAMETER WarnPct  Warn when FRA effective usage exceeds this percent (default 80).
.PARAMETER CritPct  Critical when FRA effective usage exceeds this percent (default 90).
#>
# TIER: T1 | OBSERVE | read-only FRA usage report
[CmdletBinding()]
param(
    [int]$WarnPct = 80,
    [int]$CritPct = 90,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'fra-usage-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'fra_usage.sql'

if ($Help) {
    Write-Host "Usage: check_fra_usage.ps1 [-WarnPct N] [-CritPct N]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only FRA usage report'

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
    -Extra @{ warn_pct = $WarnPct; crit_pct = $CritPct } -Msg 'collecting FRA usage (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'FRA usage query failed'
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

$configured = Get-KeyVal $reportText 'fra_configured'
$pctUsed    = Get-KeyVal $reportText 'fra_pct_used'
$pctEff     = Get-KeyVal $reportText 'fra_pct_effective'

if ($configured -ne '1') {
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fra_configured' -Value '0'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ note = 'fra_not_configured' } -Msg 'no FRA configured (db_recovery_file_dest_size=0); not a failure'
    exit $script:EX_OK
}

if ($pctUsed) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fra_pct_used' -Value $pctUsed }
if ($pctEff)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fra_pct_effective' -Value $pctEff }

$findings = 0
if ((Test-Num $pctEff) -and ([double]$pctEff -ge $CritPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'fra_critical'; pct_effective = $pctEff; threshold = $CritPct } -Msg 'FRA effective usage at/over CRITICAL (risk of DB stall)'
    $findings++
} elseif ((Test-Num $pctEff) -and ([double]$pctEff -ge $WarnPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'fra_warn'; pct_effective = $pctEff; threshold = $WarnPct } -Msg 'FRA effective usage at/over WARN'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'FRA usage report complete WITH findings'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'FRA usage report complete; no threshold findings'
}

exit $script:EX_OK
