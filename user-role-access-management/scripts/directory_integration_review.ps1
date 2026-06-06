# TIER: T1 | OBSERVE | read-only directory-integration / proxy review (pre-flight + verify)
#
# Read-only companion for the TIER-3 directory-integration runbooks (proxy authentication,
# Centrally Managed Users / LDAP / AD, Enterprise User Security). Behaviour-equivalent to
# directory_integration_review.sh. SETUP of each is T3 (references/runbooks.md #proxy-auth,
# #cmu, #eus); this only DISCOVERS / VERIFIES state. No DML/DDL. Runs through dba_ai_conn.
#
# Subcommands:
#   proxy | cmu | eus | all  (default all)
#
# Usage:
#   .\directory_integration_review.ps1 [proxy|cmu|eus|all]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][ValidateSet('proxy','cmu','eus','all')][string]$Which = 'all',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 16 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'directory-integration / proxy review (read-only; setup is T3 -> runbooks)'

function Invoke-Review {
    param([string]$TaskId, [string]$File)
    $rc = Connect-Db -Skill $Skill -Task $TaskId -Sql "@$SqlDir/$File"
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $TaskId -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'review failed to run'
        return $script:EX_CONNECT
    }
    Write-LogEvent -Skill $Skill -Task $TaskId -Tier $Tier -DryRun $false -Outcome ok -Msg 'review produced'
    return $script:EX_OK
}

$rc = $script:EX_OK
switch ($Which) {
    'proxy' { $r = Invoke-Review -TaskId 'proxy-review' -File 'proxy_auth_review.sql'; if ($r -ne 0) { $rc = $r } }
    'cmu'   { $r = Invoke-Review -TaskId 'cmu-review'   -File 'centrally_managed_users_review.sql'; if ($r -ne 0) { $rc = $r } }
    'eus'   { $r = Invoke-Review -TaskId 'eus-review'   -File 'enterprise_user_security_review.sql'; if ($r -ne 0) { $rc = $r } }
    'all'   {
        $r = Invoke-Review -TaskId 'proxy-review' -File 'proxy_auth_review.sql'; if ($r -ne 0) { $rc = $r }
        $r = Invoke-Review -TaskId 'cmu-review'   -File 'centrally_managed_users_review.sql'; if ($r -ne 0) { $rc = $r }
        $r = Invoke-Review -TaskId 'eus-review'   -File 'enterprise_user_security_review.sql'; if ($r -ne 0) { $rc = $r }
    }
}

exit $rc
