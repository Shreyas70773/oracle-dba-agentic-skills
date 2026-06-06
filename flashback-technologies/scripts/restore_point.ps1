# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Restore point management for the flashback family (Oracle 19c & 23ai, EE,
# single_instance / Data Guard). Behaviour-equivalent to restore_point.sh.
#   * NORMAL    restore point  -> lightweight SCN/time alias (no space pinned).
#   * GUARANTEED restore point -> GUARANTEE FLASHBACK DATABASE: pins flashback logs so you can
#                                 FLASHBACK DATABASE back to it later (that rewind is itself T3).
#
# Subcommands:
#   list                          (T1) print all restore points + flashback DB window. Read-only.
#   create -Name NAME [-Guarantee] (T2) CREATE RESTORE POINT (-Guarantee for a guaranteed RP).
#          [--execute]            Idempotent: existing name -> no-op. --dry-run default.
#   drop   -Name NAME             (T2) DROP RESTORE POINT.
#          [-ConfirmDrop]         !!! Dropping a GUARANTEED RP RELEASES its flashback space.
#          [--execute]            Idempotent: missing name -> no-op. Requires -ConfirmDrop on --execute.
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. A GUARANTEED restore point requires ARCHIVELOG + configured FRA.
#
# Usage:
#   .\restore_point.ps1 list
#   .\restore_point.ps1 create -Name BEFORE_PATCH_2026_06 -Guarantee --execute
#   .\restore_point.ps1 drop   -Name BEFORE_PATCH_2026_06 -ConfirmDrop --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [switch]$Guarantee,
    [switch]$ConfirmDrop,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('list','create','drop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected list|create|drop).")
    Show-Usage; exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--confirm-drop') { $ConfirmDrop = $true }
if ($Rest -contains '--guarantee')    { $Guarantee   = $true }

function Invoke-SqlFile {
    param([string]$Task, [string]$Define, [string]$File)
    if ($Define) { $sql = "DEFINE $Define`n@$File" } else { $sql = "@$File" }
    return @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
}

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

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task "rp-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# ============================ LIST (T1) ====================================
if ($Subcommand -eq 'list') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'list restore points + flashback DB window (read-only)'
    $rc = @(Connect-Db -Skill $Skill -Task 'rp-list' -Sql "@$SqlDir/restore_point_list.sql")[-1]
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
$GuaranteeStr = if ($Guarantee) { 'yes' } else { 'no' }

if ($Subcommand -eq 'create') {
    $Task = 'rp-create'
    $kind = if ($Guarantee) { 'GUARANTEED' } else { 'normal' }
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "create $kind restore point ; --dry-run default ; --execute to act"

    if ($script:ODB_DRY_RUN) {
        if ($Guarantee) {
            [Console]::Error.WriteLine("----- [dry-run] would run: CREATE RESTORE POINT `"$Name`" GUARANTEE FLASHBACK DATABASE -----")
        } else {
            [Console]::Error.WriteLine("----- [dry-run] would run: CREATE RESTORE POINT `"$Name`" -----")
        }
        [Console]::Error.WriteLine('(idempotent: if it already exists, the action is a no-op)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; guarantee = $GuaranteeStr } -Msg 'dry-run preview; --execute to create restore point'
        exit $script:EX_OK
    }

    # GUARANTEED RP requires ARCHIVELOG mode AND a configured FRA (db_recovery_file_dest).
    # Match 'log_mode=ARCHIVELOG' explicitly so NOARCHIVELOG does NOT pass, and require a
    # non-empty FRA destination — the old check matched bare 'ARCHIVELOG' (also in NOARCHIVELOG)
    # and never verified the FRA.
    if ($Guarantee) {
        $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ARCHIVELOG + FRA configured (guaranteed RP)' -ScriptBlock {
            $q = "SET HEADING OFF FEEDBACK OFF`nSELECT 'KEYVAL log_mode=' || log_mode FROM v`$database;`nSELECT 'KEYVAL fra_dest=' || NVL(value,'NONE') FROM v`$parameter WHERE name='db_recovery_file_dest';"
            $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
            if ($out -notmatch 'KEYVAL log_mode=ARCHIVELOG' -or $out -match 'KEYVAL log_mode=NOARCHIVELOG') { throw 'not in ARCHIVELOG mode' }
            if ($out -notmatch 'KEYVAL fra_dest=\S' -or $out -match 'KEYVAL fra_dest=NONE\s*$') { throw 'no FRA (db_recovery_file_dest) configured' }
        }
        if ($rc -ne $script:EX_OK) {
            [Console]::Error.WriteLine('ERROR: a GUARANTEED restore point needs ARCHIVELOG mode AND a configured FRA (db_recovery_file_dest).')
            exit $rc
        }
    }

    if ((Invoke-SqlFile -Task $Task -Define "RP_NAME=$Name RP_GUARANTEE=$GuaranteeStr" -File "$SqlDir/restore_point_create.sql") -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'create restore point failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "restore point $Name exists" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT name FROM v`$restore_point WHERE UPPER(name)=UPPER('$Name');" | Out-String)
        if ($out -notmatch [regex]::Escape($Name)) { throw 'restore point not found after create' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; guarantee = $GuaranteeStr } -Msg 'restore point ensured'
    exit $script:EX_OK
}

if ($Subcommand -eq 'drop') {
    $Task = 'rp-drop'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'DROP restore point (frees flashback space) ; --dry-run default ; --execute to act'

    [Console]::Error.WriteLine('********************************************************************************')
    [Console]::Error.WriteLine('WARNING: dropping a GUARANTEED restore point RELEASES the flashback log space it')
    [Console]::Error.WriteLine('         pins. After the drop you can NO LONGER flash the database back to it.')
    [Console]::Error.WriteLine("         Be sure no recovery plan depends on '$Name'.")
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
