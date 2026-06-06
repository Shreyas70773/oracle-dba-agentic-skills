# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute renders the runbook-gated plan
#
# Database creation via CUSTOM scripts (manual CREATE DATABASE) for Oracle 19c & 23ai,
# EE. Behaviour-equivalent to create_database_custom.sh. Covers "Database creation via
# custom scripts". HOST/OS operation: from-scratch CREATE DATABASE needs the instance
# started NOMOUNT and a SYSDBA connection (no dba_ai_conn during the build). mechanism: script.
#
# DELIBERATE SCOPE: validates inputs, renders the exact CREATE DATABASE statement
# (sql/create_database_custom.sql) + ordered catalog steps, and emits the runbook plan
# (references/runbooks.md#custom-create). The SYSDBA multi-step build is RUNBOOK-DRIVEN
# (when in doubt, runbook). DBCA (create_cdb_dbca.ps1) is the automated path.
#
# Reversible: remove via DROP DATABASE (T3 -> references/runbooks.md#drop-database).
# Secrets: SYS/SYSTEM passwords resolve from the wallet at runbook runtime; never plaintext.
#
# Usage:
#   .\create_database_custom.ps1 -DbName ORCL -DataDest D:\oradata -RedoDest E:\oradata `
#       [-Charset AL32UTF8] [-Ncharset AL16UTF16]      # dry-run preview (default)
#   .\create_database_custom.ps1 ... --execute          # render the runbook-gated plan
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$DbName,
    [string]$DataDest,
    [string]$RedoDest,
    [string]$Charset = 'AL32UTF8',
    [string]$Ncharset = 'AL16UTF16',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'
$Runbook = 'references/runbooks.md#custom-create'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 23 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'; $Task = 'create-database-custom'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,29}$') }
function Test-Dest  { param([string]$V) return ($V -match '^(\+[A-Za-z][A-Za-z0-9_]*|/[A-Za-z0-9._/-]+|[A-Za-z]:[\\/][A-Za-z0-9._\\/ -]+)$') }

if (-not $DbName -or -not (Test-Ident $DbName)) {
    [Console]::Error.WriteLine('ERROR: -DbName is required and must be a valid DB name.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid/missing -DbName'
    exit $script:EX_USAGE
}
if (-not $RedoDest) { $RedoDest = $DataDest }
if (-not $DataDest -or -not (Test-Dest $DataDest) -or -not (Test-Dest $RedoDest)) {
    [Console]::Error.WriteLine('ERROR: -DataDest (and optional -RedoDest) must be absolute paths or +ASM disk groups.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid/missing dest'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "custom CREATE DATABASE plan for $DbName ; --dry-run default ; --execute prints runbook plan"

function Write-Plan {
    $plan = @"
================================================================================
  CUSTOM CREATE DATABASE plan for "$DbName"  (multitenant CDB; 19c & 23ai)
  This is a SYSDBA, host-level, multi-step build. Follow the runbook:
      $Runbook
--------------------------------------------------------------------------------
  Resolved inputs (validated):
    DB_NAME   : $DbName
    DATA_DEST : $DataDest
    REDO_DEST : $RedoDest
    CHARSET   : $Charset     NCHARSET: $Ncharset
  Ordered steps (each run by the operator under the change ticket):
    1. Create dirs ($DataDest, $RedoDest), pfile (db_name, control_files,
       enable_pluggable_database=TRUE, db_block_size, sga/pga, undo_management=AUTO).
    2. set ORACLE_SID=$DbName ; sqlplus / as sysdba ; STARTUP NOMOUNT PFILE=...
    3. @ $SqlDir/create_database_custom.sql
         DEFINEs: DB_NAME / DATA_DEST / REDO_DEST / CHARSET / NCHARSET, and
         SYS_PWD / SYSTEM_PWD resolved from the wallet (ODB_SYS_PWD_ALIAS /
         ODB_SYSTEM_PWD_ALIAS) at runtime - never typed, never logged.
    4. @?/rdbms/admin/catalog.sql ; @?/rdbms/admin/catproc.sql ;
       perl ?/rdbms/admin/catcon.pl ... (multitenant catalog) ;
       @?/sqlplus/admin/pupbld.sql (as SYSTEM).
    5. CREATE SPFILE FROM PFILE ; SHUTDOWN IMMEDIATE ; STARTUP.
    6. Register listener / service ; create the SQLcl saved connection dba_ai_conn
       (wallet-backed) for this new DB.
    7. Verify:  Connect-Db -Skill provisioning -Task create-database-custom -Sql '@$SqlDir/cdb_verify.sql'
  Reversible: remove via DROP DATABASE -> references/runbooks.md#drop-database (T3).
================================================================================
"@
    [Console]::Error.WriteLine($plan)
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] CREATE DATABASE statement that WOULD be issued -----')
    $sqlFile = Join-Path $SqlDir 'create_database_custom.sql'
    if (Test-Path -LiteralPath $sqlFile) {
        Get-Content -LiteralPath $sqlFile | Select-Object -Skip 34 -First 28 | ForEach-Object { [Console]::Error.WriteLine($_) }
    }
    Write-Plan
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $DbName } -Msg 'dry-run preview; --execute renders the runbook-gated plan'
    exit $script:EX_OK
}

# --execute: SYSDBA + host orchestration -> runbook. Print the exact plan and STOP.
Write-Plan
[Console]::Error.WriteLine('[stop] custom from-scratch CREATE DATABASE is runbook-driven (SYSDBA, multi-step).')
[Console]::Error.WriteLine("       Follow $Runbook with a change ticket. For automated creation use create_cdb_dbca.ps1.")
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $DbName; runbook = $Runbook } -Msg 'custom-create plan rendered; operator follows runbook'
exit $script:EX_OK
