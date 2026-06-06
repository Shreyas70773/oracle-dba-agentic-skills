<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only capacity / reporting runner (self-executes freely)

.DESCRIPTION
  Capacity Planning & Reporting — read-only report driver (L1/L2/L3 reporting).
  Runs ONE of the skill's read-only sql/*.sql reports through the SQLcl saved
  connection dba_ai_conn (wallet-backed) and turns the KEYVAL lines the report
  emits into structured metrics + threshold findings. NO DML, NO DDL — every
  report this driver runs is OBSERVE-only. Behaviour-equivalent to run_report.sh.

  Reports (all T1 read-only):
    status         -> sql/status_report.sql
    space-trend    -> sql/space_trend_report.sql
    resource       -> sql/resource_utilization_report.sql
    sla            -> sql/sla_uptime_report.sql
    forecast       -> sql/growth_forecast.sql
    recommendation -> sql/capacity_recommendation.sql
    chargeback     -> sql/chargeback_report.sql

  Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
  Idempotent by nature (read-only). Findings are reported and logged but do NOT
  fail the script; use the KEYVAL metrics for downstream alerting.

.PARAMETER Report
  One of: status | space-trend | resource | sla | forecast | recommendation | chargeback.
.PARAMETER WarnTsPct
  Finding if any tablespace used% >= this (default 85).
.PARAMETER WarnFraPct
  Finding if FRA used% >= this (default 85).
.PARAMETER WarnDaysFull
  Finding if a forecast days-to-full <= this (default 60).
.PARAMETER WarnSessPct
  Finding if sessions used% >= this (default 85).
#>
# TIER: T1 | OBSERVE | read-only capacity / reporting runner
[CmdletBinding()]
param(
    [string]$Report,
    [int]$WarnTsPct = 85,
    [int]$WarnFraPct = 85,
    [int]$WarnDaysFull = 60,
    [int]$WarnSessPct = 85,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'capacity'
$Tier  = 'T1'

# This script lives in scripts/checks/, so _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"
$SqlDir = (Resolve-Path "$PSScriptRoot/../../sql").Path

if ($Help) {
    Write-Host "Usage: run_report.ps1 -Report <name> [-WarnTsPct N] [-WarnFraPct N] [-WarnDaysFull N] [-WarnSessPct N]"
    Write-Host "  Report: status | space-trend | resource | sla | forecast | recommendation | chargeback"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

$map = @{
    'status'         = @{ File = 'status_report.sql';                Task = 'status-report-l1' }
    'space-trend'    = @{ File = 'space_trend_report.sql';           Task = 'space-trend-l2' }
    'resource'       = @{ File = 'resource_utilization_report.sql';  Task = 'resource-report-l2' }
    'sla'            = @{ File = 'sla_uptime_report.sql';            Task = 'sla-report-l2' }
    'forecast'       = @{ File = 'growth_forecast.sql';              Task = 'growth-forecast-l3' }
    'recommendation' = @{ File = 'capacity_recommendation.sql';     Task = 'capacity-rec-l3' }
    'chargeback'     = @{ File = 'chargeback_report.sql';            Task = 'chargeback-l3' }
}

if (-not $Report) {
    [Console]::Error.WriteLine('ERROR: -Report is required.')
    exit $script:EX_USAGE
}
if (-not $map.ContainsKey($Report)) {
    [Console]::Error.WriteLine("ERROR: unknown -Report '$Report' (status|space-trend|resource|sla|forecast|recommendation|chargeback).")
    exit $script:EX_USAGE
}

$SqlFile = $map[$Report].File
$Task    = $map[$Report].Task
$SqlPath = Join-Path $SqlDir $SqlFile

Write-Banner -Tier $Tier -Class OBSERVE -Note "read-only $Report report"

if (-not (Test-Path -LiteralPath $SqlPath)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlPath"
    exit $script:EX_GENERAL
}

# Precheck: instance reachable via the saved connection (read-only probe).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ report = $Report } -Msg "running read-only $Report report"

$out = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlPath"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc; report = $Report } -Msg "$Report report query failed"
    exit $rc
}
Write-Output $outText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}
$findings = 0

switch ($Report) {
    'status' {
        $up = Get-KeyVal $outText 'uptime_days'; $tspct = Get-KeyVal $outText 'max_ts_used_pct'
        $fra = Get-KeyVal $outText 'fra_pct_used'; $sev1 = Get-KeyVal $outText 'sev1_errors_window'
        $blk = Get-KeyVal $outText 'blocked_sessions'
        if (Test-Num $up)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'uptime_days' -Value $up }
        if (Test-Num $tspct) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'max_ts_used_pct' -Value $tspct }
        if (Test-Num $fra)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fra_pct_used' -Value $fra }
        if (Test-Num $sev1)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'sev1_errors_window' -Value $sev1 }
        if ((Test-Num $tspct) -and ([double]$tspct -ge $WarnTsPct)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='tablespace_pressure'; used_pct=$tspct; threshold=$WarnTsPct } -Msg 'a tablespace is near its ceiling'; $findings++ }
        if ((Test-Num $fra) -and ([double]$fra -ge $WarnFraPct)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='fra_pressure'; fra_pct=$fra; threshold=$WarnFraPct } -Msg 'FRA usage near ceiling'; $findings++ }
        if ((Test-Num $sev1) -and ([double]$sev1 -gt 0)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='sev1_errors'; count=$sev1 } -Msg 'severity-1 alert-log errors in window'; $findings++ }
        if ((Test-Num $blk) -and ([double]$blk -gt 0)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='blocked_sessions'; count=$blk } -Msg 'blocked sessions present'; $findings++ }
    }
    'space-trend' {
        $tot = Get-KeyVal $outText 'db_total_gb'; $tspct = Get-KeyVal $outText 'max_ts_used_pct'
        if (Test-Num $tot)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'db_total_gb' -Value $tot }
        if (Test-Num $tspct) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'max_ts_used_pct' -Value $tspct }
        if ((Test-Num $tspct) -and ([double]$tspct -ge $WarnTsPct)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='tablespace_pressure'; used_pct=$tspct; threshold=$WarnTsPct } -Msg 'a tablespace is near its ceiling'; $findings++ }
    }
    'resource' {
        $cpu = Get-KeyVal $outText 'host_cpu_pct'; $aas = Get-KeyVal $outText 'avg_active_sessions'
        $sess = Get-KeyVal $outText 'sessions_used_pct'
        if (Test-Num $cpu)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'host_cpu_pct' -Value $cpu }
        if (Test-Num $aas)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'avg_active_sessions' -Value $aas }
        if (Test-Num $sess) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'sessions_used_pct' -Value $sess }
        if ((Test-Num $sess) -and ([double]$sess -ge $WarnSessPct)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='session_pressure'; used_pct=$sess; threshold=$WarnSessPct } -Msg 'sessions near configured limit'; $findings++ }
    }
    'sla' {
        $avail = Get-KeyVal $outText 'availability_pct'; $tgt = Get-KeyVal $outText 'sla_target_pct'
        $stat = Get-KeyVal $outText 'sla_status'
        if (Test-Num $avail) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'availability_pct' -Value $avail }
        if ($stat -eq 'BREACH') {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='sla_breach'; availability_pct=$avail; target_pct=$tgt } -Msg 'availability below SLA target in window'; $findings++ }
    }
    'forecast' {
        $src = Get-KeyVal $outText 'forecast_source'
        if ($src) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'forecast_source' -Value $src }
        $matches = [regex]::Matches($outText, 'KEYVAL fc_.*?_days_to_full=([0-9.]+)')
        foreach ($mt in $matches) {
            $dtf = $mt.Groups[1].Value
            if ((Test-Num $dtf) -and ([double]$dtf -le $WarnDaysFull)) {
                Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='forecast_days_to_full'; days=$dtf; threshold=$WarnDaysFull } -Msg 'a tablespace forecast to fill within window'; $findings++ }
        }
    }
    'recommendation' {
        $recs = Get-KeyVal $outText 'recommendations'
        if (Test-Num $recs) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'recommendations' -Value $recs }
        if ((Test-Num $recs) -and ([double]$recs -gt 0)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding='capacity_recommendations'; count=$recs } -Msg 'capacity recommendations produced (advice only; provisioning is T3)'; $findings++ }
    }
    'chargeback' {
        $total = Get-KeyVal $outText 'chargeback_total_month'
        if (Test-Num $total) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'chargeback_total_month' -Value $total }
    }
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ report = $Report; findings = $findings } -Msg "$Report report complete WITH findings (review above)"
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ report = $Report; findings = 0 } -Msg "$Report report complete; no threshold findings"
}

exit $script:EX_OK
