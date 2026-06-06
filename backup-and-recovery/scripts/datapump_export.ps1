# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data Pump export (logical backup) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to datapump_export.sh.
#
# What it does:
#   * Validates the Data Pump DIRECTORY object (read-only SQL via dba_ai_conn).
#   * Builds a Data Pump export PARFILE and runs expdp in SCHEMAS / FULL / TABLES mode.
#   * Idempotent: if today's dump file for this job already exists -> no-op (exit 0).
#   * Dry-run is DEFAULT: prints the parfile + expdp command, changes nothing.
#
# Credentials: expdp connects via the wallet TNS alias (default dba_ai_conn) as
#   `expdp /@<alias>`. NEVER user/password on argv (external password store).
#
# Usage:
#   .\datapump_export.ps1 -Directory DATA_PUMP_DIR -Mode schemas -Schemas HR,SALES [options]
#   .\datapump_export.ps1 -Directory DATA_PUMP_DIR -Mode full [options]
#   .\datapump_export.ps1 -Directory DATA_PUMP_DIR -Mode tables -Tables HR.EMP,HR.DEPT [options]
#
# Pass --execute (or -Execute) to actually run; otherwise it previews only.
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

[CmdletBinding()]
param(
    [string]$Directory,
    [ValidateSet('schemas','full','tables')][string]$Mode = 'schemas',
    [string]$Schemas,
    [string]$Tables,
    [string]$JobName,
    [string]$DumpfilePrefix,
    [int]$Parallel = 1,
    [ValidateSet('NONE','METADATA_ONLY','DATA_ONLY','ALL')][string]$Compression = 'METADATA_ONLY',
    [ValidateSet('no','now')][string]$FlashbackTime = 'no',
    [string]$ConnectAlias,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'backup'
$Task  = 'datapump-export'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'Data Pump export ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

# Support GNU-style --execute / --dry-run in $Rest as well as the switches.
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $ConnectAlias) { $ConnectAlias = $script:ODB_CONN_NAME }
$DateStamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')

# ---- validate args ----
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
if ($Mode -eq 'tables' -and -not $Tables) {
    [Console]::Error.WriteLine('ERROR: -Mode tables requires -Tables.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Tables'
    exit $script:EX_USAGE
}
if ($ConnectAlias -match '.+/.+@' -or $ConnectAlias -match '(?i)password=') {
    [Console]::Error.WriteLine('ERROR: -ConnectAlias must be a wallet TNS alias, never user/pass.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext alias rejected'
    exit $script:EX_SECRET
}

if (-not $JobName)        { $JobName = "dp_exp_${Mode}_${DateStamp}" }
if (-not $DumpfilePrefix) { $DumpfilePrefix = $JobName }

if ($Parallel -gt 1) { $Dumpfile = "${DumpfilePrefix}_%U.dmp" } else { $Dumpfile = "${DumpfilePrefix}.dmp" }
$LogfileName = "${DumpfilePrefix}.explog"
$Parfile = Join-Path ([System.IO.Path]::GetTempPath()) ("dpexp_par_{0}.par" -f ([System.IO.Path]::GetRandomFileName()))

# ---- build PARFILE ----
$lines = @(
    "DIRECTORY=$Directory"
    "DUMPFILE=$Dumpfile"
    "LOGFILE=$LogfileName"
    "JOB_NAME=$JobName"
    "PARALLEL=$Parallel"
    "COMPRESSION=$Compression"
    "REUSE_DUMPFILES=NO"
)
switch ($Mode) {
    'schemas' { $lines += "SCHEMAS=$Schemas" }
    'full'    { $lines += "FULL=YES" }
    'tables'  { $lines += "TABLES=$Tables" }
}
if ($FlashbackTime -eq 'now') { $lines += "FLASHBACK_TIME=SYSTIMESTAMP" }
$lines += "LOGTIME=ALL"
Set-Content -LiteralPath $Parfile -Value $lines -Encoding utf8

$ExpdpCmd = "expdp /@$ConnectAlias PARFILE=$Parfile"

try {
    # ---- idempotency check: dump file already present for a local DIRECTORY path? ----
    $alreadyDone = $false
    $dirPath = $null
    try {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT directory_path FROM all_directories WHERE directory_name = UPPER('$Directory');" | Out-String)
        $m = [regex]::Match($out, '(?m)^([A-Za-z]:[\\/].*|[\\/].*)$')
        if ($m.Success) { $dirPath = $m.Value.Trim() }
    } catch { $dirPath = $null }
    if ($dirPath -and $Parallel -le 1) {
        $candidate = Join-Path $dirPath $Dumpfile
        if (Test-Path -LiteralPath $candidate) { $alreadyDone = $true }
    }
    if ($alreadyDone) {
        [Console]::Error.WriteLine("[noop] Dump file already present: $candidate (nothing to do).")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ dumpfile = $Dumpfile; dir = $Directory } -Msg 'export already exists; idempotent no-op'
        exit $script:EX_OK
    }

    # ---- DRY-RUN path ----
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('----- [dry-run] expdp PARFILE that WOULD be used -----')
        Get-Content -LiteralPath $Parfile | ForEach-Object { [Console]::Error.WriteLine($_) }
        [Console]::Error.WriteLine('----- [dry-run] command -----')
        [Console]::Error.WriteLine($ExpdpCmd)
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
            -Extra @{ mode = $Mode; dir = $Directory; job = $JobName; parallel = $Parallel; compression = $Compression } `
            -Msg 'dry-run preview; --execute to run export'
        exit $script:EX_OK
    }

    # ---- EXECUTE path ----
    # Precheck routed through Connect-Db (sanctioned, redacting, secret-guarded
    # helper) rather than re-spawning sqlcl. The validate SQL raises ERR_PRECHECK
    # (exit 3) -> Connect-Db returns non-zero (mapped to EX_CONNECT) -> we throw.
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "directory $Directory exists" -ScriptBlock {
        $sql = "DEFINE DP_DIR=$Directory`n@$SqlDir/datapump_validate_directory.sql"
        $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
        if ($crc -ne $script:EX_OK) { throw "precheck connect rc=$crc" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    if (-not (Get-Command expdp -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: expdp not found on PATH.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'expdp binary missing'
        exit $script:EX_GENERAL
    }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ mode = $Mode; dir = $Directory; job = $JobName; parallel = $Parallel; compression = $Compression } `
        -Msg 'starting Data Pump export'

    $expOut = & expdp "/@$ConnectAlias" "PARFILE=$Parfile" 2>&1
    $expRc  = $LASTEXITCODE
    ($expOut | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }

    if ($expRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $expRc; job = $JobName } -Msg 'expdp failed'
        exit $script:EX_GENERAL
    }

    # Postcheck: assert THIS job (by JobName) reached a terminal/clean state. The
    # status SQL raises ERR_POSTCHECK (exit 7) if the named job survives in a
    # non-terminal state (not COMPLETED). Routed through Connect-Db.
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "export job $JobName completed (terminal state)" -ScriptBlock {
        $sql = "VARIABLE dp_job VARCHAR2(128)`nEXEC :dp_job := '$JobName';`n@$SqlDir/datapump_export_status.sql"
        $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
        if ($crc -ne $script:EX_OK) { throw "export postcheck: job not in terminal/clean state (rc=$crc)" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'export_rc' -Value '0'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $JobName; dumpfile = $Dumpfile } -Msg 'Data Pump export completed'
    exit $script:EX_OK
}
finally {
    if (Test-Path -LiteralPath $Parfile) { Remove-Item -LiteralPath $Parfile -Force -ErrorAction SilentlyContinue }
}
