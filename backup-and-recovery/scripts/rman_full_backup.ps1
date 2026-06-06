# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rman_full_backup.ps1 - Scheduled RMAN FULL (level-0-equivalent) database backup
# PLUS ARCHIVELOG, with control/spfile autobackup. Behaviour-equivalent to
# rman_full_backup.sh. Dot-sources the oracle-dba-common helpers; never reinvents
# connect/log/guard logic.
#
#   --dry-run (DEFAULT) connect + VALIDATE the RMAN plan; back up NOTHING.
#   --execute           precheck -> RMAN backup -> postcheck (verify backupset).
#   Idempotent: a successful FULL within --window-hours (default 20) => noop.
#   --standby           Data Guard offload to the physical standby.
#
# Secrets: RMAN connect identifier resolves from the Oracle Wallet / external
# password store ($env:ODB_RMAN_TARGET, wallet-backed). NEVER a plaintext password.
# 19c & 23ai EE: identical syntax; see references/version-notes.md.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'backup'
$Task  = 'full-backup'
$Tier  = 'T2'
$RmanTemplate = Join-Path $PSScriptRoot '../rman/full.rman'

$RmanBin     = if ($env:ODB_RMAN_BIN) { $env:ODB_RMAN_BIN } else { 'rman' }
$RmanTarget  = if ($env:ODB_RMAN_TARGET) { $env:ODB_RMAN_TARGET } else { '/' }
$RmanCatalog = if ($env:ODB_RMAN_CATALOG) { $env:ODB_RMAN_CATALOG } else { '' }
$WindowHours = if ($env:ODB_FULL_WINDOW_HOURS) { [int]$env:ODB_FULL_WINDOW_HOURS } else { 20 }
$UseStandby  = $false

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'RMAN FULL backup ; --dry-run default, --execute to act'

# ---- arg parse (dry-run via helper; rest here) ------------------------------
for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '--standby'      { $UseStandby = $true }
        '--window-hours' { if ($i + 1 -lt $Args.Count) { $WindowHours = [int]$Args[$i + 1] } }
        '-h'             { Write-Output 'Usage: rman_full_backup.ps1 [--dry-run|--execute] [--standby] [--window-hours N]'; exit $script:EX_OK }
        '--help'         { Write-Output 'Usage: rman_full_backup.ps1 [--dry-run|--execute] [--standby] [--window-hours N]'; exit $script:EX_OK }
    }
}

Require-DryRun -Argv $Args | Out-Null

# ---- refuse plaintext RMAN creds (defense in depth atop the wallet rule) ----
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

# Idempotency: a COMPLETED level-0 FULL within the window? Scoped to
# input_type='DB FULL' ONLY (NOT 'DB INCR') so an intervening nightly level-1
# incremental does not suppress the scheduled weekly level-0 base.
function Test-AlreadyDone {
    $sql = @"
SELECT CASE WHEN COUNT(*) > 0 THEN 'FRESH' ELSE 'STALE' END AS state
FROM v`$rman_backup_job_details j
WHERE j.input_type = 'DB FULL'
  AND j.status = 'COMPLETED'
  AND j.end_time > SYSDATE - ($WindowHours/24);
"@
    $out = Connect-Db -Skill $Skill -Task $Task -Sql $sql 2>$null | Out-String
    return ($out -match 'FRESH')
}

function Invoke-Rman {
    param([ValidateSet('VALIDATE', 'EXECUTE')][string]$Mode)
    $connect = Get-RmanConnect
    $stamp   = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $rendered = Join-Path $env:TEMP "odb_${Skill}_${Task}_$stamp.rman"

    $lines = Get-Content -LiteralPath $RmanTemplate
    if ($Mode -eq 'VALIDATE') {
        # Comment out the mutating RUN{} block; keep SHOW/LIST/REPORT/VALIDATE.
        $inRun = $false; $outLines = @()
        foreach ($ln in $lines) {
            if ($ln -match '^RUN\s*\{') { $inRun = $true; $outLines += '# [dry-run] BACKUP block suppressed:'; $outLines += "# $ln"; continue }
            if ($inRun) { $outLines += "# $ln"; if ($ln -match '^\}') { $inRun = $false }; continue }
            $outLines += $ln
        }
        $lines = $outLines
    }

    # On a physical standby, comment out the Data Recovery Advisor line
    # (LIST FAILURE ALL) — DRA is single-instance-primary only and can error or
    # behave differently on a standby; it is advisory and must not fail the backup.
    if ($UseStandby) {
        $inDra = $false; $draLines = @()
        foreach ($ln in $lines) {
            if ($ln -match '^# >>> BEGIN DRA-LINE') { $inDra = $true; $draLines += $ln; continue }
            if ($ln -match '^# <<< END DRA-LINE')   { $inDra = $false; $draLines += $ln; continue }
            if ($inDra -and $ln -notmatch '^\s*#') { $draLines += "# [standby] DRA suppressed: $ln" } else { $draLines += $ln }
        }
        $lines = $draLines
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
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
        -Extra @{ target = 'standby' } -Msg 'Data Guard offload: targeting physical standby'
}

if (Test-AlreadyDone) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ window_h = $WindowHours } -Msg 'successful FULL already present within window; skipping'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] Validating RMAN FULL plan (no backup will be taken):')
    $rc = Invoke-Rman -Mode VALIDATE
    if ($rc -eq 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: RMAN plan validated; nothing backed up'
        exit $script:EX_OK
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'dry-run validation failed'
    exit $script:EX_GENERAL
}

# execute path. ScriptBlocks run via "& $ScriptBlock" in the same runspace, so
# script-scope vars/functions are in scope directly (no $using: — that is only
# for Invoke-Command/Start-Job).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'instance reachable + archivelog mode' -ScriptBlock {
    # Connect-Db streams (redacted) output then returns its rc as the final value.
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT log_mode FROM v$database;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne 0) { exit $script:EX_PRECHECK }

$rc = Invoke-Rman -Mode EXECUTE
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'RMAN FULL backup failed'
    exit $script:EX_GENERAL
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'completed FULL backupset present' -ScriptBlock {
    if (-not (Test-AlreadyDone)) { throw 'no completed FULL backup found' }
}
if ($qc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'no completed FULL backup found after run'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'full_backup_completed' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'RMAN FULL backup completed and verified'
exit $script:EX_OK
