<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only sensitive-data discovery (self-executes freely)

.DESCRIPTION
  Sensitive data discovery — ASSESSMENT (L2). Runs sql/sensitive_data_discovery.sql
  through the SQLcl saved connection dba_ai_conn (wallet-backed). Reads ONLY the data
  dictionary (column names) + existing redaction/TSDP metadata — never table DATA, so
  it cannot leak PII. Behaviour-equivalent to sensitive_data_discovery.sh. 19c/23ai EE.
#>
# TIER: T1 | OBSERVE | read-only sensitive-data discovery
[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'security'
$Task  = 'sensitive-discovery-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'sensitive_data_discovery.sql'

if ($Help) {
    Write-Output "Usage: sensitive_data_discovery.ps1"
    Write-Output "  Read-only (T1) metadata-only discovery. Uses SQLcl saved connection dba_ai_conn."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only sensitive-data discovery (dictionary metadata only; reads no PII)'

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

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'discovering candidate sensitive columns (metadata only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'sensitive-data discovery query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$candidates = Get-KeyVal $reportText 'candidate_sensitive_columns'
$protected  = Get-KeyVal $reportText 'redaction_protected_columns'

if ($candidates) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'candidate_sensitive_columns' -Value $candidates }
if ($protected)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'redaction_protected_columns' -Value $protected }

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

if ((Test-Num $candidates) -and ([double]$candidates -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'unprotected_sensitive_candidates'; count = $candidates; protected = "$protected" } -Msg 'candidate sensitive columns found — consider Data Redaction / TDE (see runbooks)'
}

$cAttr = if ($candidates) { $candidates } else { '0' }
$pAttr = if ($protected)  { $protected }  else { '0' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ candidates = $cAttr; protected = $pAttr } -Msg 'sensitive-data discovery complete'

exit $script:EX_OK
