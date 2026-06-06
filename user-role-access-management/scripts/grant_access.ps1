# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Standard access-request fulfillment for Oracle 19c & 23ai, EE, single_instance /
# Data Guard. Behaviour-equivalent to grant_access.sh. Grants (or REVOKEs) a
# PRE-APPROVED catalogued role or low-risk system privilege to a user/role through
# SQLcl saved connection dba_ai_conn (wallet); never SYS/SYSTEM; no plaintext.
#
# The SQL REFUSES high-risk grants -> references/runbooks.md#privileged-grant (T3).
# Reversibility: -Operation revoke is the exact inverse. Idempotent.
#
# Usage:
#   .\grant_access.ps1 -Grantee APP_RO -Type role|syspriv -Name APP_READONLY `
#       [-Operation grant|revoke] [-WithAdmin] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Grantee,
    [ValidateSet('role','syspriv')][string]$Type,
    [string]$Name,
    [ValidateSet('grant','revoke')][string]$Operation = 'grant',
    [switch]$WithAdmin,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'access-request'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'standard access request (grant/revoke pre-approved bundle) ; --dry-run default ; --execute to act'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 17 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Grantee -or $Grantee -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine('ERROR: -Grantee is required and must be a valid identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Grantee'
    exit $script:EX_USAGE
}
if (-not $Type) {
    [Console]::Error.WriteLine('ERROR: -Type must be role|syspriv.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Type'
    exit $script:EX_USAGE
}
if (-not $Name -or $Name -notmatch '^[A-Za-z][A-Za-z0-9_$# ]{0,127}$') {
    [Console]::Error.WriteLine('ERROR: -Name is required and must be a role name or system privilege.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Name'
    exit $script:EX_USAGE
}

$PtypeSql = if ($Type -eq 'role') { 'ROLE' } else { 'SYSPRIV' }
$OpSql    = $Operation.ToUpper()
$WithAdminSql = if ($WithAdmin) { 'Y' } else { 'N' }
$NameUc   = $Name.ToUpper()

$Defines = @"
GRANTEE=$Grantee
DEFINE PRIV_TYPE=$PtypeSql
DEFINE PRIV_NAME=$NameUc
DEFINE OPERATION=$OpSql
DEFINE WITH_ADMIN=$WithAdminSql
"@

if ($script:ODB_DRY_RUN) {
    $adm = if ($WithAdmin) { ' WITH ADMIN OPTION' } else { '' }
    [Console]::Error.WriteLine("----- [dry-run] would $OpSql $PtypeSql $NameUc <-> `"$Grantee`"$adm -----")
    [Console]::Error.WriteLine('(high-risk grants are refused by the SQL and routed to references/runbooks.md#privileged-grant)')
    [Console]::Error.WriteLine('(idempotent: already-granted grant / already-absent revoke -> no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ grantee = $Grantee; type = $PtypeSql; name = $NameUc; op = $OpSql } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "grantee $Grantee exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 1 FROM dual WHERE EXISTS (SELECT 1 FROM dba_users WHERE username=UPPER('$Grantee') UNION ALL SELECT 1 FROM dba_roles WHERE role=UPPER('$Grantee'));" | Out-String)
    if ($out -notmatch '(^|\s)1(\s|$)') { throw 'grantee is neither user nor role' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE $Defines`n@$SqlDir/grant_access.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; grantee = $Grantee; name = $NameUc; op = $OpSql } -Msg 'access request failed (or high-risk refused)'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "post-$OpSql state for $Grantee" -ScriptBlock {
    if ($PtypeSql -eq 'ROLE') {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_role_privs WHERE grantee=UPPER('$Grantee') AND granted_role=UPPER('$NameUc');" | Out-String)
    } else {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_sys_privs WHERE grantee=UPPER('$Grantee') AND privilege=UPPER('$NameUc');" | Out-String)
    }
    $present = 0
    if ($out -match '(?m)^\s*(\d+)\s*$') { $present = [int]$Matches[1] }
    if ($OpSql -eq 'GRANT') { if ($present -lt 1) { throw 'grant not present after GRANT' } }
    else { if ($present -ne 0) { throw 'grant still present after REVOKE' } }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ grantee = $Grantee; type = $PtypeSql; name = $NameUc; op = $OpSql } -Msg 'standard access request fulfilled'
exit $script:EX_OK
