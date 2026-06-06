# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Role creation & assignment for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to create_role.sh. Creates the role if missing, loads requested
# (low-risk) system privileges + nested roles, then assigns it. Runs through dba_ai_conn
# (wallet); never SYS/SYSTEM; no plaintext. High-risk content -> #privileged-grant (T3).
#
# Reversibility: DROP ROLE / REVOKE. Idempotent.
#
# Usage:
#   .\create_role.ps1 -Role APP_READONLY `
#       [-SysPrivs 'CREATE SESSION'] [-RolePrivs 'OTHER_ROLE'] [-AssignTo 'APP_RO,APP_SVC'] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Role,
    [string]$SysPrivs = '',
    [string]$RolePrivs = '',
    [string]$AssignTo = '',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'role-create'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'role creation & assignment ; --dry-run default ; --execute to act'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 16 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Role -or $Role -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine('ERROR: -Role is required and must be a valid Oracle identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Role'
    exit $script:EX_USAGE
}
foreach ($list in @($SysPrivs, $RolePrivs, $AssignTo)) {
    if ($list -and $list -notmatch '^[A-Za-z0-9_$#, ]+$') {
        [Console]::Error.WriteLine("ERROR: list '$list' contains unexpected characters.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid list argument'
        exit $script:EX_USAGE
    }
}

$Defines = @"
ROLE_NAME=$Role
DEFINE SYS_PRIVS=$SysPrivs
DEFINE ROLE_PRIVS=$RolePrivs
DEFINE ASSIGN_TO=$AssignTo
"@

if ($script:ODB_DRY_RUN) {
    $sp = if ($SysPrivs) { $SysPrivs } else { 'none' }
    $rp = if ($RolePrivs) { $RolePrivs } else { 'none' }
    $at = if ($AssignTo) { $AssignTo } else { 'none' }
    [Console]::Error.WriteLine("----- [dry-run] would ensure ROLE `"$Role`"; sys-privs=[$sp] nested-roles=[$rp] assign-to=[$at] -----")
    [Console]::Error.WriteLine('(high-risk system privileges are refused by the SQL -> references/runbooks.md#privileged-grant)')
    [Console]::Error.WriteLine('(idempotent: existing role -> creation no-op; re-granting held privileges/roles is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ role = $Role } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE $Defines`n@$SqlDir/create_role.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; role = $Role } -Msg 'role create/assign failed (or high-risk refused)'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "role $Role exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT role FROM dba_roles WHERE role = UPPER('$Role');" | Out-String)
    if ($out -notmatch [regex]::Escape($Role.ToUpper())) { throw 'role not found after create' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ role = $Role } -Msg 'role ensured + grants/assignments asserted'
exit $script:EX_OK
