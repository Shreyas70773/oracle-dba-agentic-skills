# TIER: T2 | REVERSIBLE | unplug a PDB to a manifest (PDB left as UNPLUGGED metadata) ; --dry-run default ; --execute to act
#
# PDB unplug (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to pdb_unplug.sh.
# In-DB DDL (CLOSE + ALTER PLUGGABLE DATABASE ... UNPLUG INTO '<manifest>') runs
# through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
# UNPLUG writes a manifest (.xml or single .pdb archive) and LEAVES the PDB defined
# in this CDB in UNPLUGGED state -- datafiles remain on disk. Reversible. The
# DESTRUCTIVE follow-on (DROP ... KEEP/INCLUDING DATAFILES, then PLUG elsewhere) is
# TIER 3 -> references/runbooks.md#pdb-plug. This wrapper ONLY closes + writes the
# manifest; it never drops.
#
# Idempotent (see sql/pdb_unplug.sql): already UNPLUGGED -> NOOP.
#
# Usage:
#   .\pdb_unplug.ps1 -Pdb NAME -Manifest C:\path\pdb.xml [-Archive xml|pdb] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Pdb,
    [string]$Manifest,
    [string]$Archive = 'XML',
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'
$Task = 'pdb-unplug'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Pdb -or -not $Manifest) {
    [Console]::Error.WriteLine('ERROR: -Pdb and -Manifest are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Pdb/-Manifest'
    Show-Usage
    exit $script:EX_USAGE
}
$Pdb     = $Pdb.ToUpper()
$Archive = $Archive.ToUpper()
if ($Archive -notin @('XML','PDB')) {
    [Console]::Error.WriteLine('ERROR: -Archive must be xml|pdb')
    exit $script:EX_USAGE
}
if ($Pdb -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -Pdb '$Pdb' is not a valid PDB identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid pdb name'
    exit $script:EX_USAGE
}
if ($Manifest -match "['`"]") {
    [Console]::Error.WriteLine('ERROR: manifest path contains quote characters.')
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "unplug PDB $Pdb -> $Manifest ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER PLUGGABLE DATABASE $Pdb CLOSE IMMEDIATE (if open) -----")
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER PLUGGABLE DATABASE $Pdb UNPLUG INTO '$Manifest' -----")
    [Console]::Error.WriteLine('(idempotent: if PDB already UNPLUGGED, the action is a no-op; PDB is NOT dropped)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ pdb = $Pdb; manifest = $Manifest } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# Precheck: manifest dir exists/writable (where visible) + connection reachable.
$manifestDir = Split-Path -Parent $Manifest
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "manifest dir exists: $manifestDir" -ScriptBlock {
    if (-not (Test-Path -LiteralPath $manifestDir)) { throw "manifest dir missing: $manifestDir" }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('NOTE: if the DB server writes to a path not visible on this host, verify dir on the server instead.')
    exit $rc
}
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$sql = "DEFINE PDB_NAME=$Pdb`nDEFINE MANIFEST=$Manifest`nDEFINE ARCHIVE=$Archive`n@$SqlDir/pdb_unplug.sql"
$rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; pdb = $Pdb } -Msg 'unplug failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "PDB $Pdb is UNPLUGGED" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT status FROM cdb_pdbs WHERE UPPER(pdb_name)=UPPER('$Pdb');" | Out-String)
    if ($out -notmatch 'UNPLUGGED') { throw 'PDB not UNPLUGGED after unplug' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ pdb = $Pdb; manifest = $Manifest } -Msg 'PDB unplugged to manifest (PDB left UNPLUGGED; plug/drop are T3)'
exit $script:EX_OK
