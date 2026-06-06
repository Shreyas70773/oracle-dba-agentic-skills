<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only security baseline / CIS hardening assessment (self-executes freely)

.DESCRIPTION
  Security baseline / CIS hardening — ASSESSMENT half (L2). Runs
  sql/security_baseline_check.sql through the SQLcl saved connection dba_ai_conn
  (wallet-backed) and scores CIS-aligned controls. Read-only: never changes a
  setting. Applying fixes is the T2 harden_baseline.ps1 wrapper. Oracle 19c and 23ai EE.
  Behaviour-equivalent to security_baseline_check.sh.

.PARAMETER MaxFail
  Exit 1 if more than this many CIS controls FAIL (default: never hard-fail; -1).
#>
# TIER: T1 | OBSERVE | read-only CIS baseline assessment
[CmdletBinding()]
param(
    [int]$MaxFail = -1,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'security'
$Task  = 'baseline-check-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'security_baseline_check.sql'

if ($Help) {
    Write-Output "Usage: security_baseline_check.ps1 [-MaxFail N]"
    Write-Output "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only CIS baseline assessment (scores only; never changes settings)'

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

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'scoring CIS baseline (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'baseline query failed'
    exit $rc
}

Write-Output $reportText

$pass = 0; $fail = 0
foreach ($m in [regex]::Matches($reportText, 'KEYVAL (ctl_[A-Za-z0-9_]+)=(PASS|FAIL)')) {
    $name = $m.Groups[1].Value
    $verdict = $m.Groups[2].Value
    if ($verdict -eq 'PASS') { $pass++ }
    else {
        $fail++
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = 'baseline_fail'; control = $name } -Msg 'CIS control FAILED — remediate via harden_baseline (T2) or runbook'
    }
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'baseline_controls_pass' -Value "$pass"
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'baseline_controls_fail' -Value "$fail"

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ controls_pass = $pass; controls_fail = $fail } -Msg 'CIS baseline assessment complete'

if ($MaxFail -ge 0 -and $fail -gt $MaxFail) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; controls_fail = $fail; threshold = $MaxFail } -Msg 'FAILED controls exceed -MaxFail threshold'
    exit $script:EX_GENERAL
}

exit $script:EX_OK
