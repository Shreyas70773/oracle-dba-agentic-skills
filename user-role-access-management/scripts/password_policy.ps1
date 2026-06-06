# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Password policy / verify-function enforcement for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Behaviour-equivalent to password_policy.sh. Installs
# (CREATE OR REPLACE) a PL/SQL password complexity verify function via dba_ai_conn
# (wallet). Attach to a profile separately via profile_manage.ps1 -PasswordVerifyFunc.
#
# Reversibility: detach via profile_manage.ps1; DROP FUNCTION is the T3 escalation.
# Idempotent: CREATE OR REPLACE refreshes the body.
#
# Usage:
#   .\password_policy.ps1 [-Func ODB_VERIFY_PASSWORD] [-MinLength 12] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Func = 'ODB_VERIFY_PASSWORD',
    [int]$MinLength = 12,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'password-policy'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'install password verify function ; --dry-run default ; --execute to act'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 15 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Func -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -Func '$Func' is not a valid PL/SQL identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Func'
    exit $script:EX_USAGE
}
if ($MinLength -lt 8) {
    [Console]::Error.WriteLine('ERROR: -MinLength must be an integer >= 8.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -MinLength'
    exit $script:EX_USAGE
}

$FuncUc = $Func.ToUpper()

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would CREATE OR REPLACE FUNCTION $FuncUc (min length $MinLength; class + history rules) -----")
    [Console]::Error.WriteLine('(idempotent: CREATE OR REPLACE refreshes the body; attach to a profile via profile_manage.ps1)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ func = $FuncUc; min_length = $MinLength } -Msg 'dry-run preview; --execute to install'
    exit $script:EX_OK
}

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE VERIFY_FUNC=$FuncUc`nDEFINE MIN_LENGTH=$MinLength`n@$SqlDir/password_verify_function.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; func = $FuncUc } -Msg 'verify function install failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "verify function $FuncUc is VALID" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT status FROM user_objects WHERE object_type='FUNCTION' AND object_name=UPPER('$FuncUc');" | Out-String)
    if ($out -notmatch 'VALID') { throw 'verify function not VALID after install' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ func = $FuncUc; min_length = $MinLength } -Msg 'password verify function installed; attach via profile_manage.ps1'
exit $script:EX_OK
