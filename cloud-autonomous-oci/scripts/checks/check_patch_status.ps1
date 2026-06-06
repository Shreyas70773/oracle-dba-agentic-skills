<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only patch / maintenance status report (self-executes freely)

.DESCRIPTION
  Autonomous patching observability (L1). ADB patches are AUTO-APPLIED by Oracle on the
  maintenance schedule; this script NEVER patches. It:
    1) Reports the applied RU/one-off inventory in-DB via dba_ai_conn (sql/patch_status.sql)
       - DBA_REGISTRY_SQLPATCH, registry validity, invalid objects.
    2) Reports the OCI maintenance window / next scheduled maintenance run via OCI CLI
       (read-only get) so an operator can see when the auto-patch lands and confirm the
       last run succeeded.

  Runs on Oracle 19c and 23ai; ADB Serverless/Dedicated, Base DB, ExaCC. Idempotent
  (read-only). Behaviour-equivalent to check_patch_status.sh.

  Secrets: NONE on argv. In-DB = wallet via dba_ai_conn. OCI = host OCI CLI auth.

.PARAMETER AdbOcid
  Autonomous DB OCID for OCI maintenance-run status (or env ODB_ADB_OCID).
.PARAMETER MaxInvalid
  Finding if invalid-object count exceeds this (default 0).
#>
# TIER: T1 | OBSERVE | read-only patch / maintenance status report (ADB auto-patches)
[CmdletBinding()]
param(
    [string]$AdbOcid = $env:ODB_ADB_OCID,
    [int]$MaxInvalid = 0,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'cloud-oci'
$Task  = 'patch-status-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'patch_status.sql'
$OciBin  = if ($env:ODB_OCI_BIN) { $env:ODB_OCI_BIN } else { 'oci' }

if ($Help) {
    Write-Host "Usage: check_patch_status.ps1 [-AdbOcid OCID] [-MaxInvalid N]"
    Write-Host "  Read-only (T1). ADB auto-patches; this only OBSERVES."
    exit $script:EX_OK
}

try { Assert-NoPlaintextSecret -Args @($AdbOcid) } catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in -AdbOcid'
    exit $script:EX_SECRET
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only patch / maintenance status report (ADB auto-patches)'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

# --- Section 1: in-DB applied patch inventory --------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Msg 'collecting applied patch inventory (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'patch inventory query failed'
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

$invalid    = Get-KeyVal $reportText 'invalid_objects'
$lastStatus = Get-KeyVal $reportText 'last_sqlpatch_status'
$invComp    = Get-KeyVal $reportText 'registry_invalid_components'

if ($invalid) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'invalid_objects' -Value $invalid }
if ($invComp) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'registry_invalid_components' -Value $invComp }

# --- Section 2: OCI maintenance-run status (read-only) -----------------------
if ($AdbOcid) {
    if (Get-Command $OciBin -ErrorAction SilentlyContinue) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Msg 'querying OCI maintenance window (read-only get)'
        $q = 'data.{patch_model:"patch-model",next_maint:"next-long-term-backup-time-stamp",maint:"scheduled-operations"}'
        $ociOut = & $OciBin db autonomous-database get --autonomous-database-id $AdbOcid --query $q 2>&1
        $orc = $LASTEXITCODE
        ($ociOut | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($orc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
                -Extra @{ finding = 'oci_query_failed'; rc = $orc } -Msg 'OCI maintenance query failed (non-fatal)'
        }
    } else {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = 'oci_cli_missing' } -Msg "OCI CLI '$OciBin' not found; skipped maintenance section"
    }
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Msg 'no ADB OCID supplied; skipped OCI maintenance section'
}

# --- Findings (reported, not fatal) ------------------------------------------
$findings = 0
if ((Test-Num $invalid) -and ([int]$invalid -gt $MaxInvalid)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'invalid_objects'; count = $invalid; threshold = $MaxInvalid } -Msg 'invalid objects after auto-patch; consider UTLRP review (runbook)'
    $findings++
}
if ((Test-Num $invComp) -and ([int]$invComp -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'invalid_registry_components'; count = $invComp } -Msg 'registry components not VALID'
    $findings++
}
$okStates = @('', 'NULL', 'SUCCESS', 'SUCCEED', 'SUCCESS_WITH_ERRORS')
if ($lastStatus -and ($okStates -notcontains $lastStatus)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'sqlpatch_status'; status = $lastStatus } -Msg 'last datapatch action not SUCCESS'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'patch status report complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'patch status report complete; no findings'
}

exit $script:EX_OK
