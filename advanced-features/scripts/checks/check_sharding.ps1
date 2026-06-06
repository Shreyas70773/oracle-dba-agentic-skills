# TIER: T1 | OBSERVE | read-only Oracle Sharding topology / chunk distribution report (self-executes freely)
#
# Oracle Sharding inspection (L3 family). Behaviour-equivalent to check_sharding.sh.
# Read-only report of the shard topology and chunk distribution, run on the SHARD
# CATALOG database via the SQLcl saved connection dba_ai_conn (wallet-backed). No DDL/DML.
#
# Sharding SETUP & MANAGEMENT (GDSCTL, GSM/shard directors via srvctl, chunk MOVE/SPLIT,
# region/replication topology) is host-level, cannot go through SQLcl MCP, and is
# structural/HA-impacting -> TIER 3 runbook references/runbooks.md#sharding.
#
# Gracefully degrades on a non-sharded DB. Runs on Oracle 19c and 23ai, EE.
#
# Usage:
#   .\check_sharding.ps1
#
# Exit codes (see _common conventions): 0 ok, 4 connect.

[CmdletBinding()]
param(
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'advanced-features'
$Task  = 'sharding-report-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlDir  = Join-Path $PSScriptRoot '../../sql'
$SqlFile = Join-Path $SqlDir 'sharding_topology_report.sql'

if ($Help) {
    [Console]::Error.WriteLine('Usage: check_sharding.ps1')
    [Console]::Error.WriteLine('Read-only (T1) Oracle Sharding topology report. Run on the shard catalog DB via')
    [Console]::Error.WriteLine('dba_ai_conn. Sharding SETUP/MANAGEMENT is TIER 3: references/runbooks.md#sharding.')
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only sharding topology report (setup/mgmt is TIER 3)'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$report = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile" | Out-String)
$rc = $LASTEXITCODE
if ($rc -and $rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'sharding topology query failed'
    exit $rc
}

Write-Output $report

$views = ([regex]::Match($report, 'KEYVAL gsmcatalog_views=(\S+)')).Groups[1].Value
if ($views) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'gsmcatalog_views' -Value $views }
if (-not $views -or $views -eq '0') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'not_a_shard_catalog' } -Msg 'no sharding catalog views: this DB is not a shard catalog (manage sharding via runbook #sharding)'
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'sharding topology report complete'
exit $script:EX_OK
