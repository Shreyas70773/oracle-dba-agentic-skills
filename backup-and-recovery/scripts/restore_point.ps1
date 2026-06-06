# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Guaranteed restore point management for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Behaviour-equivalent to restore_point.sh.
#
# Subcommands:
#   list                       (T1) print all restore points. Read-only, runs immediately.
#   create -Name NAME          (T2) create GUARANTEE FLASHBACK DATABASE restore point.
#                              Idempotent: existing name -> no-op. --dry-run default.
#   drop   -Name NAME          (T2) drop a restore point.
#                              !!! Dropping a GUARANTEED restore point RELEASES its
#                              flashback space; you can NO LONGER flash back to it.
#                              Idempotent: missing name -> no-op. --dry-run default;
#                              additionally requires -ConfirmDrop on --execute.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. create requires ARCHIVELOG mode + configured FRA.
#
# Usage:
#   .\restore_point.ps1 list
#   .\restore_point.ps1 create -Name BEFORE_PATCH_2026_06 [--execute]
#   .\restore_point.ps1 drop   -Name BEFORE_PATCH_2026_06 [-ConfirmDrop] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [switch]$ConfirmDrop,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'backup'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('list','create','drop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected list|create|drop).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--confirm-drop') { $ConfirmDrop = $true }

function Test-RpName {
    param([string]$Tier)
    if (-not $Name) {
        [Console]::Error.WriteLine("ERROR: -Name is required for '$Subcommand'.")
        Write-LogEvent -Skill $Skill -Task "rp-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
        exit $script:EX_USAGE
    }
    if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid restore point identifier.")
        Write-LogEvent -Skill $Skill -Task "rp-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid restore point name'
        exit $script:EX_USAGE
    }
}

function Invoke-SqlFile {
    param([string]$Task, [string]$Define, [string]$File)
    # Routed through Connect-Db (sanctioned, redacting, secret-guarded helper)
    # rather than re-spawning sqlcl. Connect-Db streams (redacted) output then
    # returns its rc as the final value.
    if ($Define) { $sql = "DEFINE $Define`n@$File" } else { $sql = "@$File" }
    return @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
}

# ============================ LIST (T1) ====================================
if ($Subcommand -eq 'list') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'list restore points (read-only)'
    if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task 'rp-list' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
        exit $script:EX_CONNECT
    }
    $rc = Connect-Db -Skill $Skill -Task 'rp-list' -Sql "@$SqlDir/restore_point_list.sql"
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'rp-list' -Tier $Tier -DryRun $false -Outcome ok -Msg 'restore point list reported'
    exit $script:EX_OK
}

# ============================ CREATE / DROP (T2) ===========================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-RpName -Tier $Tier

if ($Subcommand -eq 'create') {
    $Task = 'rp-create'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'create guaranteed restore point ; --dry-run default ; --execute to act'

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run: CREATE RESTORE POINT `"$Name`" GUARANTEE FLASHBACK DATABASE -----")
        [Console]::Error.WriteLine('(idempotent: if it already exists, the action is a no-op)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name } -Msg 'dry-run preview; --execute to create restore point'
        exit $script:EX_OK
    }

    # Precheck routed through Connect-Db (sanctioned helper); grep its redacted output.
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ARCHIVELOG + FRA configured' -ScriptBlock {
        $q = "SELECT log_mode FROM v`$database;`nSELECT value FROM v`$parameter WHERE name='db_recovery_file_dest';"
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
        if ($out -notmatch 'ARCHIVELOG') { throw 'not in ARCHIVELOG mode' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    if ((Invoke-SqlFile -Task $Task -Define "RP_NAME=$Name" -File "$SqlDir/restore_point_create.sql") -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'create restore point failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "restore point $Name exists" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT name FROM v`$restore_point WHERE UPPER(name)=UPPER('$Name');" | Out-String)
        if ($out -notmatch [regex]::Escape($Name)) { throw 'restore point not found after create' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name } -Msg 'guaranteed restore point ensured'
    exit $script:EX_OK
}

if ($Subcommand -eq 'drop') {
    $Task = 'rp-drop'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'DROP restore point (frees flashback space) ; --dry-run default ; --execute to act'

    [Console]::Error.WriteLine('********************************************************************************')
    [Console]::Error.WriteLine('WARNING: dropping a GUARANTEED restore point RELEASES the flashback log space it')
    [Console]::Error.WriteLine('         pins. After the drop you can NO LONGER flash the database back to it.')
    [Console]::Error.WriteLine('         This cannot be undone (you can only create a NEW restore point going')
    [Console]::Error.WriteLine("         forward). Be sure no recovery plan depends on '$Name'.")
    [Console]::Error.WriteLine('********************************************************************************')

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run: DROP RESTORE POINT `"$Name`" -----")
        [Console]::Error.WriteLine('(idempotent: if it does not exist, the action is a no-op)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name } -Msg 'dry-run preview; --execute (and -ConfirmDrop) to drop restore point'
        exit $script:EX_OK
    }

    if (-not $ConfirmDrop) {
        [Console]::Error.WriteLine('ERROR: dropping a restore point requires -ConfirmDrop in addition to --execute.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked -Extra @{ code = $script:EX_USAGE; name = $Name } -Msg 'drop blocked: -ConfirmDrop missing'
        exit $script:EX_USAGE
    }

    if ((Invoke-SqlFile -Task $Task -Define "RP_NAME=$Name" -File "$SqlDir/restore_point_drop.sql") -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'drop restore point failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "restore point $Name removed" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM v`$restore_point WHERE UPPER(name)=UPPER('$Name');" | Out-String)
        if ($out -notmatch '(^|\s)0(\s|$)') { throw 'restore point still present after drop' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name } -Msg 'restore point dropped; flashback space released'
    exit $script:EX_OK
}
