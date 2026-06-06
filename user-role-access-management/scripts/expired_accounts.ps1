# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; remediate=T2 (--dry-run default ; --execute to act)
#
# Expired-account handling for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to expired_accounts.sh. In-DB work runs through SQLcl saved
# connection dba_ai_conn (wallet). NO plaintext password is ever set.
#
# Subcommands:
#   report                  (T1) list EXPIRED / soon-to-expire accounts. -Days N (14).
#   remediate -User NAME    (T2) remediate ONE expired account:
#                             -Strategy reexpire (default) | extend (-Profile P required)
#                           Idempotent; refuses Oracle-maintained / system accounts.
#
# Usage:
#   .\expired_accounts.ps1 report [-Days 14]
#   .\expired_accounts.ps1 remediate -User APP_RO [-Strategy reexpire|extend] [-Profile P] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$User,
    [ValidateSet('reexpire','extend')][string]$Strategy = 'reexpire',
    [string]$Profile = '',
    [int]$Days = 14,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 19 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('report','remediate')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected report|remediate).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

# ============================ REPORT (T1) ==================================
if ($Subcommand -eq 'report') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'expired / soon-to-expire account report (read-only)'
    if ($Days -lt 0) {
        [Console]::Error.WriteLine('ERROR: -Days must be a non-negative integer.')
        Write-LogEvent -Skill $Skill -Task 'expired-report' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -Days'
        exit $script:EX_USAGE
    }
    $rc = Connect-Db -Skill $Skill -Task 'expired-report' -Sql "DEFINE DAYS=$Days`n@$SqlDir/expired_accounts_report.sql"
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'expired-report' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ days = $Days } -Msg 'expired-account report produced'
    exit $script:EX_OK
}

# ============================ REMEDIATE (T2) ===============================
$Tier = 'T2'
$Task = 'expired-remediate'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'remediate expired account (no plaintext) ; --dry-run default ; --execute to act'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $User -or -not (Test-Ident $User)) {
    [Console]::Error.WriteLine('ERROR: -User is required and must be a valid Oracle identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -User'
    exit $script:EX_USAGE
}
$StrategySql = $Strategy.ToUpper()
if ($StrategySql -eq 'EXTEND' -and (-not $Profile -or -not (Test-Ident $Profile))) {
    [Console]::Error.WriteLine('ERROR: -Strategy extend requires a valid -Profile.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'extend without valid -Profile'
    exit $script:EX_USAGE
}

if ($script:ODB_DRY_RUN) {
    if ($StrategySql -eq 'EXTEND') {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER USER `"$User`" PROFILE `"$Profile`" (+ unlock if locked) -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER USER `"$User`" PASSWORD EXPIRE -----")
    }
    [Console]::Error.WriteLine('(idempotent: already in target state -> no-op; system accounts refused)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ user = $User; strategy = $StrategySql } -Msg 'dry-run preview; --execute to remediate'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "user $User exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT username FROM dba_users WHERE username = UPPER('$User');" | Out-String)
    if ($out -notmatch [regex]::Escape($User.ToUpper())) { throw 'user does not exist' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE TARGET_USER=$User`nDEFINE STRATEGY=$StrategySql`nDEFINE NEW_PROFILE=$Profile`n@$SqlDir/expired_account_remediate.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; user = $User; strategy = $StrategySql } -Msg 'remediation failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "post-remediation state for $User" -ScriptBlock {
    if ($StrategySql -eq 'EXTEND') {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT profile FROM dba_users WHERE username = UPPER('$User');" | Out-String)
        if ($out -notmatch [regex]::Escape($Profile.ToUpper())) { throw 'profile not applied' }
    } else {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT account_status FROM dba_users WHERE username = UPPER('$User');" | Out-String)
        if ($out -notmatch 'EXPIRED') { throw 'account not EXPIRED after reexpire' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ user = $User; strategy = $StrategySql } -Msg 'expired account remediated (no plaintext handled)'
exit $script:EX_OK
