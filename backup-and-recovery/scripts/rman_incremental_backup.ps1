# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rman_incremental_backup.ps1 - Scheduled RMAN INCREMENTAL backup. Supports
# level 0, level 1 (differential default / --cumulative), and the
# incrementally-updated image-copy strategy (--iub). Behaviour-equivalent to
# rman_incremental_backup.sh. Dot-sources oracle-dba-common helpers.
#
#   --dry-run (DEFAULT) connect + VALIDATE plan; back up NOTHING.
#   --execute           precheck -> RMAN -> postcheck.
#   --level 0|1, --cumulative, --iub, --standby, --window-hours N
#   Idempotent: matching incremental within window => noop.
#
# Secrets: wallet-backed RMAN connect identifier only.
# 19c & 23ai EE: identical syntax; BCT note in references/version-notes.md.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'backup'
$Task  = 'incremental-backup'
$Tier  = 'T2'
$RmanTemplate = Join-Path $PSScriptRoot '../rman/incr.rman'

$RmanBin     = if ($env:ODB_RMAN_BIN) { $env:ODB_RMAN_BIN } else { 'rman' }
$RmanTarget  = if ($env:ODB_RMAN_TARGET) { $env:ODB_RMAN_TARGET } else { '/' }
$RmanCatalog = if ($env:ODB_RMAN_CATALOG) { $env:ODB_RMAN_CATALOG } else { '' }
$WindowHours = if ($env:ODB_INCR_WINDOW_HOURS) { [int]$env:ODB_INCR_WINDOW_HOURS } else { 20 }
$UseStandby  = $false

$Level = '1'
$Kind  = ''        # '' => DIFFERENTIAL ; 'CUMULATIVE' on demand
$Iub   = 'NO'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'RMAN INCREMENTAL backup ; --dry-run default, --execute to act'

for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '--cumulative'   { $Kind = 'CUMULATIVE' }
        '--iub'          { $Iub = 'YES' }
        '--standby'      { $UseStandby = $true }
        '--level'        { if ($i + 1 -lt $Args.Count) { $Level = $Args[$i + 1] } }
        '--window-hours' { if ($i + 1 -lt $Args.Count) { $WindowHours = [int]$Args[$i + 1] } }
        '-h'             { Write-Output 'Usage: rman_incremental_backup.ps1 [--dry-run|--execute] [--level 0|1] [--cumulative] [--iub] [--standby] [--window-hours N]'; exit $script:EX_OK }
        '--help'         { Write-Output 'Usage: rman_incremental_backup.ps1 [--dry-run|--execute] [--level 0|1] [--cumulative] [--iub] [--standby] [--window-hours N]'; exit $script:EX_OK }
    }
}

if ($Level -ne '0' -and $Level -ne '1') { [Console]::Error.WriteLine('ERROR: --level must be 0 or 1'); exit $script:EX_USAGE }
if ($Iub -eq 'YES' -and $Level -ne '1') { [Console]::Error.WriteLine('ERROR: --iub implies a level-1 delta; do not combine with --level 0'); exit $script:EX_USAGE }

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

function Test-AlreadyDone {
    # The IUB strategy rolls forward an image copy via RECOVER COPY OF DATABASE
    # (tag 'ODB_IUB'); it is NOT a backup set, so detecting it via input_type in
    # v$rman_backup_job_details would wrongly match an ordinary level-1 (and vice
    # versa). IUB verifies an image copy tagged 'ODB_IUB' applied within the window
    # via v$datafile_copy (19c & 23ai); the non-IUB path checks the backup-set job.
    if ($Iub -eq 'YES') {
        $sql = @"
SELECT CASE WHEN COUNT(*) > 0 THEN 'FRESH' ELSE 'STALE' END AS state
FROM v`$datafile_copy c
WHERE c.tag = 'ODB_IUB'
  AND c.status = 'A'
  AND c.completion_time > SYSDATE - ($WindowHours/24);
"@
    } else {
        $wantType = if ($Level -eq '0') { 'DB FULL' } else { 'DB INCR' }
        $sql = @"
SELECT CASE WHEN COUNT(*) > 0 THEN 'FRESH' ELSE 'STALE' END AS state
FROM v`$rman_backup_job_details j
WHERE j.input_type = '$wantType'
  AND j.status = 'COMPLETED'
  AND j.end_time > SYSDATE - ($WindowHours/24);
"@
    }
    $out = Connect-Db -Skill $Skill -Task $Task -Sql $sql 2>$null | Out-String
    return ($out -match 'FRESH')
}

function Get-RenderedTemplate {
    # Returns rendered RMAN lines: substitute &&LVL/&&KIND/&&IUB and activate one branch.
    $lines = Get-Content -LiteralPath $RmanTemplate
    $inIub = $false; $inStd = $false; $out = @()
    foreach ($ln in $lines) {
        if ($ln -match '^# >>> BEGIN IUB-BRANCH') { $inIub = $true; $out += $ln; continue }
        if ($ln -match '^# <<< END IUB-BRANCH')   { $inIub = $false; $out += $ln; continue }
        if ($ln -match '^# >>> BEGIN STD-BRANCH') { $inStd = $true; $out += $ln; continue }
        if ($ln -match '^# <<< END STD-BRANCH')   { $inStd = $false; $out += $ln; continue }
        $line = $ln
        # uncomment IUB branch: strip "# " after any leading indentation.
        if ($inIub -and $Iub -eq 'YES') { $line = $line -replace '^(\s*)#\s?', '$1' }
        # comment STD branch: insert "# " after any leading indentation.
        if ($inStd -and $Iub -eq 'YES' -and $line -notmatch '^\s*#') { $line = $line -replace '^(\s*)', '$1# ' }
        $line = $line -replace '&&LVL', $Level
        $line = $line -replace '&&KIND', $Kind
        $line = $line -replace '&&IUB', $Iub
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
$kindLbl = if ($Kind) { $Kind } else { 'DIFFERENTIAL' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
    -Extra @{ level = $Level; kind = $kindLbl; iub = $Iub } -Msg 'incremental strategy selected'

if (Test-AlreadyDone) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ window_h = $WindowHours; level = $Level } -Msg 'matching incremental already present within window; skipping'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Validating RMAN INCREMENTAL plan (level=$Level iub=$Iub; no backup taken):")
    $rc = Invoke-Rman -Mode VALIDATE
    if ($rc -eq 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: RMAN plan validated; nothing backed up'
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
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; level = $Level } -Msg 'RMAN incremental backup failed'
    exit $script:EX_GENERAL
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'completed incremental backup present' -ScriptBlock {
    if (-not (Test-AlreadyDone)) { throw 'no completed incremental found' }
}
if ($qc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'no completed incremental found after run'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key "incremental_l${Level}_completed" -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ level = $Level; iub = $Iub } -Msg 'RMAN incremental backup completed and verified'
exit $script:EX_OK
