# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; undrop=T2 (--dry-run default ; --execute to act)
#
# Flashback Drop = recover a table that was DROPped (and is still in the recyclebin) via
# FLASHBACK TABLE ... TO BEFORE DROP. Behaviour-equivalent to flashback_drop.sh. undrop is
# T2: --dry-run default, --execute to act.
#
# Subcommands:
#   list   [-Table NAME|ALL]                 (T1) list dropped objects in the recyclebin. Read-only.
#   undrop -Table ORIGINAL_NAME              (T2) FLASHBACK TABLE ... TO BEFORE DROP.
#          [-Owner SCHEMA] [-Rename NEW]      Idempotent. -Owner defaults to the connection schema.
#          [--execute]
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Recyclebin must be ON (the default).
#
# Usage:
#   .\flashback_drop.ps1 list
#   .\flashback_drop.ps1 list -Table EMPLOYEES
#   .\flashback_drop.ps1 undrop -Table EMPLOYEES [-Owner HR] [-Rename EMPLOYEES_RESTORED] --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Table = 'ALL',
    [string]$Rename = 'NONE',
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
if ($Subcommand -notin @('list','undrop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected list|undrop).")
    Show-Usage; exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident { param([string]$v) return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task "fb-drop-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# ============================ LIST (T1) ====================================
if ($Subcommand -eq 'list') {
    $Tier = 'T1'; $Task = 'fb-drop-list'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'list recyclebin (dropped objects available for undrop)'
    if ($Table -ne 'ALL' -and -not (Test-Ident $Table)) {
        [Console]::Error.WriteLine('ERROR: -Table must be a valid Oracle identifier or ALL.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Table'
        exit $script:EX_USAGE
    }
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE FB_TABLE=$Table`n@$SqlDir/recyclebin_list.sql")[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ table = $Table } -Msg 'recyclebin listed'
    exit $script:EX_OK
}

# ============================ UNDROP (T2) ==================================
$Tier = 'T2'; $Task = 'fb-drop'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'FLASHBACK TABLE TO BEFORE DROP ; --dry-run default ; --execute to act'

if (-not $Table -or $Table -eq 'ALL') {
    [Console]::Error.WriteLine('ERROR: undrop requires a specific -Table (the ORIGINAL name).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'undrop without specific -Table'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Table)) {
    [Console]::Error.WriteLine('ERROR: -Table must be a valid Oracle identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Table'
    exit $script:EX_USAGE
}
if ($Owner -and -not (Test-Ident $Owner)) {
    [Console]::Error.WriteLine('ERROR: -Owner must be a valid Oracle identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Owner'
    exit $script:EX_USAGE
}
if ($Rename -ne 'NONE' -and -not (Test-Ident $Rename)) {
    [Console]::Error.WriteLine('ERROR: -Rename must be a valid Oracle identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Rename'
    exit $script:EX_USAGE
}

# Default owner = the connection's own schema (USER) when not supplied.
$EffectiveOwner = $Owner
if (-not $EffectiveOwner) {
    $userOut = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF`nSELECT USER FROM dual;" | Out-String)
    $m = [regex]::Match($userOut, '(?m)^\s*([A-Z][A-Z0-9_$#]*)\s*$')
    if ($m.Success) { $EffectiveOwner = $m.Groups[1].Value }
}
if (-not $EffectiveOwner) {
    [Console]::Error.WriteLine('ERROR: could not resolve owner (pass -Owner).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'owner unresolved'
    exit $script:EX_CONNECT
}

if ($script:ODB_DRY_RUN) {
    if ($Rename -eq 'NONE') {
        [Console]::Error.WriteLine("----- [dry-run] would run: FLASHBACK TABLE `"$EffectiveOwner`".`"$Table`" TO BEFORE DROP -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run: FLASHBACK TABLE `"$EffectiveOwner`".`"$Table`" TO BEFORE DROP RENAME TO `"$Rename`" -----")
    }
    [Console]::Error.WriteLine('(idempotent: if already live and nothing matching is in the recyclebin, this is a no-op)')
    [Console]::Error.WriteLine("TIP: run 'flashback_drop.ps1 list -Table $Table' first to confirm the version to restore.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $EffectiveOwner; table = $Table } -Msg 'dry-run preview; --execute to undrop'
    exit $script:EX_OK
}

# Precheck: something to undrop OR already live.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'object recoverable or already live' -ScriptBlock {
    $q = "SELECT (SELECT COUNT(*) FROM dba_recyclebin WHERE owner=UPPER('$EffectiveOwner') AND UPPER(original_name)=UPPER('$Table') AND type='TABLE') + (SELECT COUNT(*) FROM dba_tables WHERE owner=UPPER('$EffectiveOwner') AND table_name=UPPER('$Table')) AS c FROM dual;"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'neither in recyclebin nor live' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$defines = @"
DEFINE FB_OWNER=$EffectiveOwner
DEFINE FB_TABLE=$Table
DEFINE FB_RENAME=$Rename
@$SqlDir/flashback_drop.sql
"@
if ((@(Connect-Db -Skill $Skill -Task $Task -Sql $defines)[-1]) -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; owner = $EffectiveOwner; table = $Table } -Msg 'undrop failed'
    exit $script:EX_GENERAL
}

$TargetName = if ($Rename -ne 'NONE') { $Rename } else { $Table }
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$EffectiveOwner.$TargetName is live" -ScriptBlock {
    $q = "SELECT COUNT(*) c FROM dba_tables WHERE owner=UPPER('$EffectiveOwner') AND table_name=UPPER('$TargetName');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'object not live after undrop' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $EffectiveOwner; table = $TargetName } -Msg 'table restored from recyclebin'
exit $script:EX_OK
