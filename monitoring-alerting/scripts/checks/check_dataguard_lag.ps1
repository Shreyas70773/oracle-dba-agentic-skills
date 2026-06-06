<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only Data Guard transport/apply lag monitor (self-executes freely)

.DESCRIPTION
  Data Guard transport/apply lag monitoring (L1). Runs sql/dataguard_lag.sql through the
  SQLcl saved connection dba_ai_conn (wallet-backed). Read-only: SELECT-only, no role
  transition, no dgmgrl action. For deep diagnosis / role transitions see
  references/runbooks.md#dg-lag-deep. Behaviour-equivalent to check_dataguard_lag.sh.
  Runs on Oracle 19c and 23ai, Enterprise Edition, Data Guard.

.PARAMETER MaxLagSeconds
  Flag when apply OR transport lag exceeds this many seconds (default 900).
#>
# TIER: T1 | OBSERVE | read-only Data Guard lag report
[CmdletBinding()]
param(
    [int]$MaxLagSeconds = 900,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'dataguard-lag-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'dataguard_lag.sql'

if ($Help) {
    Write-Host "Usage: check_dataguard_lag.ps1 [-MaxLagSeconds N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only Data Guard lag report'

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
    -Extra @{ max_lag_seconds = $MaxLagSeconds } -Msg 'collecting Data Guard lag (read-only)'

$sqlInput = "DEFINE MAX_LAG_SECONDS=$MaxLagSeconds`n@$SqlFile"

$report = Connect-Db -Skill $Skill -Task $Task -Sql $sqlInput
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'Data Guard lag query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL' -or $v -eq 'NA') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$applyLag     = Get-KeyVal $reportText 'apply_lag_seconds'
$transportLag = Get-KeyVal $reportText 'transport_lag_seconds'
$mrp          = Get-KeyVal $reportText 'mrp_running'
$destErr      = Get-KeyVal $reportText 'dest_errors'

if (Test-Num $applyLag)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'apply_lag_seconds' -Value $applyLag }
if (Test-Num $transportLag) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'transport_lag_seconds' -Value $transportLag }
if ($mrp)                   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'mrp_running' -Value $mrp }
if (Test-Num $destErr)      { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'dataguard_dest_errors' -Value $destErr }

$findings = 0
if ((Test-Num $applyLag) -and ([double]$applyLag -gt $MaxLagSeconds)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'apply_lag_high'; seconds = $applyLag; threshold = $MaxLagSeconds } `
        -Msg 'standby apply lag exceeds threshold; see runbooks.md#dg-lag-deep'
    $findings++
}
if ((Test-Num $transportLag) -and ([double]$transportLag -gt $MaxLagSeconds)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'transport_lag_high'; seconds = $transportLag; threshold = $MaxLagSeconds } `
        -Msg 'redo transport lag exceeds threshold; see runbooks.md#dg-lag-deep'
    $findings++
}
if ($mrp -eq '0') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'mrp_not_running' } `
        -Msg 'MRP0 (managed recovery) not running on standby; see runbooks.md#dg-lag-deep'
    $findings++
}
if ((Test-Num $destErr) -and ([double]$destErr -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'dataguard_dest_errors'; count = $destErr } `
        -Msg 'archive-dest transport errors present; see runbooks.md#dg-lag-deep'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'Data Guard lag report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'Data Guard lag report complete; within thresholds'
}

exit $script:EX_OK
