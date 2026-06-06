# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; setup=T2 (--dry-run default ; --execute to act)
#
# Flashback Data Archive (FDA, "Total Recall") = long-term, secure, automatic row history
# beyond UNDO retention. Behaviour-equivalent to fda.sh. setup is T2: --dry-run default,
# --execute to act. Enabling archiving does NOT rewrite data — capture begins going forward.
#
# Subcommands:
#   status                                   (T1) report archives, tablespaces, archive-enabled
#                                            tables, default archive. Read-only.
#   setup -Name FDA -Tbs TBS -Retain DAYS    (T2) ensure a flashback archive exists (CREATE or
#         [-Quota MB] [-Default]              ALTER retention idempotently) and, optionally,
#         [-Owner SCHEMA -Table TABLE]        enable archiving on a table.
#         [--execute]
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Needs FLASHBACK ARCHIVE ADMINISTER (or equivalent) granted.
#
# Usage:
#   .\fda.ps1 status
#   .\fda.ps1 setup -Name FBA_7Y -Tbs FDA_TBS -Retain 2555 -Quota 10240 -Default --execute
#   .\fda.ps1 setup -Name FBA_7Y -Tbs FDA_TBS -Retain 2555 -Owner HR -Table EMPLOYEES --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [string]$Tbs,
    [string]$Retain,
    [string]$Quota = '0',
    [switch]$Default,
    [string]$Owner = 'NONE',
    [string]$Table = 'NONE',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'flashback'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 26 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('status','setup')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected status|setup).")
    Show-Usage; exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--default') { $Default = $true }

function Test-Ident { param([string]$v) return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }
function Test-Num   { param([string]$v) return ($v -match '^[0-9]+$') }

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task "fda-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'report flashback data archive configuration (read-only)'
    $rc = @(Connect-Db -Skill $Skill -Task 'fda-status' -Sql "@$SqlDir/fda_status.sql")[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'fda-status' -Tier $Tier -DryRun $false -Outcome ok -Msg 'FDA status reported'
    exit $script:EX_OK
}

# ============================ SETUP (T2) ===================================
$Tier = 'T2'; $Task = 'fda-setup'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ensure flashback data archive + (optional) enable on a table ; --dry-run default ; --execute to act'
$DefaultStr = if ($Default) { 'yes' } else { 'no' }

if (-not $Name -or -not $Tbs -or -not $Retain) {
    [Console]::Error.WriteLine('ERROR: setup requires -Name, -Tbs and -Retain.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name/-Tbs/-Retain'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Name) -or -not (Test-Ident $Tbs)) {
    [Console]::Error.WriteLine('ERROR: -Name/-Tbs must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Name/-Tbs'
    exit $script:EX_USAGE
}
if (-not (Test-Num $Retain) -or -not (Test-Num $Quota)) {
    [Console]::Error.WriteLine('ERROR: -Retain and -Quota must be integers (days / MB).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'non-numeric -Retain/-Quota'
    exit $script:EX_USAGE
}
if ($Owner -ne 'NONE' -or $Table -ne 'NONE') {
    if ($Owner -eq 'NONE' -or $Table -eq 'NONE') {
        [Console]::Error.WriteLine('ERROR: enabling on a table needs BOTH -Owner and -Table.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'owner/table must be paired'
        exit $script:EX_USAGE
    }
    if (-not (Test-Ident $Owner) -or -not (Test-Ident $Table)) {
        [Console]::Error.WriteLine('ERROR: -Owner/-Table must be valid Oracle identifiers.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Owner/-Table'
        exit $script:EX_USAGE
    }
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would ensure FLASHBACK ARCHIVE `"$Name`" on tablespace `"$Tbs`" -----")
    [Console]::Error.WriteLine("    retention=${Retain}d quota=${Quota}MB default=$DefaultStr")
    if ($Owner -ne 'NONE') { [Console]::Error.WriteLine("    and would enable archiving on $Owner.$Table") }
    [Console]::Error.WriteLine('(idempotent: existing archive -> ALTER retention if needed; already-archived table -> no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ fda = $Name; tbs = $Tbs } -Msg 'dry-run preview; --execute to set up FDA'
    exit $script:EX_OK
}

# Precheck: target tablespace exists.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "tablespace $Tbs exists" -ScriptBlock {
    $q = "SELECT COUNT(*) c FROM dba_tablespaces WHERE tablespace_name=UPPER('$Tbs');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'tablespace not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$defines = @"
DEFINE FDA_NAME=$Name
DEFINE FDA_TBS=$Tbs
DEFINE FDA_QUOTA=$Quota
DEFINE FDA_RETAIN=$Retain
DEFINE FDA_OWNER=$Owner
DEFINE FDA_TABLE=$Table
DEFINE FDA_DEFAULT=$DefaultStr
@$SqlDir/fda_setup.sql
"@
if ((@(Connect-Db -Skill $Skill -Task $Task -Sql $defines)[-1]) -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; fda = $Name } -Msg 'FDA setup failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "flashback archive $Name exists" -ScriptBlock {
    $q = "SELECT COUNT(*) c FROM dba_flashback_archive WHERE flashback_archive_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'flashback archive not found after setup' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ fda = $Name; tbs = $Tbs; retain = $Retain } -Msg 'flashback data archive ensured'
exit $script:EX_OK
