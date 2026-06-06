# TIER: T1 | OBSERVE | read-only CDB/PDB status report (self-executes freely)
#
# PDB status monitoring (L1). Behaviour-equivalent to check_pdb_status.sh.
# Queries V$PDBS, CDB_PDBS, DBA_PDB_SAVED_STATES and PDB_PLUG_IN_VIOLATIONS via the
# SQLcl saved connection dba_ai_conn (wallet-backed). Read-only.
#
# Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent.
#
# Usage:
#   .\check_pdb_status.ps1 [-MaxRestricted N] [-MaxViolations N] [-Help]
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.

[CmdletBinding()]
param(
    [int]$MaxRestricted = 0,
    [int]$MaxViolations = 0,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'multitenant'
$Task  = 'pdb-status-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../../sql'
$SqlFile = Join-Path $SqlDir 'pdb_status.sql'

if ($Help) {
    Write-Output "Usage: check_pdb_status.ps1 [-MaxRestricted N] [-MaxViolations N]"
    Write-Output "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only CDB/PDB status report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'collecting CDB/PDB status (read-only)'

$report = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile" | Out-String)
Write-Output $report

function Get-Kv([string]$key) {
    $m = [regex]::Matches($report, "KEYVAL $key=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
$totalPdbs  = Get-Kv 'total_pdbs'
$rw         = Get-Kv 'pdbs_read_write'
$mounted    = Get-Kv 'pdbs_mounted'
$restricted = Get-Kv 'pdbs_restricted'
$violations = Get-Kv 'unresolved_violations'

if ($totalPdbs)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'total_pdbs'            -Value $totalPdbs }
if ($rw)         { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'pdbs_read_write'       -Value $rw }
if ($mounted)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'pdbs_mounted'          -Value $mounted }
if ($restricted) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'pdbs_restricted'       -Value $restricted }
if ($violations) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'unresolved_violations' -Value $violations }

$findings = 0
$rNum = 0; $vNum = 0
[int]::TryParse($restricted, [ref]$rNum) | Out-Null
[int]::TryParse($violations, [ref]$vNum) | Out-Null

if ($restricted -and $rNum -gt $MaxRestricted) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'restricted_pdbs'; count = $rNum; threshold = $MaxRestricted } -Msg 'PDBs open RESTRICTED (check violations)'
    $findings++
}
if ($violations -and $vNum -gt $MaxViolations) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'plug_in_violations'; count = $vNum; threshold = $MaxViolations } -Msg 'unresolved PDB plug-in violations'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = $findings } -Msg 'PDB status report complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = 0 } -Msg 'PDB status report complete; no threshold findings'
}

exit $script:EX_OK
