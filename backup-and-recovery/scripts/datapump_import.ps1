# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data Pump import for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to datapump_import.sh.
#
# !!! OVERWRITE RISK !!!
#   Import can MODIFY or OVERWRITE existing objects/data depending on
#   TABLE_EXISTS_ACTION. This wrapper:
#     * defaults to --dry-run (preview only);
#     * defaults -TableExistsAction SKIP (safest: never touches an existing table)
#       and prints a LOUD warning for APPEND / TRUNCATE / REPLACE;
#     * for TRUNCATE / REPLACE additionally requires -ConfirmOverwrite on top of --execute.
#   There is NO automatic undo. Recover from the pre-import backup or a guaranteed
#   restore point (see references/runbooks.md).
#
# Credentials: impdp connects via the wallet TNS alias (default dba_ai_conn) as
#   `impdp /@<alias>`. NEVER user/password on argv.
#
# Usage:
#   .\datapump_import.ps1 -Directory DATA_PUMP_DIR -Dumpfile exp.dmp [options] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Directory,
    [string]$Dumpfile,
    [ValidateSet('schemas','full','tables')][string]$Mode = 'schemas',
    [string]$Schemas,
    [string]$Tables,
    [ValidateSet('ALL','DATA_ONLY','METADATA_ONLY')][string]$Content = 'ALL',
    [ValidateSet('SKIP','APPEND','TRUNCATE','REPLACE')][string]$TableExistsAction = 'SKIP',
    [string]$RemapSchema,
    [string]$RemapTablespace,
    [string]$JobName,
    [int]$Parallel = 1,
    [switch]$ConfirmOverwrite,
    [string]$ConnectAlias,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'backup'
$Task  = 'datapump-import'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'Data Pump IMPORT (overwrite risk) ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 25 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--confirm-overwrite') { $ConfirmOverwrite = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $ConnectAlias) { $ConnectAlias = $script:ODB_CONN_NAME }
$DateStamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')

# ---- validate args ----
if (-not $Directory -or -not $Dumpfile) {
    [Console]::Error.WriteLine('ERROR: -Directory and -Dumpfile are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Directory/-Dumpfile'
    exit $script:EX_USAGE
}
if ($ConnectAlias -match '.+/.+@' -or $ConnectAlias -match '(?i)password=') {
    [Console]::Error.WriteLine('ERROR: -ConnectAlias must be a wallet TNS alias, never user/pass.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext alias rejected'
    exit $script:EX_SECRET
}
if (-not $JobName) { $JobName = "dp_imp_${DateStamp}" }

# ---- overwrite-risk gating ----
$OverwriteRisk = 'no'
switch ($TableExistsAction) {
    { $_ -in @('TRUNCATE','REPLACE') } {
        $OverwriteRisk = 'destructive'
        [Console]::Error.WriteLine('********************************************************************************')
        [Console]::Error.WriteLine("WARNING: TABLE_EXISTS_ACTION=$TableExistsAction can DESTROY existing data in target tables.")
        [Console]::Error.WriteLine('         TRUNCATE empties matching tables; REPLACE drops+recreates them.')
        [Console]::Error.WriteLine('         There is NO automatic undo. Ensure a backup / guaranteed restore point')
        [Console]::Error.WriteLine('         exists first (see references/runbooks.md).')
        [Console]::Error.WriteLine('********************************************************************************')
    }
    'APPEND' {
        $OverwriteRisk = 'additive'
        [Console]::Error.WriteLine('WARNING: TABLE_EXISTS_ACTION=APPEND will ADD rows to existing tables (possible duplicates).')
    }
    'SKIP' { }
}

if ($OverwriteRisk -eq 'destructive' -and -not $ConfirmOverwrite) {
    [Console]::Error.WriteLine("ERROR: TABLE_EXISTS_ACTION=$TableExistsAction requires -ConfirmOverwrite in addition to --execute.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_USAGE; tea = $TableExistsAction } -Msg 'destructive import blocked: -ConfirmOverwrite missing'
    exit $script:EX_USAGE
}

# ---- build PARFILE ----
$Parfile = Join-Path ([System.IO.Path]::GetTempPath()) ("dpimp_par_{0}.par" -f ([System.IO.Path]::GetRandomFileName()))
$lines = @(
    "DIRECTORY=$Directory"
    "DUMPFILE=$Dumpfile"
    "LOGFILE=${JobName}.implog"
    "JOB_NAME=$JobName"
    "PARALLEL=$Parallel"
    "CONTENT=$Content"
    "TABLE_EXISTS_ACTION=$TableExistsAction"
    "LOGTIME=ALL"
)
switch ($Mode) {
    'schemas' { if ($Schemas) { $lines += "SCHEMAS=$Schemas" } }
    'full'    { $lines += "FULL=YES" }
    'tables'  { if ($Tables) { $lines += "TABLES=$Tables" } }
}
if ($RemapSchema)     { foreach ($p in ($RemapSchema     -split ',')) { if ($p) { $lines += "REMAP_SCHEMA=$p" } } }
if ($RemapTablespace) { foreach ($p in ($RemapTablespace -split ',')) { if ($p) { $lines += "REMAP_TABLESPACE=$p" } } }
Set-Content -LiteralPath $Parfile -Value $lines -Encoding utf8

$ImpdpCmd = "impdp /@$ConnectAlias PARFILE=$Parfile"

try {
    # ---- DRY-RUN path ----
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('----- [dry-run] impdp PARFILE that WOULD be used -----')
        Get-Content -LiteralPath $Parfile | ForEach-Object { [Console]::Error.WriteLine($_) }
        [Console]::Error.WriteLine('----- [dry-run] command -----')
        [Console]::Error.WriteLine($ImpdpCmd)
        [Console]::Error.WriteLine("----- [dry-run] overwrite-risk classification: $OverwriteRisk (table_exists_action=$TableExistsAction) -----")
        [Console]::Error.WriteLine('(Tip: add SQLFILE=preview.sql to a manual impdp run to materialize DDL without importing.)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
            -Extra @{ mode = $Mode; dir = $Directory; dump = $Dumpfile; content = $Content; tea = $TableExistsAction; risk = $OverwriteRisk } `
            -Msg 'dry-run preview; --execute to run import'
        exit $script:EX_OK
    }

    # ---- EXECUTE path ----
    # Precheck routed through Connect-Db (sanctioned, redacting, secret-guarded
    # helper) rather than re-spawning sqlcl. The validate SQL raises ERR_PRECHECK
    # (exit 3) -> Connect-Db returns non-zero -> we throw.
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "directory $Directory exists" -ScriptBlock {
        $sql = "DEFINE DP_DIR=$Directory`n@$SqlDir/datapump_validate_directory.sql"
        $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
        if ($crc -ne $script:EX_OK) { throw "precheck connect rc=$crc" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    if (-not (Get-Command impdp -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: impdp not found on PATH.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'impdp binary missing'
        exit $script:EX_GENERAL
    }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ mode = $Mode; dir = $Directory; dump = $Dumpfile; content = $Content; tea = $TableExistsAction; risk = $OverwriteRisk; job = $JobName } `
        -Msg 'starting Data Pump import'

    $impOut = & impdp "/@$ConnectAlias" "PARFILE=$Parfile" 2>&1
    $impRc  = $LASTEXITCODE
    ($impOut | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }

    # impdp rc=5 = "completed with warnings" (e.g. SKIP on existing) -> treat as success.
    if ($impRc -ne 0 -and $impRc -ne 5) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $impRc; job = $JobName } -Msg 'impdp failed'
        exit $script:EX_GENERAL
    }

    # Postcheck: assert THIS job (by JobName) reached a terminal/clean state. The
    # status SQL raises ERR_POSTCHECK (exit 7) if the named job survives in a
    # non-terminal state (not COMPLETED). Routed through Connect-Db.
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "import job $JobName completed (terminal state)" -ScriptBlock {
        $sql = "VARIABLE dp_job VARCHAR2(128)`nEXEC :dp_job := '$JobName';`n@$SqlDir/datapump_export_status.sql"
        $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
        if ($crc -ne $script:EX_OK) { throw "import postcheck: job not in terminal/clean state (rc=$crc)" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'import_rc' -Value ([string]$impRc)
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $JobName; rc = $impRc; tea = $TableExistsAction } -Msg 'Data Pump import completed'
    exit $script:EX_OK
}
finally {
    if (Test-Path -LiteralPath $Parfile) { Remove-Item -LiteralPath $Parfile -Force -ErrorAction SilentlyContinue }
}
