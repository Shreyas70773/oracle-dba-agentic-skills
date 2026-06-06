<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Monitoring template / metric extension setup (L2, automation=Yes). Configures the database's
  OWN metric-extension mechanism: Server-Generated Alert thresholds via DBMS_SERVER_ALERT
  (in-DB, run through the SQLcl saved connection dba_ai_conn -> sqlcl-mcp). Setting a metric
  threshold is REVERSIBLE (re-run with old/empty values to clear) and IDEMPOTENT (a metric
  already at the requested values -> noop), so T2: DRY-RUN BY DEFAULT — no -Execute means
  preview only. Behaviour-equivalent to monitoring_template_setup.sh.

  For OEM monitoring templates and full metric extensions (emcli create_metric_extension /
  apply_template) enterprise lifecycle is owned by enterprise-manager-oem-tooling;
  -EmcliTemplate here only PREVIEWS the emcli apply command and points there.

  Common metric ids (DBMS_SERVER_ALERT, stable 19c & 23ai):
    9 = TABLESPACE_PCT_FULL (object-type 7 = TABLESPACE, object-name=<TS>); 1 = SYSTEM.
  Operator is GE (alert when metric >= value) for the percent/lag-style metrics used here.

.PARAMETER List               Read-only report of current thresholds + outstanding alerts.
.PARAMETER MetricId           DBMS_SERVER_ALERT numeric metric id (e.g. 9).
.PARAMETER Warn / Crit        Warning / critical values (operator GE). '' to clear.
.PARAMETER ObjectType         Object-type constant (1=SYSTEM default, 7=TABLESPACE).
.PARAMETER ObjectName         Object name or NULL for instance-wide (default NULL).
.PARAMETER ObservationPeriod  Minutes between evaluations (default 1).
.PARAMETER Consecutive        Consecutive occurrences before alerting (default 1).
.PARAMETER EmcliTemplate      Preview the emcli apply_template command (no execute here).
.PARAMETER Targets            Targets for the emcli template preview.
.PARAMETER Execute            Apply the threshold change (default: dry-run preview).
#>
# TIER: T2 | REVERSIBLE | metric-extension / server-alert threshold setup (dry-run default; -Execute to write)
[CmdletBinding()]
param(
    [switch]$List,
    [string]$MetricId = '',
    [string]$Warn = '',
    [string]$Crit = '',
    [int]$ObjectType = 1,
    [string]$ObjectName = 'NULL',
    [int]$ObservationPeriod = 1,
    [int]$Consecutive = 1,
    [string]$EmcliTemplate = '',
    [string]$Targets = '',
    [switch]$Execute,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'monitoring-template-setup-l2'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlDir  = (Resolve-Path "$PSScriptRoot/../sql").Path
$ListSql = Join-Path $SqlDir 'server_alert_thresholds.sql'
$SetSql  = Join-Path $SqlDir 'set_server_alert_threshold.sql'

if ($Help) {
    Write-Host "Usage: monitoring_template_setup.ps1 -List"
    Write-Host "       monitoring_template_setup.ps1 -MetricId N -Warn V -Crit V [-ObjectType T -ObjectName NAME] [-ObservationPeriod M -Consecutive K] [-Execute]"
    Write-Host "       monitoring_template_setup.ps1 -EmcliTemplate NAME -Targets a,b   (preview only)"
    Write-Host "  T2: dry-run is the DEFAULT. In-DB via dba_ai_conn (wallet); no creds on argv."
    exit $script:EX_OK
}

try {
    Assert-NoPlaintextSecret -Args @($MetricId, $Warn, $Crit, $ObjectName, $EmcliTemplate, $Targets)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'refused: plaintext secret in arguments'
    exit $script:EX_SECRET
}

$argv = @(); if ($Execute) { $argv += '--execute' } else { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'metric-extension / server-alert threshold setup (dry-run default; -Execute to write)'

# --- Read-only listing path -------------------------------------------------
if ($List) {
    if (-not (Test-Path -LiteralPath $ListSql)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $ListSql"
        exit $script:EX_GENERAL
    }
    $report = Connect-Db -Skill $Skill -Task $Task -Sql "@$ListSql"
    $rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
    Write-Output ($report | Out-String)
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $rc } -Msg 'threshold listing query failed'
        exit $rc
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
        -Extra @{ action = 'list' } -Msg 'listed current server-alert thresholds (read-only)'
    exit $script:EX_OK
}

# --- emcli monitoring-template preview path ---------------------------------
if ($EmcliTemplate) {
    $tgt = if ($Targets) { $Targets } else { '<targets>' }
    $cmd = "emcli apply_template -name=$EmcliTemplate -targets=$tgt -copy_thresholds=all"
    [Console]::Error.WriteLine("[preview] OEM monitoring template apply (run via enterprise-manager-oem-tooling, not here):")
    [Console]::Error.WriteLine("[preview]   $cmd")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ action = 'emcli_template_preview'; template = $EmcliTemplate } `
        -Msg 'previewed emcli template apply; delegate to enterprise-manager-oem-tooling'
    exit $script:EX_OK
}

# --- In-DB Server-Generated Alert threshold set path ------------------------
if (-not $MetricId) { Write-Error 'ERROR: -MetricId (or -List / -EmcliTemplate) required'; exit $script:EX_USAGE }
if ($MetricId -notmatch '^[0-9]+$') { Write-Error 'ERROR: -MetricId must be an integer'; exit $script:EX_USAGE }

if (-not (Test-Path -LiteralPath $SetSql)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SetSql"
    exit $script:EX_GENERAL
}

$warnArg = if ($Warn) { $Warn } else { 'NULL' }
$critArg = if ($Crit) { $Crit } else { 'NULL' }

# Precheck: dba_ai_conn reachable.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] would SET server-alert threshold:")
    [Console]::Error.WriteLine("[dry-run]   metric_id=$MetricId object_type=$ObjectType object_name=$ObjectName warn='$warnArg' crit='$critArg' obs_period=$ObservationPeriod consec=$Consecutive")
    [Console]::Error.WriteLine("[dry-run]   @$SetSql $MetricId $warnArg $critArg $ObservationPeriod $Consecutive $ObjectType $ObjectName")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ metric_id = $MetricId; object = $ObjectName; warn = $warnArg; crit = $critArg; action = 'set_preview' } `
        -Msg 'dry-run: previewed threshold set; pass -Execute to apply'
    exit $script:EX_OK
}

# -Execute: apply via DBMS_SERVER_ALERT (setter SQL is idempotent itself).
$result = Connect-Db -Skill $Skill -Task $Task -Sql "@$SetSql $MetricId $warnArg $critArg $ObservationPeriod $Consecutive $ObjectType $ObjectName"
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$resultText = ($result | Out-String)
Write-Output $resultText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc; metric_id = $MetricId } -Msg 'failed to set server-alert threshold'
    exit $rc
}

$applied = $null
$m = [regex]::Matches($resultText, 'KEYVAL applied=([^\s]+)')
if ($m.Count -gt 0) { $applied = $m[$m.Count - 1].Groups[1].Value }

if ($applied -eq 'noop') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
        -Extra @{ metric_id = $MetricId; object = $ObjectName } -Msg 'threshold already at desired values (noop)'
    exit $script:EX_OK
}

# Postcheck: a threshold row now exists.
$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'threshold present in DBA_THRESHOLDS' -ScriptBlock {
    $o = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dba_thresholds WHERE ROWNUM=1;' | Out-String)
    if ($o -notmatch '\b1\b') { throw 'no threshold rows found' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ metric_id = $MetricId; object = $ObjectName; warn = $warnArg; crit = $critArg; action = 'set' } `
    -Msg 'server-alert threshold set (reversible: re-run with prior values to revert)'
exit $script:EX_OK
