# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; apply=T2 (--dry-run default ; --execute)
#
# Profile creation & management for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to profile_manage.sh. Runs through dba_ai_conn (wallet); no SYS.
#
# Subcommands:
#   list [-Profile NAME]   (T1) print password limits per profile + user counts.
#   apply -Profile NAME    (T2) CREATE-or-ALTER a profile; each provided limit set only
#                          if it DIFFERS (idempotent). --dry-run default.
#
# Limit options for apply (any subset; omitted = untouched):
#   -FailedLoginAttempts -PasswordLifeTime -PasswordReuseMax -PasswordReuseTime
#   -PasswordLockTime -PasswordGraceTime -PasswordVerifyFunc -SessionsPerUser
#   -InactiveAccountTime
#
# Usage:
#   .\profile_manage.ps1 list -Profile APP_PROFILE
#   .\profile_manage.ps1 apply -Profile APP_PROFILE -FailedLoginAttempts 10 `
#       -PasswordLifeTime 90 -PasswordVerifyFunc ODB_VERIFY_PASSWORD --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Profile,
    [string]$FailedLoginAttempts = 'SKIP',
    [string]$PasswordLifeTime    = 'SKIP',
    [string]$PasswordReuseMax    = 'SKIP',
    [string]$PasswordReuseTime   = 'SKIP',
    [string]$PasswordLockTime    = 'SKIP',
    [string]$PasswordGraceTime   = 'SKIP',
    [string]$PasswordVerifyFunc  = 'SKIP',
    [string]$SessionsPerUser     = 'SKIP',
    [string]$InactiveAccountTime = 'SKIP',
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 20 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('list','apply')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected list|apply).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

# ============================ LIST (T1) ====================================
if ($Subcommand -eq 'list') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'profile inventory (read-only)'
    $listProfile = '_ALL_'
    if ($Profile) {
        if (-not (Test-Ident $Profile)) { [Console]::Error.WriteLine('ERROR: -Profile not a valid identifier.'); exit $script:EX_USAGE }
        $listProfile = $Profile
    }
    $rc = Connect-Db -Skill $Skill -Task 'profile-list' -Sql "DEFINE PROFILE_NAME=$listProfile`n@$SqlDir/profile_list.sql"
    if ($rc -ne $script:EX_OK) { exit $rc }
    $p = if ($Profile) { $Profile } else { '_ALL_' }
    Write-LogEvent -Skill $Skill -Task 'profile-list' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ profile = $p } -Msg 'profile inventory produced'
    exit $script:EX_OK
}

# ============================ APPLY (T2) ===================================
$Tier = 'T2'
$Task = 'profile-apply'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'create/alter profile ; --dry-run default ; --execute to act'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Profile -or -not (Test-Ident $Profile)) {
    [Console]::Error.WriteLine('ERROR: -Profile is required and must be a valid Oracle identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Profile'
    exit $script:EX_USAGE
}

$Defines = @"
PROFILE_NAME=$Profile
DEFINE FAILED_LOGIN_ATTEMPTS=$FailedLoginAttempts
DEFINE PASSWORD_LIFE_TIME=$PasswordLifeTime
DEFINE PASSWORD_REUSE_MAX=$PasswordReuseMax
DEFINE PASSWORD_REUSE_TIME=$PasswordReuseTime
DEFINE PASSWORD_LOCK_TIME=$PasswordLockTime
DEFINE PASSWORD_GRACE_TIME=$PasswordGraceTime
DEFINE PASSWORD_VERIFY_FUNC=$PasswordVerifyFunc
DEFINE SESSIONS_PER_USER=$SessionsPerUser
DEFINE INACTIVE_ACCOUNT_TIME=$InactiveAccountTime
"@

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would CREATE-or-ALTER PROFILE `"$Profile`" with the supplied limits (others untouched) -----")
    [Console]::Error.WriteLine('(idempotent: limits already matching are skipped; an all-matching profile is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ profile = $Profile } -Msg 'dry-run preview; --execute to apply'
    exit $script:EX_OK
}

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE $Defines`n@$SqlDir/profile_apply.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; profile = $Profile } -Msg 'profile apply failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "profile $Profile exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT DISTINCT profile FROM dba_profiles WHERE profile = UPPER('$Profile');" | Out-String)
    if ($out -notmatch [regex]::Escape($Profile.ToUpper())) { throw 'profile not found after apply' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ profile = $Profile } -Msg 'profile limits ensured'
exit $script:EX_OK
