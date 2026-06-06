# TIER: T2 | REVERSIBLE | configure / activate / deactivate a CDB resource plan ; --dry-run default ; --execute to act
#
# CDB-level Resource Manager (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to cdb_resource_manager.sh.
# In-DB PL/SQL (DBMS_RESOURCE_MANAGER CDB API + ALTER SYSTEM SET RESOURCE_MANAGER_PLAN)
# runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
#   -Action configure : create/reconcile the CDB plan + per-PDB SHARES directives
#                       (idempotent), optionally activating it (-Activate).
#   -Action deactivate : clear the active plan without dropping its definition.
#
# MUST run connected to CDB$ROOT; verified in the precheck.
#
# Usage:
#   .\cdb_resource_manager.ps1 -Action configure -Plan ODB_CDB_PLAN -Shares "SALES:3,HR:1" [-Activate] [--execute]
#   .\cdb_resource_manager.ps1 -Action deactivate [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Action,
    [string]$Plan,
    [string]$Shares,
    [switch]$Activate,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'multitenant'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 20 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Action) { $Action = $Action.ToLower() }
if ($Action -notin @('configure','deactivate')) {
    [Console]::Error.WriteLine('ERROR: -Action must be configure|deactivate')
    Write-LogEvent -Skill $Skill -Task 'cdb-resmgr' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -Action'
    Show-Usage
    exit $script:EX_USAGE
}

function Test-Root {
    param([string]$Task)
    Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'connected to CDB$ROOT' -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT SYS_CONTEXT('USERENV','CON_NAME') FROM dual;" | Out-String)
        if ($out -notmatch 'CDB\$ROOT') { throw 'not connected to CDB$ROOT' }
    }
}

if ($Action -eq 'configure') {
    $Task = 'cdb-resmgr-configure'
    if (-not $Plan -or -not $Shares) {
        [Console]::Error.WriteLine('ERROR: -Plan and -Shares are required for configure.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Plan/-Shares'
        Show-Usage
        exit $script:EX_USAGE
    }
    $Plan = $Plan.ToUpper()
    if ($Plan -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: -Plan '$Plan' is not a valid identifier."); exit $script:EX_USAGE
    }
    if ($Shares -notmatch '^[A-Za-z][A-Za-z0-9_$#]*:[0-9]+(,[A-Za-z][A-Za-z0-9_$#]*:[0-9]+)*$') {
        [Console]::Error.WriteLine('ERROR: -Shares must be PDB:shares[,PDB:shares...] e.g. SALES:3,HR:1')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -Shares format'
        exit $script:EX_USAGE
    }
    $act = if ($Activate) { 'YES' } else { 'NO' }

    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "configure CDB plan $Plan ($Shares) activate=$act ; --dry-run default ; --execute to act"

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would CREATE/RECONCILE CDB plan $Plan with directives: $Shares -----")
        if ($Activate) { [Console]::Error.WriteLine("----- [dry-run] then: ALTER SYSTEM SET RESOURCE_MANAGER_PLAN='$Plan' SCOPE=BOTH -----") }
        [Console]::Error.WriteLine('(idempotent: unchanged plan + directives -> no-op)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ plan = $Plan } -Msg 'dry-run preview; --execute to act'
        exit $script:EX_OK
    }

    $rc = Test-Root -Task $Task
    if ($rc -ne $script:EX_OK) {
        [Console]::Error.WriteLine('ERROR: a CDB resource plan must be configured from CDB$ROOT.')
        exit $rc
    }

    $sql = "DEFINE PLAN_NAME=$Plan`nDEFINE PDB_SHARES=$Shares`nDEFINE ACTIVATE=$act`n@$SqlDir/cdb_resource_manager.sql"
    $rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; plan = $Plan } -Msg 'configure failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "CDB plan $Plan has directives" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_cdb_rsrc_plan_directives WHERE plan=UPPER('$Plan');" | Out-String)
        if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'no directives after configure' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ plan = $Plan; activate = $act } -Msg 'CDB resource plan ensured'
    exit $script:EX_OK
}

# ---- deactivate ----
$Task = 'cdb-resmgr-deactivate'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'clear active CDB resource plan ; --dry-run default ; --execute to act'

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER SYSTEM SET RESOURCE_MANAGER_PLAN='' SCOPE=BOTH -----")
    [Console]::Error.WriteLine('(idempotent: if no active plan -> no-op; plan definitions are NOT dropped)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Test-Root -Task $Task
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('ERROR: RESOURCE_MANAGER_PLAN must be cleared from CDB$ROOT.')
    exit $rc
}

$rc = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/cdb_resource_manager_deactivate.sql"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'deactivate failed'
    exit $script:EX_GENERAL
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'active CDB resource plan cleared (definitions retained)'
exit $script:EX_OK
