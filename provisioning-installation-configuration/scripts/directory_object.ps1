# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Oracle DIRECTORY object management for 19c & 23ai, EE. Behaviour-equivalent to
# directory_object.sh. In-DB via SQLcl MCP-saved dba_ai_conn. mechanism: sqlcl-mcp.
#
# Subcommands:
#   list                                      (T1) list directory objects + grants. Read-only.
#   create -Name NAME -Path OSPATH            (T2) CREATE OR REPLACE DIRECTORY (+ optional grant).
#          [-Grantee ROLE_OR_USER] [-Grant READ|WRITE|READWRITE]
#   drop   -Name NAME                         (T2) DROP DIRECTORY. Idempotent (missing -> no-op).
#
# Idempotent: create no-ops when the directory already points to -Path and any grant
#   already exists; drop no-ops when absent. Reversible (create <-> drop); drop only
#   removes the dictionary registration (OS files untouched) -> low blast radius (T2).
#
# SECURITY: grant the minimum; never point at $env:ORACLE_HOME / audit dest. The OS
#   path must already exist (creating it is a HOST action, not done here).
#
# Secrets: wallet only via dba_ai_conn. No SYSDBA, no plaintext.
#
# Usage:
#   .\directory_object.ps1 list
#   .\directory_object.ps1 create -Name DATA_PUMP_BACKUP_DIR -Path D:\oradata\dpdump -Grantee DP_ROLE -Grant READWRITE --execute
#   .\directory_object.ps1 drop   -Name DATA_PUMP_BACKUP_DIR --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [string]$Path,
    [string]$Grantee,
    [ValidateSet('READ','WRITE','READWRITE')][string]$Grant = 'READWRITE',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 27 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) { Show-Usage; if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK } }
if ($Subcommand -notin @('list','create','drop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected list|create|drop).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

# ============================ LIST (T1) ====================================
if ($Subcommand -eq 'list') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'list directory objects (read-only)'
    $sql = @"
COLUMN directory_name FORMAT A30
COLUMN directory_path FORMAT A60
SELECT directory_name, directory_path FROM dba_directories ORDER BY directory_name;
COLUMN grantee FORMAT A24
COLUMN table_name FORMAT A30
COLUMN privilege FORMAT A10
SELECT grantee, table_name, privilege FROM dba_tab_privs
 WHERE privilege IN ('READ','WRITE') AND table_name IN (SELECT directory_name FROM dba_directories)
 ORDER BY table_name, grantee, privilege;
"@
    $rc = @(Connect-Db -Skill $Skill -Task 'dir-list' -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'dir-list' -Tier $Tier -DryRun $false -Outcome ok -Msg 'directory objects listed'
    exit $script:EX_OK
}

# ============================ CREATE / DROP (T2) ===========================
$Tier = 'T2'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Name) {
    [Console]::Error.WriteLine('ERROR: -Name is required.')
    Write-LogEvent -Skill $Skill -Task "dir-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Name)) {
    [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid directory object identifier.")
    Write-LogEvent -Skill $Skill -Task "dir-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid directory name'
    exit $script:EX_USAGE
}

if ($Subcommand -eq 'create') {
    $Task = 'dir-object-create'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "create directory $Name ; --dry-run default ; --execute to act"
    if (-not $Path) {
        [Console]::Error.WriteLine('ERROR: -Path is required for create.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Path'
        exit $script:EX_USAGE
    }
    if ($Path -match "'") {
        [Console]::Error.WriteLine('ERROR: -Path must not contain single quotes.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'quote in path'
        exit $script:EX_USAGE
    }
    if ($Grantee -and -not (Test-Ident $Grantee)) {
        [Console]::Error.WriteLine("ERROR: -Grantee '$Grantee' is not a valid identifier.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid grantee'
        exit $script:EX_USAGE
    }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run: CREATE OR REPLACE DIRECTORY $Name AS '$Path' -----")
        if ($Grantee) { [Console]::Error.WriteLine("----- [dry-run] then: GRANT $Grant ON DIRECTORY $Name TO $Grantee -----") }
        [Console]::Error.WriteLine('(idempotent: no-op if directory already points there and grant already held)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; grantee = $(if ($Grantee) { $Grantee } else { 'none' }) } -Msg 'dry-run preview; --execute to create directory'
        exit $script:EX_OK
    }

    $sql = @"
DEFINE DIR_NAME=$Name
DEFINE DIR_PATH=$Path
DEFINE DIR_GRANTEE=$Grantee
DEFINE DIR_GRANT=$Grant
@$SqlDir/directory_object_create.sql
"@
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'create directory failed'
        exit $script:EX_GENERAL
    }
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "directory $Name exists" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT directory_name FROM dba_directories WHERE directory_name=UPPER('$Name');" | Out-String)
        if ($out -notmatch [regex]::Escape($Name)) { throw 'directory not present after create' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; grantee = $(if ($Grantee) { $Grantee } else { 'none' }) } -Msg 'directory object ensured'
    exit $script:EX_OK
}

if ($Subcommand -eq 'drop') {
    $Task = 'dir-object-drop'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "drop directory $Name ; --dry-run default ; --execute to act"
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run: DROP DIRECTORY $Name -----")
        [Console]::Error.WriteLine('(idempotent: if it does not exist, the action is a no-op; OS files untouched)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name } -Msg 'dry-run preview; --execute to drop directory'
        exit $script:EX_OK
    }
    $sql = @"
DECLARE v_cnt INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_directories WHERE directory_name = UPPER('$Name');
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: directory $Name does not exist.');
  ELSE
    EXECUTE IMMEDIATE 'DROP DIRECTORY "'||UPPER('$Name')||'"';
    DBMS_OUTPUT.PUT_LINE('OK: dropped directory $Name.');
  END IF;
END;
/
"@
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'drop directory failed'
        exit $script:EX_GENERAL
    }
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "directory $Name removed" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_directories WHERE directory_name=UPPER('$Name');" | Out-String)
        if ($out -notmatch '(^|\s)0(\s|$)') { throw 'directory still present after drop' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name } -Msg 'directory object dropped'
    exit $script:EX_OK
}
