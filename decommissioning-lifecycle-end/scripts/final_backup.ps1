# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Final backup before decommission (L2) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to final_backup.sh.
#
# What it does:
#   * Takes a TAGGED, KEEP (archival) whole-database RMAN backup + archived logs +
#     controlfile/spfile autobackup, so a retired database can still be restored
#     for the legal/retention window. The KEEP UNTIL/FOREVER policy exempts this
#     backup set from the normal retention prune.
#   * Idempotent: if a COMPLETED backup carrying the same decommission tag already
#     exists within -WindowHours -> no-op (exit 0). Re-runnable safely.
#   * Dry-run is DEFAULT: prints the exact RMAN script + connection plan, runs
#     nothing. Pass -Execute (or --execute) to actually take the backup.
#
# WHY T2 (not T3): a backup is purely ADDITIVE - it only writes new backup pieces,
# it never mutates or removes live data. Nothing here is destructive, so it is
# reversible/low-blast-radius and may self-execute with -Execute. (The DESTRUCTION
# this protects - shutdown/drop/wipe - is T3 and lives in references/runbooks.md.)
#
# Credentials: RMAN connects with OS/wallet auth only. -Target defaults to '/'
#   (local OS auth) or an @wallet_alias. A recovery catalog (optional) is referenced
#   by a wallet alias via -Catalog. NEVER pass user/password on argv.
#
# Usage:
#   .\final_backup.ps1 -Tag DECOMM_<DB> [options] -Execute
#
# Exit codes (see _common conventions): 0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [string]$Tag,
    [string]$KeepUntil,
    [string]$Target = '/',
    [string]$Catalog,
    [ValidateSet('disk','sbt')][string]$Device = 'disk',
    [int]$WindowHours = 24,
    [switch]$Compress,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'final-backup'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'final pre-decommission backup ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 31 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

# Support GNU-style --execute / --dry-run alongside the switches.
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$DateStamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')
if (-not $Tag) { $Tag = "DECOMM_$DateStamp" }

# ---- secret guards: target/catalog must be wallet/OS auth, never user/pass ----
foreach ($v in @($Target, $Catalog)) {
    if ($v -and ($v -match '.+/.+@' -or $v -match '(?i)password=')) {
        [Console]::Error.WriteLine("ERROR: RMAN target/catalog must be OS auth ('/') or a wallet @alias - never user/pass.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext RMAN connect rejected'
        exit $script:EX_SECRET
    }
}

# KEEP FOREVER needs a recovery catalog (it cannot rely on the controlfile).
if (-not $KeepUntil -and -not $Catalog) {
    [Console]::Error.WriteLine('ERROR: KEEP FOREVER (no -KeepUntil) requires a recovery catalog (-Catalog <alias>).')
    [Console]::Error.WriteLine("       Either supply -KeepUntil 'YYYY-MM-DD' or -Catalog <wallet-alias>.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'KEEP FOREVER without catalog'
    exit $script:EX_USAGE
}

# ---- build the KEEP clause + device/compression ----
if ($KeepUntil) {
    $KeepClause = "KEEP UNTIL TIME ""TO_DATE('$KeepUntil','YYYY-MM-DD')"""
} else {
    $KeepClause = 'KEEP FOREVER'
}
$Alloc = if ($Device -eq 'sbt') { 'ALLOCATE CHANNEL c1 DEVICE TYPE sbt;' } else { 'ALLOCATE CHANNEL c1 DEVICE TYPE disk;' }
$Bset  = if ($Compress) { 'COMPRESSED BACKUPSET' } else { 'BACKUPSET' }

# RMAN connect string (OS/wallet only).
$RmanConnect = "TARGET $Target"
if ($Catalog) { $RmanConnect += " CATALOG $Catalog" }

$RmanScript = @"
RUN {
  $Alloc
  BACKUP AS $Bset $KeepClause TAG '$Tag'
    DATABASE PLUS ARCHIVELOG;
  RELEASE CHANNEL c1;
}
LIST BACKUP SUMMARY TAG '$Tag';
"@

# ---- idempotency: does a COMPLETED backup with this TAG already exist in window? ----
$alreadyDone = $false
$dupSql = @"
SELECT COUNT(*) AS n FROM v`$rman_backup_job_details j
WHERE j.status='COMPLETED' AND j.input_type IN ('DB FULL','DB INCR')
  AND j.end_time > SYSDATE - ($WindowHours/24)
  AND EXISTS (SELECT 1 FROM v`$backup_piece bp WHERE bp.tag=UPPER('$Tag'));
"@
try {
    # Connect-Db emits the query text AND returns its rc as the last pipeline
    # element; drop that trailing rc before scanning for a positive count.
    $dupRes = @(Connect-Db -Skill $Skill -Task $Task -Sql $dupSql)
    $dupOut = if ($dupRes.Count -gt 1) { ($dupRes[0..($dupRes.Count - 2)] | Out-String) } else { '' }
    if ($dupOut -match '(^|\s)[1-9][0-9]*(\s|$)') { $alreadyDone = $true }
} catch { $alreadyDone = $false }

if ($alreadyDone) {
    [Console]::Error.WriteLine("[noop] A COMPLETED final backup tagged '$Tag' already exists within ${WindowHours}h.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ tag = $Tag; window_hours = $WindowHours } -Msg 'final backup already present; idempotent no-op'
    exit $script:EX_OK
}

# ---- DRY-RUN path ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] RMAN connect -----')
    [Console]::Error.WriteLine("rman $RmanConnect")
    [Console]::Error.WriteLine('----- [dry-run] RMAN script that WOULD run -----')
    $RmanScript -split "`n" | ForEach-Object { [Console]::Error.WriteLine($_) }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ tag = $Tag; device = $Device; keep = $(if ($KeepUntil) { $KeepUntil } else { 'FOREVER' }) } -Msg 'dry-run preview; --execute to take final backup'
    exit $script:EX_OK
}

# ---- EXECUTE path ----
# Precheck: instance reachable + ARCHIVELOG mode (KEEP/archival backup needs it).
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'instance reachable + ARCHIVELOG mode' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 1 FROM v`$database WHERE log_mode='ARCHIVELOG';")[-1]
    if ($crc -ne $script:EX_OK) { throw "precheck connect rc=$crc" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

if (-not (Get-Command rman -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine('ERROR: rman not found on PATH.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'rman binary missing'
    exit $script:EX_GENERAL
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ tag = $Tag; device = $Device; keep = $(if ($KeepUntil) { $KeepUntil } else { 'FOREVER' }) } -Msg 'starting final pre-decommission backup'

$rmanInput = "CONNECT $RmanConnect`n$RmanScript`nEXIT;`n"
$rmanOut = $rmanInput | & rman 2>&1
$rmanRc  = $LASTEXITCODE
($rmanOut | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }

if ($rmanRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $rmanRc; tag = $Tag } -Msg 'rman final backup failed'
    exit $script:EX_GENERAL
}

# Postcheck: a COMPLETED DB backup exists within the window (final_backup_verify.sql).
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "verified COMPLETED final backup within ${WindowHours}h" -ScriptBlock {
    $sql = "DEFINE MAX_AGE_HOURS=$WindowHours`n@$SqlDir/final_backup_verify.sql"
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($crc -ne $script:EX_OK) { throw "final backup postcheck failed (rc=$crc)" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'final_backup_rc' -Value '0'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ tag = $Tag } -Msg 'final pre-decommission backup completed and verified'
exit $script:EX_OK
