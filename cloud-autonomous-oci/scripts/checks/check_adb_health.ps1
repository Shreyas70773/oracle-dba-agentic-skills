<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only Autonomous Database health report (self-executes freely)

.DESCRIPTION
  Autonomous DB monitoring (L1). Two read-only sources:
    1) In-DB health/resource report via SQLcl MCP saved connection dba_ai_conn
       (sql/autonomous_db_monitoring.sql) - sessions, CPU, storage, blockers.
    2) OCI control-plane lifecycle status via the OCI CLI (LifecycleState, OCPU/ECPU,
       storage, auto-scaling flags) - strictly `oci ... get`, never mutating.

  Runs on Oracle 19c and 23ai; ADB Serverless and Dedicated. Idempotent (read-only).
  A threshold breach is REPORTED + logged but does NOT fail the script. Behaviour-
  equivalent to check_adb_health.sh.

  Secrets: NONE on argv. In-DB auth = wallet via dba_ai_conn. OCI auth = host OCI CLI
  config / instance principal already configured - never passed here.

.PARAMETER AdbOcid
  Autonomous DB OCID for OCI control-plane status (or env ODB_ADB_OCID).
.PARAMETER MaxCpuPct
  Finding if host CPU% exceeds this (default 85).
.PARAMETER MaxStoragePct
  Finding if max tablespace used% exceeds this (default 85).
#>
# TIER: T1 | OBSERVE | read-only Autonomous DB health report
[CmdletBinding()]
param(
    [string]$AdbOcid = $env:ODB_ADB_OCID,
    [int]$MaxCpuPct = 85,
    [int]$MaxStoragePct = 85,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'cloud-oci'
$Task  = 'adb-monitoring-l1'
$Tier  = 'T1'

# scripts/checks/ -> _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'autonomous_db_monitoring.sql'
$OciBin  = if ($env:ODB_OCI_BIN) { $env:ODB_OCI_BIN } else { 'oci' }

if ($Help) {
    Write-Host "Usage: check_adb_health.ps1 [-AdbOcid OCID] [-MaxCpuPct N] [-MaxStoragePct N]"
    Write-Host "  Read-only (T1). In-DB via dba_ai_conn (wallet); OCI via host OCI CLI auth."
    exit $script:EX_OK
}

try { Assert-NoPlaintextSecret -Args @($AdbOcid) } catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in -AdbOcid'
    exit $script:EX_SECRET
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only Autonomous DB health report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

# --- Section 1: in-DB report via dba_ai_conn ---------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Msg 'collecting in-DB Autonomous health (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'in-DB monitoring query failed'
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

$cpuPct   = Get-KeyVal $reportText 'host_cpu_pct'
$storPct  = Get-KeyVal $reportText 'max_tbs_pct_used'
$blocked  = Get-KeyVal $reportText 'blocked_sessions'
$aas      = Get-KeyVal $reportText 'avg_active_sessions'

if ($cpuPct)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'host_cpu_pct' -Value $cpuPct }
if ($storPct) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'max_tbs_pct_used' -Value $storPct }
if ($blocked) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'blocked_sessions' -Value $blocked }
if ($aas)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'avg_active_sessions' -Value $aas }

# --- Section 2: OCI control-plane lifecycle (read-only) ----------------------
$lifecycle = 'unknown'
if ($AdbOcid) {
    if (Get-Command $OciBin -ErrorAction SilentlyContinue) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Msg 'querying OCI control-plane status (read-only get)'
        $q = 'data.{state:"lifecycle-state",cpu:"cpu-core-count",ecpu:"compute-count",storage_tb:"data-storage-size-in-tbs",autoscale:"is-auto-scaling-enabled",storage_autoscale:"is-auto-scaling-for-storage-enabled"}'
        $ociOut = & $OciBin db autonomous-database get --autonomous-database-id $AdbOcid --query $q 2>&1
        $orc = $LASTEXITCODE
        ($ociOut | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($orc -eq 0) {
            $m = [regex]::Match(($ociOut | Out-String), '"state":\s*"([^"]*)"')
            if ($m.Success) { $lifecycle = $m.Groups[1].Value
                Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'adb_lifecycle_state' -Value $lifecycle }
        } else {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
                -Extra @{ finding = 'oci_query_failed'; rc = $orc } -Msg 'OCI control-plane query failed (non-fatal); check OCI CLI auth'
        }
    } else {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = 'oci_cli_missing' } -Msg "OCI CLI '$OciBin' not found; skipped control-plane section"
    }
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Msg 'no ADB OCID supplied; skipped OCI control-plane section'
}

# --- Findings (reported, not fatal) ------------------------------------------
$findings = 0
if ((Test-Num $cpuPct) -and ([double]$cpuPct -gt $MaxCpuPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'high_cpu'; pct = $cpuPct; threshold = $MaxCpuPct } -Msg 'host CPU above threshold'
    $findings++
}
if ((Test-Num $storPct) -and ([double]$storPct -gt $MaxStoragePct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'high_storage'; pct = $storPct; threshold = $MaxStoragePct } -Msg 'tablespace usage above threshold'
    $findings++
}
if ((Test-Num $blocked) -and ([double]$blocked -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'blocked_sessions'; count = $blocked } -Msg 'user sessions are blocked'
    $findings++
}
if ($AdbOcid -and $lifecycle -ne 'AVAILABLE' -and $lifecycle -ne 'unknown') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'adb_not_available'; state = $lifecycle } -Msg 'ADB lifecycle state is not AVAILABLE'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'ADB health report complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'ADB health report complete; no threshold findings'
}

exit $script:EX_OK
