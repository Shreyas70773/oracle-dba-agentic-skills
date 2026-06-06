# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create an application schema (object-owning user) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Behaviour-equivalent to create_schema.sh. The owner is
# WALLET/EXTERNAL/GLOBAL identified -> NO plaintext password; created ACCOUNT LOCK with
# the minimal object-creation privilege baseline. Runs through dba_ai_conn (wallet).
#
# Reversibility: removal is the T3 DROP USER runbook (references/runbooks.md#drop-user).
# Idempotent: existing schema -> NOOP creation; baseline privileges re-asserted.
#
# Usage:
#   .\create_schema.ps1 -Schema APPOWNER -DefaultTs APPDATA -TempTs TEMP `
#       [-Quota UNLIMITED] [-Auth wallet|external|global] [-ExtName '<DN>'] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Schema,
    [string]$DefaultTs = 'APPDATA',
    [string]$TempTs = 'TEMP',
    [string]$Quota = 'UNLIMITED',
    [ValidateSet('wallet','external','global')][string]$Auth = 'wallet',
    [string]$ExtName = '',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'user-role-access-management'
$Task  = 'schema-create'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'create application schema ; --dry-run default ; --execute to act'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 15 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Schema -or $Schema -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine('ERROR: -Schema is required and must be a valid Oracle identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Schema'
    exit $script:EX_USAGE
}
if ("$Schema $ExtName $Quota" -match '(?i)identified by|password=|/[^ ]+@') {
    [Console]::Error.WriteLine('ERROR: plaintext-credential pattern rejected; secrets resolve from the wallet only.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret rejected'
    exit $script:EX_SECRET
}

$AuthUc  = $Auth.ToUpper()
$Defines = @"
SCHEMA_NAME=$Schema
DEFINE DEF_TS=$DefaultTs
DEFINE TEMP_TS=$TempTs
DEFINE QUOTA=$Quota
DEFINE AUTHTYPE=$AuthUc
DEFINE EXTNAME=$ExtName
"@

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would CREATE SCHEMA owner `"$Schema`" ($AuthUc auth) DEFAULT TS=$DefaultTs TEMP=$TempTs QUOTA=$Quota ACCOUNT LOCK + object-create baseline -----")
    [Console]::Error.WriteLine('(idempotent: if the schema already exists, creation is a no-op; baseline privileges re-asserted)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ schema = $Schema; auth = $AuthUc } -Msg 'dry-run preview; --execute to create schema'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'default/temp tablespaces exist' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_tablespaces WHERE tablespace_name IN (UPPER('$DefaultTs'),UPPER('$TempTs'));" | Out-String)
    if ($out -notmatch '(^|\s)2(\s|$)') { throw 'expected both tablespaces to exist' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE $Defines`n@$SqlDir/create_schema.sql")[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; schema = $Schema } -Msg 'create schema failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "schema $Schema exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT username FROM dba_users WHERE username = UPPER('$Schema');" | Out-String)
    if ($out -notmatch [regex]::Escape($Schema.ToUpper())) { throw 'schema not found after create' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ schema = $Schema; auth = $AuthUc } -Msg 'schema ensured (account LOCK; object-create baseline)'
exit $script:EX_OK
