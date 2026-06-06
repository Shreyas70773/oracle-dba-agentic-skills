# TIER: T1/T2 | OBSERVE+REVERSIBLE | review=T1 read-only ; grant/revoke=T2 (--dry-run default ; --execute)
#
# System / object / role privilege management for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Behaviour-equivalent to grant_privilege.sh. Runs through
# SQLcl saved connection dba_ai_conn (wallet); never SYS/SYSTEM; no plaintext.
#
# Subcommands:
#   review [-Grantee NAME]    (T1) read-only privilege inventory; doubles as preview.
#   grant  ...                (T2) GRANT a SYS/OBJ/ROLE privilege. Idempotent.
#   revoke ...                (T2) the exact inverse REVOKE. Idempotent.
#
#   -Kind sys|obj|role  -Name PRIV  -Grantee NAME  [-Object OWNER.OBJ]
#   [-Admin] [-GrantOption] [--execute]
#
# This T2 path REFUSES DBA-class / control-plane grants on GRANT (DBA, PDB_DBA, CDB_DBA,
# ALL PRIVILEGES, SYSDBA/SYSOPER/SYS*, GRANT ANY *, any "* ANY *" privilege, ALTER
# SYSTEM/DATABASE, CREATE/ALTER/DROP USER, BECOME USER, AUDIT SYSTEM, EXEMPT ACCESS POLICY)
# -> references/runbooks.md#privileged-grant (human approval token). revoke is not blocked.
#
# Usage:
#   .\grant_privilege.ps1 review -Grantee APP_RO
#   .\grant_privilege.ps1 grant  -Kind sys  -Name 'CREATE SESSION' -Grantee APP_RO --execute
#   .\grant_privilege.ps1 grant  -Kind obj  -Name SELECT -Object HR.EMPLOYEES -Grantee APP_RO --execute
#   .\grant_privilege.ps1 revoke -Kind role -Name APP_READONLY -Grantee APP_RO --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [ValidateSet('sys','obj','role')][string]$Kind,
    [string]$Name,
    [string]$Grantee,
    [string]$Object = '_NONE_',
    [switch]$Admin,
    [switch]$GrantOption,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 26 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('review','grant','revoke')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected review|grant|revoke).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident    { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }
function Test-PrivName  { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$# ]{0,127}$') }
function Test-Object    { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}\.[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

# ============================ REVIEW (T1) ==================================
if ($Subcommand -eq 'review') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'privilege inventory (read-only)'
    $reviewGrantee = '_ALL_'
    if ($Grantee) {
        if (-not (Test-Ident $Grantee)) { [Console]::Error.WriteLine('ERROR: -Grantee not a valid identifier.'); exit $script:EX_USAGE }
        $reviewGrantee = $Grantee
    }
    $rc = Connect-Db -Skill $Skill -Task 'priv-review' -Sql "DEFINE GRANTEE=$reviewGrantee`n@$SqlDir/privilege_review.sql"
    if ($rc -ne $script:EX_OK) { exit $rc }
    $g = if ($Grantee) { $Grantee } else { '_ALL_' }
    Write-LogEvent -Skill $Skill -Task 'priv-review' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ grantee = $g } -Msg 'privilege review produced'
    exit $script:EX_OK
}

# ============================ GRANT / REVOKE (T2) ==========================
$Tier = 'T2'
$Task = "priv-$Subcommand"
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "$Subcommand privilege/role ; --dry-run default ; --execute to act"
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Kind) {
    [Console]::Error.WriteLine('ERROR: -Kind must be sys|obj|role.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Kind'
    exit $script:EX_USAGE
}
$KindSql = $Kind.ToUpper()
if (-not $Grantee -or -not (Test-Ident $Grantee)) {
    [Console]::Error.WriteLine('ERROR: -Grantee is required and must be a valid identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Grantee'
    exit $script:EX_USAGE
}
if (-not $Name -or -not (Test-PrivName $Name)) {
    [Console]::Error.WriteLine('ERROR: -Name is required and must be a privilege or role name.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Name'
    exit $script:EX_USAGE
}
if ($KindSql -eq 'OBJ' -and -not (Test-Object $Object)) {
    [Console]::Error.WriteLine('ERROR: -Kind obj requires -Object OWNER.OBJECT.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Object'
    exit $script:EX_USAGE
}

$NameUc   = $Name.ToUpper()
$AdminSql = if ($Admin) { 'Y' } else { 'N' }
$GrantSql = if ($GrantOption) { 'Y' } else { 'N' }
$SqlFile  = if ($Subcommand -eq 'revoke') { 'revoke_privilege.sql' } else { 'grant_privilege.sql' }

$Defines = @"
GRANT_KIND=$KindSql
DEFINE PRIV_NAME=$NameUc
DEFINE OBJ_NAME=$Object
DEFINE GRANTEE=$Grantee
DEFINE ADMIN_OPT=$AdminSql
DEFINE GRANT_OPT=$GrantSql
"@

if ($script:ODB_DRY_RUN) {
    $on = if ($KindSql -eq 'OBJ') { " ON $Object" } else { '' }
    [Console]::Error.WriteLine("----- [dry-run] would $Subcommand $KindSql $NameUc$on <-> `"$Grantee`" -----")
    [Console]::Error.WriteLine('(idempotent: already-held grant / already-absent revoke -> no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ kind = $KindSql; name = $NameUc; grantee = $Grantee } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "grantee $Grantee exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 1 FROM dual WHERE EXISTS (SELECT 1 FROM dba_users WHERE username=UPPER('$Grantee') UNION ALL SELECT 1 FROM dba_roles WHERE role=UPPER('$Grantee'));" | Out-String)
    if ($out -notmatch '(^|\s)1(\s|$)') { throw 'grantee is neither user nor role' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE $Defines`n@$SqlDir/$SqlFile")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; kind = $KindSql; name = $NameUc; grantee = $Grantee } -Msg "$Subcommand failed"
    exit $script:EX_GENERAL
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ kind = $KindSql; name = $NameUc; grantee = $Grantee } -Msg "privilege $Subcommand applied"
exit $script:EX_OK
