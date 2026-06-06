# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Schema-level refresh via Data Pump import (impdp) for Oracle 19c & 23ai, EE.
# Behaviour-equivalent to schema_refresh.sh.
#
# What it does:
#   * Validates the Data Pump DIRECTORY + reports target-schema footprint (read-only
#     via dba_ai_conn): sql/schema_refresh_precheck.sql.
#   * Builds an impdp PARFILE and refreshes one or more schemas from a dump set,
#     optionally REMAPping source->target schemas/tablespaces.
#   * TABLE_EXISTS_ACTION default REPLACE so a re-run cleanly overwrites the schema.
#   * Idempotent: a COMPLETED import of the same job name -> no-op.
#   * Dry-run is DEFAULT: prints the parfile + impdp command, changes nothing.
#
# Credentials: impdp connects as `impdp /@<wallet_alias>`. NEVER user/password on argv.
#
# Usage:
#   .\schema_refresh.ps1 -Directory DATA_PUMP_DIR -Dumpfile hr_prod.dmp -Schemas HR [options]
#   .\schema_refresh.ps1 -Directory DPDIR -Dumpfile 'sales_%U.dmp' -Schemas SALES `
#       -RemapSchema SALES_PROD:SALES_TEST -RemapTablespace PROD_TS:TEST_TS -Execute
#
# Pass -Execute (or --execute) to act; otherwise preview only.
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [string]$Directory,
    [string]$Dumpfile,
    [string]$Schemas,
    [string]$RemapSchema,
    [string]$RemapTablespace,
    [ValidateSet('SKIP','APPEND','TRUNCATE','REPLACE')][string]$TableExistsAction = 'REPLACE',
    [string]$JobName,
    [int]$Parallel = 1,
    [string]$ConnectAlias,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'schema-refresh'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'schema Data Pump refresh ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 38 | ForEach-Object { $_ -replace '^#\s?','' }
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

# ---- validate ----
foreach ($pair in @(@('Directory','-Directory',$Directory), @('Dumpfile','-Dumpfile',$Dumpfile), @('Schemas','-Schemas',$Schemas))) {
    if (-not $pair[2]) {
        [Console]::Error.WriteLine("ERROR: $($pair[1]) is required.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "missing $($pair[1])"
        exit $script:EX_USAGE
    }
}
if ($ConnectAlias -match '.+/.+@' -or $ConnectAlias -match '(?i)password=') {
    [Console]::Error.WriteLine('ERROR: -ConnectAlias must be a wallet TNS alias, never user/pass.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext alias rejected'
    exit $script:EX_SECRET
}

$SchemaTag = ($Schemas -replace ',', '_') -replace '[^A-Za-z0-9_]', ''
if (-not $JobName) { $JobName = "dp_imp_${SchemaTag}_${DateStamp}" }

$Parfile = Join-Path ([System.IO.Path]::GetTempPath()) ("dpimp_par_{0}.par" -f ([System.IO.Path]::GetRandomFileName()))
$lines = @(
    "DIRECTORY=$Directory"
    "DUMPFILE=$Dumpfile"
    "LOGFILE=${JobName}.implog"
    "JOB_NAME=$JobName"
    "PARALLEL=$Parallel"
    "SCHEMAS=$Schemas"
    "TABLE_EXISTS_ACTION=$TableExistsAction"
)
if ($RemapSchema)      { foreach ($p in $RemapSchema.Split(','))      { $lines += "REMAP_SCHEMA=$p" } }
if ($RemapTablespace)  { foreach ($p in $RemapTablespace.Split(','))  { $lines += "REMAP_TABLESPACE=$p" } }
$lines += "LOGTIME=ALL"
Set-Content -LiteralPath $Parfile -Value $lines -Encoding utf8

$ImpdpCmd = "impdp /@$ConnectAlias PARFILE=$Parfile"

try {
    # ---- idempotency: a COMPLETED job of this name already? ----
    $jobState = 'ABSENT'
    try {
        $probe = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT NVL(MAX(state),'ABSENT') FROM dba_datapump_jobs WHERE UPPER(job_name)=UPPER('$JobName');" | Out-String)
        $m = [regex]::Match($probe, 'COMPLETED|EXECUTING|DEFINING|NOT RUNNING|STOP PENDING|ABSENT')
        if ($m.Success) { $jobState = $m.Value }
    } catch { $jobState = 'ABSENT' }
    if ($jobState -eq 'COMPLETED') {
        [Console]::Error.WriteLine("[noop] impdp job $JobName already COMPLETED; nothing to do.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ job = $JobName } -Msg 'import already completed; idempotent no-op'
        exit $script:EX_OK
    }

    # ---- DRY-RUN path ----
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('----- [dry-run] impdp PARFILE that WOULD be used -----')
        Get-Content -LiteralPath $Parfile | ForEach-Object { [Console]::Error.WriteLine($_) }
        [Console]::Error.WriteLine('----- [dry-run] command -----')
        [Console]::Error.WriteLine($ImpdpCmd)
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ dir = $Directory; job = $JobName; schemas = $Schemas; tea = $TableExistsAction } -Msg 'dry-run preview; --execute to run import'
        exit $script:EX_OK
    }

    # ---- EXECUTE path ----
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "directory $Directory exists" -ScriptBlock {
        $sql = "DEFINE DP_DIR=$Directory`nDEFINE TGT_SCHEMAS=$Schemas`n@$SqlDir/schema_refresh_precheck.sql"
        $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
        if ($crc -ne $script:EX_OK) { throw "precheck rc=$crc" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    if (-not (Get-Command impdp -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: impdp not found on PATH.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'impdp binary missing'
        exit $script:EX_GENERAL
    }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ dir = $Directory; job = $JobName; schemas = $Schemas; tea = $TableExistsAction } -Msg 'starting schema refresh import'

    $impOut = & impdp "/@$ConnectAlias" "PARFILE=$Parfile" 2>&1
    $impRc  = $LASTEXITCODE
    ($impOut | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }

    # impdp rc=5 = completed with warnings; treat 0 and 5 as proceed-to-postcheck.
    if ($impRc -ne 0 -and $impRc -ne 5) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $impRc; job = $JobName } -Msg 'impdp failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "import job $JobName terminal/clean" -ScriptBlock {
        $sql = "VARIABLE dp_job VARCHAR2(128)`nEXEC :dp_job := '$JobName';`n@$SqlDir/datapump_job_status.sql"
        $prc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
        if ($prc -ne $script:EX_OK) { throw "import postcheck: job not terminal (rc=$prc)" }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'import_rc' -Value "$impRc"
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $JobName; schemas = $Schemas } -Msg 'schema refresh completed'
    exit $script:EX_OK
}
finally {
    if (Test-Path -LiteralPath $Parfile) { Remove-Item -LiteralPath $Parfile -Force -ErrorAction SilentlyContinue }
}
