# TIER: T1 | OBSERVE | read-only periodic access review / recertification report
#
# Produces the recertification evidence pack for Oracle 19c & 23ai, EE,
# single_instance / Data Guard: account inventory + status, dormant/never-logged-in
# accounts, privileged role membership, powerful ANY privileges, grantable object
# privileges, proxy relationships, and default-password accounts. Behaviour-equivalent
# to access_review.sh. Read-only; emits greppable KEYVAL metrics for trend/alerting.
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). On Data Guard run
# against the PRIMARY (LAST_LOGIN is primary-side). No DML/DDL -> runs immediately (no -Execute).
#
# Usage:
#   .\access_review.ps1 [-DormantDays 90]
#
# Options:
#   -DormantDays N   idle/never-logged-in threshold in days (default 90)
#   -Help
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][int]$DormantDays = 90,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'access-review'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 18 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'periodic access review / recertification (read-only)'

if ($DormantDays -lt 0) {
    [Console]::Error.WriteLine('ERROR: -DormantDays must be a non-negative integer.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -DormantDays'
    exit $script:EX_USAGE
}

$sql = @"
DEFINE DORMANT_DAYS=$DormantDays
@$SqlDir/access_review.sql
"@

$rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) { exit $script:EX_CONNECT }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ dormant_days = $DormantDays } -Msg 'access review / recertification pack produced'
exit $script:EX_OK
