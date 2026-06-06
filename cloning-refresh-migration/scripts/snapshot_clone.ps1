# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Snapshot / storage-based clone orchestration for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to snapshot_clone.sh.
#
# What it does (the REVERSIBLE, T2 part of snapshot cloning):
#   * -Action begin    : ALTER DATABASE BEGIN BACKUP so an OPEN-database storage snapshot
#                        is application-consistent. Reversible by end.
#   * -Action end      : ALTER DATABASE END BACKUP. The natural rollback of begin.
#   * -Action snapshot : invoke the SITE storage-snapshot hook (-SnapCmd) between begin/end.
#   * -Action provision: full safe sequence begin -> hook -> end (END BACKUP always runs).
#
# Mounting/renaming the snapshot as a NEW database + OPEN RESETLOGS is DESTRUCTIVE/
# structural and lives in references/runbooks.md#snapshot-clone - NOT here.
#
# Idempotent: begin no-ops if already in BEGIN BACKUP; end no-ops if no files ACTIVE.
#
# Credentials: in-DB calls go through the SQLcl saved wallet connection dba_ai_conn.
# The storage hook must not contain plaintext DB credentials (guarded).
#
# Usage:
#   .\snapshot_clone.ps1 -Action provision -SnapCmd "C:\site\snap_take.ps1 VOLGRP" -Execute
#   .\snapshot_clone.ps1 -Action begin -Execute
#   .\snapshot_clone.ps1 -Action end   -Execute
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

[CmdletBinding()]
param(
    [ValidateSet('begin','end','snapshot','provision')][string]$Action,
    [string]$SnapCmd,
    [string]$Pdb,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'snapshot-clone'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'snapshot clone orchestration ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 32 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Action) {
    [Console]::Error.WriteLine('ERROR: -Action is required (begin|end|snapshot|provision).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Action'
    exit $script:EX_USAGE
}
if (($Action -eq 'snapshot' -or $Action -eq 'provision') -and -not $SnapCmd) {
    [Console]::Error.WriteLine("ERROR: -SnapCmd is required for action '$Action'.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "missing -SnapCmd for $Action"
    exit $script:EX_USAGE
}
if ($SnapCmd -and ($SnapCmd -match '.+/.+@' -or $SnapCmd -match '(?i)password=' -or $SnapCmd -match '(?i)identified by ')) {
    [Console]::Error.WriteLine('ERROR: -SnapCmd appears to contain plaintext credentials; refused.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in snap-cmd'
    exit $script:EX_SECRET
}

$SqlBegin     = "WHENEVER SQLERROR EXIT 1`nALTER DATABASE BEGIN BACKUP;"
$SqlEnd       = "WHENEVER SQLERROR EXIT 1`nALTER DATABASE END BACKUP;"
$SqlActiveCnt = "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT COUNT(*) FROM v`$backup WHERE status = 'ACTIVE';"

function Get-ActiveCount {
    try {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql $SqlActiveCnt | Out-String)
        $m = [regex]::Match($out, '(?m)^\s*(\d+)\s*$')
        if ($m.Success) { return [int]$m.Groups[1].Value }
    } catch { }
    return $null
}

function Invoke-Begin {
    $cnt = Get-ActiveCount
    if ($null -ne $cnt -and $cnt -gt 0) {
        [Console]::Error.WriteLine("[noop] database already in BEGIN BACKUP ($cnt file(s) ACTIVE).")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ active = $cnt } -Msg 'begin backup already active; idempotent no-op'
        return 0
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'issuing ALTER DATABASE BEGIN BACKUP'
    return (Connect-Db -Skill $Skill -Task $Task -Sql $SqlBegin)
}

function Invoke-End {
    $cnt = Get-ActiveCount
    if ($null -ne $cnt -and $cnt -eq 0) {
        [Console]::Error.WriteLine('[noop] no datafiles ACTIVE; already out of hot-backup mode.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ active = 0 } -Msg 'end backup already done; idempotent no-op'
        return 0
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'issuing ALTER DATABASE END BACKUP'
    return (Connect-Db -Skill $Skill -Task $Task -Sql $SqlEnd)
}

function Invoke-SnapshotHook {
    [Console]::Error.WriteLine("[snapshot] invoking site storage hook: $SnapCmd")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ hook = 'present' } -Msg 'invoking storage snapshot hook'
    $out = & cmd /c $SnapCmd 2>&1
    $rc  = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }
    return $rc
}

# ---- DRY-RUN path ---------------------------------------------------------------
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] snapshot clone plan (action=$Action) -----")
    switch ($Action) {
        'begin'    { [Console]::Error.WriteLine('WOULD run via dba_ai_conn: ALTER DATABASE BEGIN BACKUP;') }
        'end'      { [Console]::Error.WriteLine('WOULD run via dba_ai_conn: ALTER DATABASE END BACKUP;') }
        'snapshot' { [Console]::Error.WriteLine("WOULD invoke storage hook: $SnapCmd") }
        'provision' {
            [Console]::Error.WriteLine('WOULD: 1) ALTER DATABASE BEGIN BACKUP;')
            [Console]::Error.WriteLine("WOULD: 2) invoke storage hook: $SnapCmd")
            [Console]::Error.WriteLine('WOULD: 3) ALTER DATABASE END BACKUP; (always, even if hook fails)')
        }
    }
    [Console]::Error.WriteLine('NOTE: mounting/renaming the snapshot as a new DB is TIER-3; see runbooks.md#snapshot-clone')
    $pdbTag = if ($Pdb) { $Pdb } else { 'none' }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ action = $Action; pdb = $pdbTag } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# ---- EXECUTE path ---------------------------------------------------------------
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'datafiles snapshot-safe' -ScriptBlock {
    $crc = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/snapshot_clone_readiness.sql"
    if ($crc -ne $script:EX_OK) { throw "precheck connect rc=$crc" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$RC = 0
switch ($Action) {
    'begin'    { $RC = Invoke-Begin }
    'end'      { $RC = Invoke-End }
    'snapshot' { $RC = Invoke-SnapshotHook }
    'provision' {
        $RC = Invoke-Begin
        if ($RC -eq 0) {
            try {
                $RC = Invoke-SnapshotHook
            } finally {
                # ALWAYS end-backup, even if the hook failed.
                $endRc = Invoke-End
                if ($RC -eq 0 -and $endRc -ne 0) { $RC = $endRc }
            }
        }
    }
}

if ($RC -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; action = $Action; rc = $RC } -Msg 'snapshot clone action failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "hot-backup state as expected after $Action" -ScriptBlock {
    $cnt = Get-ActiveCount
    if ($Action -eq 'begin') {
        if (-not ($null -ne $cnt -and $cnt -gt 0)) { throw 'expected files ACTIVE after begin' }
    } else {
        if (-not ($null -ne $cnt -and $cnt -eq 0)) { throw 'expected no files ACTIVE' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'snapshot_action_rc' -Value '0'
$pdbTag = if ($Pdb) { $Pdb } else { 'none' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ action = $Action; pdb = $pdbTag } -Msg 'snapshot clone action completed'
exit $script:EX_OK
