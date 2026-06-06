# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Lock or unlock a database account for Oracle 19c & 23ai, EE, single_instance /
# Data Guard. Behaviour-equivalent to lock_unlock_account.sh. In-DB work runs through
# SQLcl saved connection dba_ai_conn (wallet).
#
# Both directions reversible (LOCK <-> UNLOCK). The SQL refuses Oracle-maintained /
# system accounts. Idempotent: already in target state -> no-op (exit 0).
#
# Usage:
#   .\lock_unlock_account.ps1 -User APP_RO -Action lock|unlock [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$User,
    [ValidateSet('lock','unlock')][string]$Action,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'account-lock-unlock'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'lock/unlock account ; --dry-run default ; --execute to act'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 16 | ForEach-Object { $_ -replace '^#\s?','' }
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
if (-not $Action) {
    [Console]::Error.WriteLine('ERROR: -Action must be lock|unlock.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Action'
    exit $script:EX_USAGE
}
$ActionSql = $Action.ToUpper()

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER USER `"$User`" ACCOUNT $ActionSql -----")
    [Console]::Error.WriteLine('(idempotent: if already in the target state, this is a no-op; system accounts are refused)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ user = $User; action = $ActionSql } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "user $User exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT username FROM dba_users WHERE username = UPPER('$User');" | Out-String)
    if ($out -notmatch [regex]::Escape($User.ToUpper())) { throw 'user does not exist' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE TARGET_USER=$User`nDEFINE ACTION=$ActionSql`n@$SqlDir/lock_unlock_account.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; user = $User; action = $ActionSql } -Msg 'lock/unlock failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "post-$ActionSql state for $User" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT account_status FROM dba_users WHERE username = UPPER('$User');" | Out-String)
    if ($ActionSql -eq 'LOCK') {
        if ($out -notmatch 'LOCKED') { throw 'account not LOCKED after lock' }
    } else {
        if ($out -match 'LOCKED') { throw 'account still LOCKED after unlock' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ user = $User; action = $ActionSql } -Msg "account $ActionSql applied"
exit $script:EX_OK
