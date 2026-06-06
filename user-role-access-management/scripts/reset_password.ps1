# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Reset a user's password for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to reset_password.sh. In-DB work runs through SQLcl saved
# connection dba_ai_conn (wallet).
#
# SECURITY (load-bearing): this NEVER types a plaintext password. Two safe modes:
#   -Mode expire        ALTER USER ... PASSWORD EXPIRE -> user sets a new pw at next
#                       login. The default. Reversible and leaks no secret.
#   -Mode wallet-rotate For wallet/external accounts: unlock + clear expiry so the
#                       rotated wallet credential works. The secret is rotated in the
#                       Oracle Wallet OUT OF BAND, never here.
#
# Idempotent: already in the requested post-state -> no-op (exit 0).
#
# Usage:
#   .\reset_password.ps1 -User APP_RO [-Mode expire|wallet-rotate] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$User,
    [ValidateSet('expire','wallet-rotate')][string]$Mode = 'expire',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'password-reset'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'reset password (expire / wallet-rotate; no plaintext) ; --dry-run default ; --execute to act'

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

$ModeSql = if ($Mode -eq 'wallet-rotate') { 'WALLET_ROTATE' } else { 'EXPIRE' }

# Refuse any plaintext-credential pattern outright.
if (("$User $Mode " + ($Rest -join ' ')) -match '(?i)identified by|password=|/[^ ]+@') {
    [Console]::Error.WriteLine('ERROR: plaintext-credential pattern rejected; reset uses expire/wallet-rotate only.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret rejected'
    exit $script:EX_SECRET
}

if ($script:ODB_DRY_RUN) {
    if ($ModeSql -eq 'EXPIRE') {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER USER `"$User`" PASSWORD EXPIRE -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER USER `"$User`" ACCOUNT UNLOCK (then rotate the wallet secret out of band) -----")
    }
    [Console]::Error.WriteLine('(idempotent: if already in the target state, this is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ user = $User; mode = $ModeSql } -Msg 'dry-run preview; --execute to reset'
    exit $script:EX_OK
}

# Precheck: the user exists.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "user $User exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT username FROM dba_users WHERE username = UPPER('$User');" | Out-String)
    if ($out -notmatch [regex]::Escape($User.ToUpper())) { throw 'user does not exist' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE TARGET_USER=$User`nDEFINE MODE=$ModeSql`n@$SqlDir/reset_password.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; user = $User; mode = $ModeSql } -Msg 'password reset failed'
    exit $script:EX_GENERAL
}

# Postcheck: EXPIRE -> account_status reflects EXPIRED ; WALLET_ROTATE -> not LOCKED.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "post-reset state for $User" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT account_status FROM dba_users WHERE username = UPPER('$User');" | Out-String)
    if ($ModeSql -eq 'EXPIRE') {
        if ($out -notmatch 'EXPIRED') { throw 'account not EXPIRED after reset' }
    } else {
        if ($out -match 'LOCKED') { throw 'account still LOCKED after wallet-rotate unlock' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ user = $User; mode = $ModeSql } -Msg 'password reset applied (no plaintext handled)'
exit $script:EX_OK
