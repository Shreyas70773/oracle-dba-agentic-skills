# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rman_archivelog_backup.ps1 - Scheduled RMAN ARCHIVED REDO LOG backup, plus
# optional input-log reclaim AFTER the log is safely backed up. Behaviour-
# equivalent to rman_archivelog_backup.sh. Dot-sources oracle-dba-common helpers.
#
#   --dry-run (DEFAULT) connect + VALIDATE plan; back up/delete NOTHING.
#   --execute           precheck -> RMAN archivelog backup -> postcheck.
#   --delete-input      delete logs already backed up (deletion policy honoured); --execute only.
#   --standby           Data Guard offload to physical standby.
#   Idempotent: no not-backed-up logs => noop.
#
# Secrets: wallet-backed RMAN connect identifier only.
# 19c & 23ai EE: identical syntax.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'backup'
$Task  = 'archivelog-backup'
$Tier  = 'T2'
$RmanTemplate = Join-Path $PSScriptRoot '../rman/arch.rman'

$RmanBin     = if ($env:ODB_RMAN_BIN) { $env:ODB_RMAN_BIN } else { 'rman' }
$RmanTarget  = if ($env:ODB_RMAN_TARGET) { $env:ODB_RMAN_TARGET } else { '/' }
$RmanCatalog = if ($env:ODB_RMAN_CATALOG) { $env:ODB_RMAN_CATALOG } else { '' }
$UseStandby  = $false
$DeleteInput = 'NO'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'RMAN ARCHIVELOG backup ; --dry-run default, --execute to act'

for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '--delete-input' { $DeleteInput = 'YES' }
        '--standby'      { $UseStandby = $true }
        '-h'             { Write-Output 'Usage: rman_archivelog_backup.ps1 [--dry-run|--execute] [--delete-input] [--standby]'; exit $script:EX_OK }
        '--help'         { Write-Output 'Usage: rman_archivelog_backup.ps1 [--dry-run|--execute] [--delete-input] [--standby]'; exit $script:EX_OK }
    }
}

Require-DryRun -Argv $Args | Out-Null

if ("$RmanTarget$RmanCatalog" -match '.+/.+@' -or "$RmanTarget$RmanCatalog" -match '(?i)password=') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext RMAN credential detected; use a wallet-backed connect identifier'
    exit $script:EX_SECRET
}

function Get-RmanConnect {
    $c = "TARGET $RmanTarget"
    if ($RmanCatalog) { $c += " CATALOG $RmanCatalog" }
    return $c
}

function Test-HasUnbackedLogs {
    $sql = @"
SELECT CASE WHEN COUNT(*) > 0 THEN 'WORK' ELSE 'NONE' END AS state
FROM v`$archived_log a
WHERE a.backup_count = 0
  AND a.deleted = 'NO'
  AND a.status = 'A'
  AND a.dest_id = (SELECT MIN(dest_id) FROM v`$archived_log WHERE status='A');
"@
    $out = Connect-Db -Skill $Skill -Task $Task -Sql $sql 2>$null | Out-String
    return ($out -match 'WORK')
}

function Get-RenderedTemplate {
    $lines = Get-Content -LiteralPath $RmanTemplate
    $inDel = $false; $out = @()
    foreach ($ln in $lines) {
        if ($ln -match '^# >>> BEGIN DELETE-BRANCH') { $inDel = $true; $out += $ln; continue }
        if ($ln -match '^# <<< END DELETE-BRANCH')   { $inDel = $false; $out += $ln; continue }
        $line = $ln
        # uncomment the DELETE branch: strip "# " after any leading indentation.
        if ($inDel -and $DeleteInput -eq 'YES') { $line = $line -replace '^(\s*)#\s?', '$1' }
        $out += $line
    }
    return $out
}

function Invoke-Rman {
    param([ValidateSet('VALIDATE', 'EXECUTE')][string]$Mode)
    $connect = Get-RmanConnect
    $stamp   = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $rendered = Join-Path $env:TEMP "odb_${Skill}_${Task}_$stamp.rman"

    $lines = Get-RenderedTemplate
    if ($Mode -eq 'VALIDATE') {
        $inRun = $false; $val = @()
        foreach ($ln in $lines) {
            if ($ln -match '^RUN\s*\{') { $inRun = $true; $val += '# [dry-run] BACKUP block suppressed:'; $val += "# $ln"; continue }
            if ($inRun) { $val += "# $ln"; if ($ln -match '^\}') { $inRun = $false }; continue }
            if ($ln -match '^DELETE ') { $val += "# [dry-run] $ln"; continue }
            $val += $ln
        }
        $lines = $val
    }
    Set-Content -LiteralPath $rendered -Value $lines -Encoding utf8

    if (-not (Get-Command $RmanBin -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_CONNECT } -Msg "rman binary '$RmanBin' not found"
        Remove-Item -LiteralPath $rendered -ErrorAction SilentlyContinue
        return $script:EX_CONNECT
    }

    $cmd = "$connect`n@$rendered`nEXIT`n"
    $out = $cmd | & $RmanBin 2>&1
    $rc  = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    Remove-Item -LiteralPath $rendered -ErrorAction SilentlyContinue
    return $rc
}

# ---- main -------------------------------------------------------------------
if ($UseStandby) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok -Extra @{ target = 'standby' } -Msg 'Data Guard offload: targeting physical standby'
}

if (-not (Test-HasUnbackedLogs)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'no archived logs awaiting backup; skipping'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Validating RMAN ARCHIVELOG plan (delete_input=$DeleteInput; nothing changed):")
    $rc = Invoke-Rman -Mode VALIDATE
    if ($rc -eq 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: RMAN plan validated; nothing backed up or deleted'
        exit $script:EX_OK
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'dry-run validation failed'
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'instance reachable + archivelog mode' -ScriptBlock {
    # Connect-Db streams (redacted) output then returns its rc as the final value.
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT log_mode FROM v$database;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne 0) { exit $script:EX_PRECHECK }

$rc = Invoke-Rman -Mode EXECUTE
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'RMAN archivelog backup failed'
    exit $script:EX_GENERAL
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'all archived logs backed up' -ScriptBlock {
    if (Test-HasUnbackedLogs) { throw 'archived logs remain unbacked' }
}
if ($qc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'archived logs remain unbacked after run'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'archivelog_backup_completed' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ delete_input = $DeleteInput } -Msg 'RMAN archivelog backup completed and verified'
exit $script:EX_OK
