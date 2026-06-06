# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set=T2 (--dry-run default ; --execute to act)
#
# Database DEFAULT (permanent) + DEFAULT TEMPORARY tablespace configuration.
# Behaviour-equivalent to default_tablespace.sh. Oracle 19c & 23ai, EE. In-DB via
# SQLcl MCP-saved connection dba_ai_conn (wallet). mechanism: sqlcl-mcp.
#
# Subcommands:
#   show                                      (T1) print current DB defaults. Read-only.
#   set [-Perm TBS] [-Temp TEMP_TBS]          (T2) ALTER DATABASE DEFAULT [TEMPORARY] TABLESPACE.
#
# Idempotent: each scope no-ops when the default already equals the target. SQL verifies
#   the target exists + correct type first. Reversible (current defaults printed as
#   rollback values). Does NOT move data; affects only newly-created users without an
#   explicit clause -> low blast radius (T2). Multitenant: sets the connected container.
#
# Secrets: wallet only via dba_ai_conn. No SYSDBA, no plaintext.
#
# Usage:
#   .\default_tablespace.ps1 show
#   .\default_tablespace.ps1 set -Perm USERS -Temp TEMP --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Perm,
    [string]$Temp,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) { Show-Usage; if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK } }
if ($Subcommand -notin @('show','set')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected show|set).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

# ============================ SHOW (T1) ====================================
if ($Subcommand -eq 'show') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'show database default tablespaces (read-only)'
    $sql = @"
COLUMN property_name FORMAT A35
COLUMN property_value FORMAT A35
SELECT property_name, property_value FROM database_properties
 WHERE property_name IN ('DEFAULT_PERMANENT_TABLESPACE','DEFAULT_TEMP_TABLESPACE') ORDER BY property_name;
"@
    $rc = @(Connect-Db -Skill $Skill -Task 'default-ts-show' -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'default-ts-show' -Tier $Tier -DryRun $false -Outcome ok -Msg 'default tablespaces shown'
    exit $script:EX_OK
}

# ============================ SET (T2) =====================================
$Tier = 'T2'; $Task = 'default-ts-set'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Perm) { $Perm = $Perm.ToUpper() }
if ($Temp) { $Temp = $Temp.ToUpper() }

if (-not $Perm -and -not $Temp) {
    [Console]::Error.WriteLine('ERROR: supply at least one of -Perm / -Temp for set.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'no -Perm/-Temp'
    exit $script:EX_USAGE
}
if ($Perm -and -not (Test-Ident $Perm)) {
    [Console]::Error.WriteLine("ERROR: -Perm '$Perm' is not a valid tablespace identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid perm tablespace'
    exit $script:EX_USAGE
}
if ($Temp -and -not (Test-Ident $Temp)) {
    [Console]::Error.WriteLine("ERROR: -Temp '$Temp' is not a valid tablespace identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid temp tablespace'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'set DB default tablespaces ; --dry-run default ; --execute to act'

if ($script:ODB_DRY_RUN) {
    if ($Perm) { [Console]::Error.WriteLine("----- [dry-run] would run: ALTER DATABASE DEFAULT TABLESPACE $Perm -----") }
    if ($Temp) { [Console]::Error.WriteLine("----- [dry-run] would run: ALTER DATABASE DEFAULT TEMPORARY TABLESPACE $Temp -----") }
    [Console]::Error.WriteLine('(current defaults are printed as rollback values when run with --execute)')
    [Console]::Error.WriteLine('(idempotent: a scope already at the target is a no-op; target must exist + match type)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ perm = $(if ($Perm) { $Perm } else { 'none' }); temp = $(if ($Temp) { $Temp } else { 'none' }) } -Msg 'dry-run preview; --execute to set defaults'
    exit $script:EX_OK
}

$sql = @"
DEFINE DEF_PERM=$Perm
DEFINE DEF_TEMP=$Temp
@$SqlDir/default_tablespace_set.sql
"@
$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'set default tablespaces failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'default tablespaces persisted' -ScriptBlock {
    if ($Perm) {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT property_value FROM database_properties WHERE property_name='DEFAULT_PERMANENT_TABLESPACE';" | Out-String)
        if ($out -notmatch [regex]::Escape($Perm)) { throw 'perm default not persisted' }
    }
    if ($Temp) {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT property_value FROM database_properties WHERE property_name='DEFAULT_TEMP_TABLESPACE';" | Out-String)
        if ($out -notmatch [regex]::Escape($Temp)) { throw 'temp default not persisted' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ perm = $(if ($Perm) { $Perm } else { 'none' }); temp = $(if ($Temp) { $Temp } else { 'none' }) } -Msg 'default tablespaces set'
exit $script:EX_OK
