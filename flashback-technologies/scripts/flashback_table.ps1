# TIER: T2 | REVERSIBLE | FLASHBACK TABLE ... TO {SCN|TIMESTAMP|RESTORE POINT} (--dry-run default ; --execute to act)
#
# Rewinds the CONTENT of ONE table to a past point using UNDO (or Flashback Data Archive
# history), WITHOUT taking the whole database back. Behaviour-equivalent to flashback_table.sh.
# Reversible -> T2: --dry-run is the DEFAULT, --execute required to act.
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials.
#
# Usage:
#   .\flashback_table.ps1 -Owner HR -Table EMPLOYEES `
#       -Target "TIMESTAMP (SYSTIMESTAMP - INTERVAL '30' MINUTE)" --execute
#   .\flashback_table.ps1 -Owner HR -Table EMPLOYEES -Target "SCN 12345678" --execute
#   .\flashback_table.ps1 -Owner HR -Table EMPLOYEES -Target "RESTORE POINT BEFORE_BATCH" --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Table,
    [string]$Target,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }

$Task = 'fb-table'
$Tier = 'T2'
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'FLASHBACK TABLE to a past point ; --dry-run default ; --execute to act'

function Test-Ident { param([string]$v) return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Table -or -not $Target) {
    [Console]::Error.WriteLine('ERROR: -Owner, -Table and -Target are all required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Owner/-Table/-Target'
    Show-Usage; exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Table)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Table must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner/table identifier'
    exit $script:EX_USAGE
}

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# ---- DRY-RUN: preview only, change nothing ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: FLASHBACK TABLE `"$Owner`".`"$Table`" TO $Target -----")
    [Console]::Error.WriteLine('(row movement will be enabled if not already; idempotent on re-run)')
    [Console]::Error.WriteLine("TIP: inspect the past state first with flashback_query.ps1 -Owner $Owner -Table $Table -AsOf `"$Target`"")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $Owner; table = $Table } -Msg 'dry-run preview; --execute to flashback table'
    exit $script:EX_OK
}

# ---- Precheck: table exists and is reachable ----
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "table $Owner.$Table exists" -ScriptBlock {
    $q = "SELECT COUNT(*) c FROM dba_tables WHERE owner=UPPER('$Owner') AND table_name=UPPER('$Table');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'table not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

# ---- Action ----
$defines = @"
DEFINE FB_OWNER=$Owner
DEFINE FB_TABLE=$Table
DEFINE FB_TARGET=$Target
@$SqlDir/flashback_table.sql
"@
if ((@(Connect-Db -Skill $Skill -Task $Task -Sql $defines)[-1]) -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; owner = $Owner; table = $Table } -Msg 'flashback table failed'
    exit $script:EX_GENERAL
}

# ---- Postcheck: row movement enabled ----
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "row movement enabled on $Owner.$Table" -ScriptBlock {
    $q = "SELECT row_movement FROM dba_tables WHERE owner=UPPER('$Owner') AND table_name=UPPER('$Table');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch 'ENABLED') { throw 'row movement not enabled after flashback' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; table = $Table } -Msg 'table flashed back; pre-flashback SCN logged for reversal'
exit $script:EX_OK
