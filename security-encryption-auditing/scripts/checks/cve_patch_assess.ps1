<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only CVE / patch-level assessment (self-executes freely)

.DESCRIPTION
  Security CVE patch — ASSESSMENT half (L2). Inventories the in-DB patch level via
  sql/patch_level_report.sql and, where OPatch is present, the OS-side inventory.
  Read-only. The ACTUAL CVE patch APPLICATION is TIER 3 (references/runbooks.md#cve-patch).
  Behaviour-equivalent to cve_patch_assess.sh. Oracle 19c and 23ai EE.

.PARAMETER OracleHome
  ORACLE_HOME to query with opatch (default $env:ORACLE_HOME).
#>
# TIER: T1 | OBSERVE | read-only CVE/patch-level assessment
[CmdletBinding()]
param(
    [string]$OracleHome = $env:ORACLE_HOME,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'security'
$Task  = 'cve-assess-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'patch_level_report.sql'

if ($Help) {
    Write-Output "Usage: cve_patch_assess.ps1 [-OracleHome DIR]"
    Write-Output "  Read-only (T1). In-DB inventory via dba_ai_conn; OS inventory via opatch if found."
    Write-Output "  Patch APPLY is T3 -> references\runbooks.md#cve-patch."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only CVE/patch-level assessment (APPLY is T3 runbook)'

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

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'inventorying in-DB patch level (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'patch level query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$dbVersion   = Get-KeyVal $reportText 'db_version'
$latestPatch = Get-KeyVal $reportText 'latest_sqlpatch_time'
$patchCount  = Get-KeyVal $reportText 'applied_patch_count'
$invalidComp = Get-KeyVal $reportText 'invalid_registry_components'

if ($patchCount)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'applied_patch_count' -Value $patchCount }
if ($invalidComp) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'invalid_registry_components' -Value $invalidComp }

# OS-side OPatch inventory (best-effort; never fatal).
$opatch = if ($OracleHome) { Join-Path $OracleHome 'OPatch/opatch.bat' } else { $null }
if ($opatch -and (Test-Path -LiteralPath $opatch)) {
    Write-Output '=== OPatch lsinventory (OS side) ==='
    try {
        $inv = & $opatch lsinventory -oh $OracleHome 2>&1
        # Match .sh behaviour: redact, then cap at the first 120 LINES (not one blob).
        $invLines = (($inv | Out-String) -split "`r?`n") | Select-Object -First 120
        foreach ($line in $invLines) { ($line | Invoke-OdbRedact) | ForEach-Object { Write-Output $_ } }
    } catch {
        [Console]::Error.WriteLine("opatch lsinventory failed: $($_.Exception.Message)")
    }
} else {
    [Console]::Error.WriteLine("(opatch not found under '$OracleHome'; in-DB inventory only)")
}

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

if ((Test-Num $invalidComp) -and ([double]$invalidComp -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'invalid_registry_components'; count = $invalidComp } -Msg 'INVALID registry components — datapatch may be incomplete (runbook #cve-patch)'
}

$verAttr = if ($dbVersion) { $dbVersion } else { 'UNKNOWN' }
$lpAttr  = if ($latestPatch) { $latestPatch } else { 'NONE' }
$pcAttr  = if ($patchCount) { $patchCount } else { '0' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ db_version = $verAttr; latest_patch = $lpAttr; applied = $pcAttr } -Msg 'CVE/patch-level assessment complete; compare to latest Oracle CPU advisory'

exit $script:EX_OK
