# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data archival export (logical) for retention compliance (L3 task; the LOGICAL
# ARCHIVE half is automatable at T2 here, the COMPLIANCE PURGE/ENFORCEMENT half is
# T3 -> references\runbooks.md#data-archival). For Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to archive_export.sh.
#
# What it does:
#   * Builds a Data Pump (expdp) parfile and writes a long-term retention archive
#     of the application data (FULL or SCHEMAS) to a validated DIRECTORY, so the
#     governed data survives the database after decommission. CONSISTENT via
#     FLASHBACK_TIME=SYSTIMESTAMP for a point-in-time-clean archive.
#   * Precheck: sql/datapump_validate_directory.sql validates the DIRECTORY object.
#   * Postcheck: sql/datapump_job_status.sql confirms a terminal/clean job state.
#   * Idempotent: if today's archive dump already exists -> noop (REUSE_DUMPFILES=NO).
#   * Dry-run is DEFAULT: prints the parfile + expdp command, changes nothing.
#
# WHY T2: an export is read-only on the live DB (only writes a new dump); it
#   removes nothing. Purging the source per a retention schedule is T3.
#
# Credentials: expdp connects via the wallet TNS alias (default dba_ai_conn) as
#   `expdp /@<alias>`. NEVER user/password on argv (external password store).
#
# Usage:
#   .\archive_export.ps1 -Directory ARCHIVE_DIR -Mode full|schemas [-Schemas A,B] [options] -Execute
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard,
#   7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [string]$Directory,
    [ValidateSet('full','schemas')][string]$Mode = 'full',
    [string]$Schemas,
    [int]$Parallel = 1,
    [ValidateSet('NONE','METADATA_ONLY','DATA_ONLY','ALL')][string]$Compression = 'METADATA_ONLY',
    [string]$ConnectAlias,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'archive-export'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'logical archival export ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 29 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $ConnectAlias) { $ConnectAlias = $script:ODB_CONN_NAME }
$DateStamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')

if (-not $Directory) {
    [Console]::Error.WriteLine('ERROR: -Directory is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Directory'
    exit $script:EX_USAGE
}
if ($Mode -eq 'schemas' -and -not $Schemas) {
    [Console]::Error.WriteLine('ERROR: -Mode schemas requires -Schemas.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Schemas'
    exit $script:EX_USAGE
}
if ($ConnectAlias -match '.+/.+@' -or $ConnectAlias -match '(?i)password=') {
    [Console]::Error.WriteLine('ERROR: -ConnectAlias must be a wallet TNS alias, never user/pass.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext alias rejected'
    exit $script:EX_SECRET
}

$JobName = "dp_archive_${Mode}_${DateStamp}"
if ($Parallel -gt 1) { $Dumpfile = "${JobName}_%U.dmp" } else { $Dumpfile = "${JobName}.dmp" }
$LogfileName = "${JobName}.explog"
$Parfile = Join-Path ([System.IO.Path]::GetTempPath()) ("dparch_par_{0}.par" -f ([System.IO.Path]::GetRandomFileName()))

$lines = @(
    "DIRECTORY=$Directory"
    "DUMPFILE=$Dumpfile"
    "LOGFILE=$LogfileName"
    "JOB_NAME=$JobName"
    "PARALLEL=$Parallel"
    "COMPRESSION=$Compression"
    "REUSE_DUMPFILES=NO"
    "FLASHBACK_TIME=SYSTIMESTAMP"
    "LOGTIME=ALL"
)
if ($Mode -eq 'full') { $lines += 'FULL=YES' } else { $lines += "SCHEMAS=$Schemas" }
Set-Content -LiteralPath $Parfile -Value $lines -Encoding utf8

$ExpdpCmd = "expdp /@$ConnectAlias PARFILE=$Parfile"

try {
    # ---- idempotency check: archive dump already present? ----
    $alreadyDone = $false
    $dirPath = $null
    try {
        # Connect-Db returns its rc as the last pipeline element; drop it before
        # scanning the directory_path text so the rc never matches the path regex.
        $dpRes = @(Connect-Db -Skill $Skill -Task $Task -Sql "SELECT directory_path FROM all_directories WHERE directory_name = UPPER('$Directory');")
        $out   = if ($dpRes.Count -gt 1) { ($dpRes[0..($dpRes.Count - 2)] | Out-String) } else { '' }
        $m = [regex]::Match($out, '(?m)^([A-Za-z]:[\\/].*|[\\/].*)$')
        if ($m.Success) { $dirPath = $m.Value.Trim() }
    } catch { $dirPath = $null }
    if ($dirPath -and $Parallel -le 1) {
        $candidate = Join-Path $dirPath $Dumpfile
        if (Test-Path -LiteralPath $candidate) { $alreadyDone = $true }
    }
    if ($alreadyDone) {
        [Console]::Error.WriteLine("[noop] archive dump already present: $candidate")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ dumpfile = $Dumpfile; dir = $Directory } -Msg 'archive already exists; idempotent no-op'
        exit $script:EX_OK
    }

    # ---- DRY-RUN path ----
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('----- [dry-run] expdp PARFILE that WOULD be used -----')
        Get-Content -LiteralPath $Parfile | ForEach-Object { [Console]::Error.WriteLine($_) }
        [Console]::Error.WriteLine('----- [dry-run] command -----')
        [Console]::Error.WriteLine($ExpdpCmd)
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ mode = $Mode; dir = $Directory; job = $JobName } -Msg 'dry-run preview; --execute to run archive export'
        exit $script:EX_OK
    }

    # ---- EXECUTE path ----
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "directory $Directory exists" -ScriptBlock {
        $sql = "DEFINE DP_DIR=$Directory`n@$SqlDir/datapump_validate_directory.sql"
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
        if ($crc -ne $script:EX_OK) { throw "precheck connect rc=$crc" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    if (-not (Get-Command expdp -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: expdp not found on PATH.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'expdp binary missing'
        exit $script:EX_GENERAL
    }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ mode = $Mode; dir = $Directory; job = $JobName; parallel = $Parallel } -Msg 'starting archival Data Pump export'

    $expOut = & expdp "/@$ConnectAlias" "PARFILE=$Parfile" 2>&1
    $expRc  = $LASTEXITCODE
    ($expOut | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }

    if ($expRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $expRc; job = $JobName } -Msg 'expdp archive failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "archive job $JobName terminal/clean" -ScriptBlock {
        $sql = "VARIABLE dp_job VARCHAR2(128)`nEXEC :dp_job := '$JobName';`n@$SqlDir/datapump_job_status.sql"
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
        if ($crc -ne $script:EX_OK) { throw "archive postcheck: job not terminal/clean (rc=$crc)" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'archive_export_rc' -Value '0'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $JobName; dumpfile = $Dumpfile } -Msg 'archival export completed and verified'
    exit $script:EX_OK
}
finally {
    if (Test-Path -LiteralPath $Parfile) { Remove-Item -LiteralPath $Parfile -Force -ErrorAction SilentlyContinue }
}
