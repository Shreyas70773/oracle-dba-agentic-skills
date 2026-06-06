# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create a database user for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to create_user.sh. In-DB work runs through SQLcl saved
# connection dba_ai_conn (wallet). Account created WALLET/EXTERNAL/GLOBAL identified
# -> NO plaintext password set/passed/logged. Created ACCOUNT LOCK.
#
# Reversibility: removal is the T3 DROP USER runbook (references/runbooks.md#drop-user).
# Idempotent: an already-existing user -> no-op (exit 0).
#
# Usage:
#   .\create_user.ps1 -User APP_RO -DefaultTs USERS -TempTs TEMP `
#       [-Quota UNLIMITED] [-Profile DEFAULT] [-Auth wallet|external|global] [-ExtName '<DN>'] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$User,
    [string]$DefaultTs = 'USERS',
    [string]$TempTs = 'TEMP',
    [string]$Quota = '',
    [string]$Profile = 'DEFAULT',
    [ValidateSet('wallet','external','global')][string]$Auth = 'wallet',
    [string]$ExtName = '',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'user-create'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'create database user ; --dry-run default ; --execute to act'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $User) {
    [Console]::Error.WriteLine('ERROR: -User is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -User'
    exit $script:EX_USAGE
}
if ($User -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -User '$User' is not a valid Oracle identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid username'
    exit $script:EX_USAGE
}
if ("$User $ExtName $Quota" -match '(?i)identified by|password=|/[^ ]+@') {
    [Console]::Error.WriteLine('ERROR: plaintext-credential pattern rejected; secrets resolve from the wallet only.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret rejected'
    exit $script:EX_SECRET
}

$AuthUc  = $Auth.ToUpper()
$Defines = @"
NEW_USER=$User
DEFINE DEF_TS=$DefaultTs
DEFINE TEMP_TS=$TempTs
DEFINE QUOTA=$Quota
DEFINE PROFILE=$Profile
DEFINE AUTHTYPE=$AuthUc
DEFINE EXTNAME=$ExtName
"@

if ($script:ODB_DRY_RUN) {
    $q = if ($Quota) { $Quota } else { 'none' }
    [Console]::Error.WriteLine("----- [dry-run] would CREATE USER `"$User`" ($AuthUc auth) DEFAULT TS=$DefaultTs TEMP=$TempTs QUOTA=$q PROFILE=$Profile ACCOUNT LOCK -----")
    [Console]::Error.WriteLine('(idempotent: if the user already exists, this is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ user = $User; auth = $AuthUc } -Msg 'dry-run preview; --execute to create user'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'default/temp tablespaces exist' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_tablespaces WHERE tablespace_name IN (UPPER('$DefaultTs'),UPPER('$TempTs'));" | Out-String)
    if ($out -notmatch '(^|\s)2(\s|$)') { throw 'expected both tablespaces to exist' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE $Defines`n@$SqlDir/create_user.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; user = $User } -Msg 'create user failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "user $User exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT username FROM dba_users WHERE username = UPPER('$User');" | Out-String)
    if ($out -notmatch [regex]::Escape($User.ToUpper())) { throw 'user not found after create' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ user = $User; auth = $AuthUc } -Msg 'user ensured (account LOCK; grant/unlock via access-request flow)'
exit $script:EX_OK
