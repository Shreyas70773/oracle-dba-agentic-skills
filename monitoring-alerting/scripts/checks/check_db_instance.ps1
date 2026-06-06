<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only database up/down + instance availability check (self-executes freely)

.DESCRIPTION
  L1 monitoring: "Database up/down monitoring" + "Instance availability check".
  Runs sql/db_instance_status.sql via the SQLcl saved connection dba_ai_conn
  (wallet-backed) and turns its KEYVAL lines into metrics + threshold findings.
  Read-only: no DML/DDL, no instance state change. Mechanism: sqlcl-mcp.

  Runs on Oracle 19c and 23ai, Enterprise Edition. Behaviour-equivalent to
  check_db_instance.sh. An UNAVAILABLE instance (unreachable OR instance_available=0)
  exits non-zero (EX_PRECHECK) so a scheduler/pager treats it as an outage.
#>
# TIER: T1 | OBSERVE | read-only DB up/down + instance availability
[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'db-instance-availability-l1'
$Tier  = 'T1'

# scripts/checks/ -> _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'db_instance_status.sql'

if ($Help) {
    Write-Host "Usage: check_db_instance.ps1 [-Help]"
    Write-Host "  Read-only (T1) DB up/down + instance availability check."
    Write-Host "  Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only DB up/down + instance availability'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Msg 'probing instance availability (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'instance_available' -Value '0'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK; finding = 'db_unreachable' } -Msg "DB DOWN or dba_ai_conn unreachable (rc=$rc)"
    exit $script:EX_PRECHECK
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$instStatus = Get-KeyVal $reportText 'instance_status'
$openMode   = Get-KeyVal $reportText 'open_mode'
$dbRole     = Get-KeyVal $reportText 'database_role'
$available  = Get-KeyVal $reportText 'instance_available'
$pdbsDown   = Get-KeyVal $reportText 'pdbs_not_open'

if ($available) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'instance_available' -Value $available }
if ($pdbsDown)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'pdbs_not_open' -Value $pdbsDown }

if ($available -eq '1') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ status = $instStatus; open_mode = $openMode; role = $dbRole } -Msg 'instance AVAILABLE'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK; status = $instStatus; open_mode = $openMode; role = $dbRole; finding = 'instance_unavailable' } `
        -Msg 'instance NOT available'
    exit $script:EX_PRECHECK
}

if ($pdbsDown -and ([int]$pdbsDown -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'pdbs_not_open'; count = $pdbsDown } -Msg 'one or more PDBs not READ WRITE/READ ONLY'
}

exit $script:EX_OK
