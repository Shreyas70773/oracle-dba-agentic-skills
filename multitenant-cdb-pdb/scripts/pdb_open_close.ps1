# TIER: T2 | REVERSIBLE | open/close a PDB ; --dry-run default ; --execute to act
#
# PDB open / close (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to pdb_open_close.sh.
# In-DB DDL (ALTER PLUGGABLE DATABASE ... OPEN/CLOSE) runs through the SQLcl saved
# connection dba_ai_conn (wallet). No SYSDBA, no plaintext credentials.
#
# Idempotent: opening a PDB already in the requested mode -> NOOP; closing an already
# MOUNTED PDB -> NOOP (see sql/pdb_open_close.sql). Reversible: OPEN <-> CLOSE.
# This does NOT persist the state across CDB restart -- use save_pdb_state.ps1 for that.
#
# Usage:
#   .\pdb_open_close.ps1 -Pdb NAME|ALL -Action open|close
#                        [-OpenMode "READ WRITE"|"READ ONLY"|UPGRADE] [-Force]
#                        [-CloseMode immediate|normal] [--execute]
#
# Defaults: -OpenMode "READ WRITE", -CloseMode immediate.
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Pdb,
    [string]$Action,
    [string]$OpenMode  = 'READ WRITE',
    [string]$CloseMode = 'IMMEDIATE',
    [switch]$Force,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 26 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'
$Task = 'pdb-open-close'

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# Validate args.
if (-not $Pdb -or -not $Action) {
    [Console]::Error.WriteLine('ERROR: -Pdb and -Action are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Pdb/-Action'
    Show-Usage
    exit $script:EX_USAGE
}
$Action    = $Action.ToUpper()
$OpenMode  = $OpenMode.ToUpper()
$CloseMode = $CloseMode.ToUpper()
$ForceTok  = if ($Force) { 'FORCE' } else { '' }

if ($Action -notin @('OPEN','CLOSE')) {
    [Console]::Error.WriteLine('ERROR: -Action must be open|close')
    exit $script:EX_USAGE
}
# PDB name: ALL or a valid identifier (no injection via name).
if ($Pdb -ne 'ALL' -and $Pdb -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -Pdb '$Pdb' is not a valid PDB identifier (or ALL).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid pdb name'
    exit $script:EX_USAGE
}

$Task = "pdb-$($Action.ToLower())"
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "$Action PDB $Pdb ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    if ($Action -eq 'OPEN') {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER PLUGGABLE DATABASE $Pdb OPEN $OpenMode $ForceTok -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER PLUGGABLE DATABASE $Pdb CLOSE $CloseMode -----")
    }
    [Console]::Error.WriteLine('(idempotent: if already in the target mode, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ pdb = $Pdb; action = $Action } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# Precheck: connection reachable.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$defs = "PDB_NAME=$Pdb`nDEFINE PDB_ACTION=$Action`nDEFINE OPEN_MODE=$OpenMode`nDEFINE CLOSE_MODE=$CloseMode`nDEFINE FORCE_OPEN=$ForceTok"
$sql  = "DEFINE $defs`n@$SqlDir/pdb_open_close.sql"

$rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; pdb = $Pdb } -Msg "$Action failed"
    exit $script:EX_GENERAL
}

# Postcheck: confirm resulting mode. For OPEN expect not MOUNTED; for CLOSE expect MOUNTED.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "PDB $Pdb in expected mode" -ScriptBlock {
    $q = "SELECT open_mode FROM v`$pdbs WHERE ('$Pdb'='ALL' AND con_id>2) OR name=UPPER('$Pdb');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($Action -eq 'OPEN') {
        if ($out -notmatch 'READ (WRITE|ONLY)|MIGRATE') { throw 'PDB not open after OPEN' }
    } else {
        if ($out -match 'READ (WRITE|ONLY)|MIGRATE') { throw 'PDB still open after CLOSE' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ pdb = $Pdb; action = $Action } -Msg "PDB $Action ensured"
exit $script:EX_OK
