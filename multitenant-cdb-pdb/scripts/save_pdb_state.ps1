# TIER: T2 | REVERSIBLE | persist/discard a PDB open-mode across CDB restart ; --dry-run default ; --execute to act
#
# Save PDB state (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to save_pdb_state.sh.
# In-DB DDL (ALTER PLUGGABLE DATABASE ... SAVE/DISCARD STATE) runs through the SQLcl
# saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext credentials.
#
# SAVE STATE captures whatever a PDB's CURRENT open mode is, so that after a CDB
# restart the PDB is automatically re-opened to that mode. DISCARD STATE removes
# that persistence. On Data Guard, run on the PRIMARY.
#
# Idempotent (see sql/pdb_save_state.sql): SAVE when already saved -> NOOP;
# DISCARD when none exists -> NOOP. Reversible: SAVE <-> DISCARD.
#
# -EnsureOpen <mode> first opens the PDB to the desired mode (via pdb_open_close.ps1)
# and only THEN saves it (SAVE captures the CURRENT mode).
#
# Usage:
#   .\save_pdb_state.ps1 -Pdb NAME|ALL -Action save|discard
#                        [-EnsureOpen "READ WRITE"|"READ ONLY"] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Pdb,
    [string]$Action,
    [string]$EnsureOpen,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 29 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'
$Task = 'pdb-save-state'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Pdb -or -not $Action) {
    [Console]::Error.WriteLine('ERROR: -Pdb and -Action are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Pdb/-Action'
    Show-Usage
    exit $script:EX_USAGE
}
$Action = $Action.ToUpper()
if ($EnsureOpen) { $EnsureOpen = $EnsureOpen.ToUpper() }
if ($Action -notin @('SAVE','DISCARD')) {
    [Console]::Error.WriteLine('ERROR: -Action must be save|discard')
    exit $script:EX_USAGE
}
if ($Pdb -ne 'ALL' -and $Pdb -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -Pdb '$Pdb' is not a valid PDB identifier (or ALL).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid pdb name'
    exit $script:EX_USAGE
}

$Task = "pdb-state-$($Action.ToLower())"
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "$Action STATE for PDB $Pdb ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    if ($EnsureOpen) { [Console]::Error.WriteLine("----- [dry-run] would first: ALTER PLUGGABLE DATABASE $Pdb OPEN $EnsureOpen (via pdb_open_close.ps1) -----") }
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER PLUGGABLE DATABASE $Pdb $Action STATE -----")
    [Console]::Error.WriteLine('(idempotent: SAVE when already saved / DISCARD when none -> no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ pdb = $Pdb; action = $Action } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

# Optional: open to desired mode FIRST (SAVE captures current mode).
if ($EnsureOpen -and $Action -eq 'SAVE') {
    & "$PSScriptRoot/pdb_open_close.ps1" -Pdb $Pdb -Action open -OpenMode $EnsureOpen --execute
    if ($LASTEXITCODE -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; pdb = $Pdb } -Msg 'pre-open before SAVE STATE failed'
        exit $script:EX_GENERAL
    }
}

$sql = "DEFINE PDB_NAME=$Pdb`nDEFINE STATE_ACTION=$Action`n@$SqlDir/pdb_save_state.sql"
$rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; pdb = $Pdb } -Msg "$Action STATE failed"
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "PDB $Pdb saved-state $Action verified" -ScriptBlock {
    $q = "SELECT COUNT(*) c FROM dba_pdb_saved_states s JOIN v`$pdbs p ON p.con_id=s.con_id WHERE ('$Pdb'='ALL' AND p.con_id>2 AND p.name<>'PDB`$SEED') OR p.name=UPPER('$Pdb');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($Action -eq 'SAVE') {
        if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'no saved state after SAVE' }
    } else {
        if ($out -notmatch '(^|\s)0(\s|$)') { throw 'saved state still present after DISCARD' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ pdb = $Pdb; action = $Action } -Msg "PDB $Action STATE ensured"
exit $script:EX_OK
