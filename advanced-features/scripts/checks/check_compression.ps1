# TIER: T1 | OBSERVE | read-only table/partition compression inventory + candidate advisor (self-executes freely)
#
# Compression inventory & advisor (L1/L2 observe). Behaviour-equivalent to
# check_compression.sh. Reports table/partition compression state and the largest
# uncompressed candidates via the SQLcl saved connection dba_ai_conn (wallet-backed).
# Read-only: no DDL, no DML.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   .\check_compression.ps1 [-Owner SCHEMA]
#     -Owner SCHEMA   Restrict to one schema (SQL LIKE pattern); default '%' (all app schemas).
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.

[CmdletBinding()]
param(
    [string]$Owner = '%',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'advanced-features'
$Task  = 'compression-inventory-l1'
$Tier  = 'T1'

# This script lives in scripts/checks/, so _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlDir  = Join-Path $PSScriptRoot '../../sql'
$SqlFile = Join-Path $SqlDir 'compression_report.sql'

function Show-Usage {
    [Console]::Error.WriteLine('Usage: check_compression.ps1 [-Owner SCHEMA]')
    [Console]::Error.WriteLine('  -Owner SCHEMA   Restrict to one schema (SQL LIKE pattern); default ''%'' (all app schemas).')
    [Console]::Error.WriteLine('Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.')
}

if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Owner -match "'") {
    [Console]::Error.WriteLine('ERROR: -Owner must not contain a single quote.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner filter'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only compression inventory + candidate advisor'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

# Precheck: instance reachable via the saved connection (read-only probe).
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner } -Msg 'collecting compression inventory (read-only)'

$report = (Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE OWNER_FILTER=$Owner`n@$SqlFile" | Out-String)
$rc = $LASTEXITCODE
if ($rc -and $rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'compression report query failed'
    exit $rc
}

Write-Output $report

# Turn the KEYVAL summary into metrics.
$comp   = ([regex]::Match($report, 'KEYVAL compressed_tables=(\S+)')).Groups[1].Value
$uncomp = ([regex]::Match($report, 'KEYVAL uncompressed_tables=(\S+)')).Groups[1].Value
if ($comp)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'compressed_tables'   -Value $comp }
if ($uncomp) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'uncompressed_tables' -Value $uncomp }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'compression inventory report complete'
exit $script:EX_OK
