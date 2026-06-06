<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only performance diagnostics report driver (self-executes freely)

.DESCRIPTION
  One entry point for the read-only (T1) diagnostic reports in this skill.
  Behaviour-equivalent to perf_diag.sh. Each report runs SELECTs against V$/GV$/DBA_
  views through the SQLcl saved connection dba_ai_conn (wallet-backed). No DML/DDL,
  no RMAN, no secrets. Safe to schedule.

  Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
  Idempotent by nature (read-only). A "finding" is reported + logged but never fails
  the script. Acting on a finding is T2 (advisor) or T3 (references/runbooks.md).

  Reports (subcommands):
    waits            wait event / time-model analysis        -> sql/wait_event_analysis.sql
    latch            latch & mutex contention analysis       -> sql/latch_mutex_analysis.sql
    memory           SGA/PGA sizing advisory                 -> sql/memory_advisor.sql
    optimizer        optimizer parameter & env audit         -> sql/optimizer_param_analysis.sql
    histogram -Owner S [-Table T]  histogram/skew analysis   -> sql/histogram_skew_analysis.sql
    parallel         parallel execution (PX) health          -> sql/parallel_exec_analysis.sql
    indexes  -Owner S [-Table T]   index strategy analysis   -> sql/index_analysis.sql
    partition -Owner S [-Table T]  partitioning analysis     -> sql/partition_analysis.sql

.EXAMPLE
  .\perf_diag.ps1 waits -Minutes 60 -TopN 15
  .\perf_diag.ps1 optimizer
  .\perf_diag.ps1 indexes -Owner SALES -Table ORDERS
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Table = '%',
    [int]$Minutes = 60,
    [int]$TopN = 15,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'performance-tuning'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = (Resolve-Path "$PSScriptRoot/../sql").Path

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' -replace '^\s*<#','' -replace '^\s*#>','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}

# Map subcommand -> (task-id, sql file, needs Owner?)
$map = @{
    'waits'     = @{ task = 'waits-l1';     sql = 'wait_event_analysis.sql';     needsOwner = $false }
    'latch'     = @{ task = 'latch-l1';     sql = 'latch_mutex_analysis.sql';    needsOwner = $false }
    'memory'    = @{ task = 'memory-l1';    sql = 'memory_advisor.sql';          needsOwner = $false }
    'optimizer' = @{ task = 'optimizer-l1'; sql = 'optimizer_param_analysis.sql';needsOwner = $false }
    'parallel'  = @{ task = 'parallel-l1';  sql = 'parallel_exec_analysis.sql';  needsOwner = $false }
    'histogram' = @{ task = 'histogram-l1'; sql = 'histogram_skew_analysis.sql'; needsOwner = $true }
    'indexes'   = @{ task = 'indexes-l1';   sql = 'index_analysis.sql';          needsOwner = $true }
    'partition' = @{ task = 'partition-l1'; sql = 'partition_analysis.sql';      needsOwner = $true }
}

if (-not $map.ContainsKey($Subcommand)) {
    [Console]::Error.WriteLine("ERROR: unknown report '$Subcommand'.")
    Show-Usage
    exit $script:EX_USAGE
}

$Task    = $map[$Subcommand].task
$SqlFile = $map[$Subcommand].sql
$NeedsOwner = $map[$Subcommand].needsOwner
$SqlPath = Join-Path $SqlDir $SqlFile

if (-not (Test-Path -LiteralPath $SqlPath)) {
    [Console]::Error.WriteLine("ERROR: missing SQL: $SqlPath")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL $SqlPath"
    exit $script:EX_GENERAL
}

function Test-Ident([string]$v) { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if ($NeedsOwner) {
    if (-not $Owner) {
        [Console]::Error.WriteLine("ERROR: '$Subcommand' requires -Owner <SCHEMA>.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Owner'
        exit $script:EX_USAGE
    }
    if (-not (Test-Ident $Owner)) {
        [Console]::Error.WriteLine("ERROR: -Owner '$Owner' is not a valid schema identifier.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner'
        exit $script:EX_USAGE
    }
    if ($Table -ne '%' -and -not (Test-Ident $Table)) {
        [Console]::Error.WriteLine("ERROR: -Table '$Table' is not a valid table identifier.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid table'
        exit $script:EX_USAGE
    }
}
if ($Minutes -le 0) { [Console]::Error.WriteLine('ERROR: -Minutes must be a positive integer.'); exit $script:EX_USAGE }
if ($TopN -le 0)    { [Console]::Error.WriteLine('ERROR: -TopN must be a positive integer.');    exit $script:EX_USAGE }

Write-Banner -Tier $Tier -Class OBSERVE -Note "read-only $Subcommand report"

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# Precheck: instance reachable via dba_ai_conn (read-only probe).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'probe failed' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

# Build the SQL payload: DEFINE any needed binds, then @ the report.
switch ($Subcommand) {
    'waits'     { $payload = "DEFINE MINUTES=$Minutes`nDEFINE TOP_N=$TopN`n@$SqlPath" }
    { $_ -in 'histogram','indexes','partition' } { $payload = "DEFINE OWNER=$Owner`nDEFINE TABLE_NAME=$Table`n@$SqlPath" }
    default     { $payload = "@$SqlPath" }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg "collecting $Subcommand report (read-only)"

$report = Connect-Db -Skill $Skill -Task $Task -Sql $payload
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg "$Subcommand report query failed"
    exit $rc
}
Write-Output $reportText

# Turn any KEYVAL lines the SQL emitted into metrics (best-effort, never fatal).
foreach ($m in [regex]::Matches($reportText, 'KEYVAL\s+([^=\s]+)=([^\s]+)')) {
    $key = $m.Groups[1].Value
    $val = $m.Groups[2].Value
    if ($key -and $val) {
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key $key -Value $val
    }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ report = $Subcommand } -Msg "$Subcommand report complete"
exit $script:EX_OK
