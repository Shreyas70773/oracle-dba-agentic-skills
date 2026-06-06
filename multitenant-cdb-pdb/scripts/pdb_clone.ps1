# TIER: T2 | REVERSIBLE | local hot clone / snapshot copy of a PDB ; --dry-run default ; --execute to act
#
# PDB clone / snapshot copy (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to pdb_clone.sh.
# In-DB DDL (CREATE PLUGGABLE DATABASE <tgt> FROM <src> [SNAPSHOT COPY] ...) runs
# through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
# Creates a NEW PDB cloned from a source PDB. Hot clone needs ARCHIVELOG + LOCAL UNDO;
# SNAPSHOT COPY additionally needs copy-on-write storage. The new PDB is created
# MOUNTED; this wrapper then opens it READ WRITE (via pdb_open_close.ps1) unless
# -NoOpen is given.
#
# Idempotent (see sql/pdb_clone.sql): existing target -> NOOP. Reversible by
# DROP PLUGGABLE DATABASE <tgt> INCLUDING DATAFILES (TIER 3 -> runbooks.md#pdb-drop).
#
# Usage:
#   .\pdb_clone.ps1 -Src SRC_PDB -Tgt NEW_PDB
#                   [-Kind full|snapshot] [-FileConvert "from,to[,from,to...]"]
#                   [-StorageMax 50G] [-NoOpen] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Src,
    [string]$Tgt,
    [string]$Kind = 'FULL',
    [string]$FileConvert,
    [string]$StorageMax,
    [switch]$NoOpen,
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
$Task = 'pdb-clone'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Src -or -not $Tgt) {
    [Console]::Error.WriteLine('ERROR: -Src and -Tgt are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Src/-Tgt'
    Show-Usage
    exit $script:EX_USAGE
}
$Src  = $Src.ToUpper()
$Tgt  = $Tgt.ToUpper()
$Kind = $Kind.ToUpper()
if ($Kind -notin @('FULL','SNAPSHOT')) {
    [Console]::Error.WriteLine('ERROR: -Kind must be full|snapshot')
    exit $script:EX_USAGE
}
foreach ($n in @($Src, $Tgt)) {
    if ($n -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: '$n' is not a valid PDB identifier.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid pdb name'
        exit $script:EX_USAGE
    }
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "clone PDB $Src -> $Tgt ($Kind) ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    $snap = if ($Kind -eq 'SNAPSHOT') { ' SNAPSHOT COPY' } else { '' }
    [Console]::Error.WriteLine("----- [dry-run] would run: CREATE PLUGGABLE DATABASE $Tgt FROM $Src$snap -----")
    if ($FileConvert) { [Console]::Error.WriteLine("             FILE_NAME_CONVERT=($FileConvert)") }
    if ($StorageMax)  { [Console]::Error.WriteLine("             STORAGE (MAXSIZE $StorageMax)") }
    if (-not $NoOpen) { [Console]::Error.WriteLine("----- [dry-run] then: ALTER PLUGGABLE DATABASE $Tgt OPEN READ WRITE (via pdb_open_close.ps1) -----") }
    [Console]::Error.WriteLine("(idempotent: if target $Tgt already exists, the action is a no-op)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ src = $Src; tgt = $Tgt; kind = $Kind } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# A local hot clone of an OPEN source PDB requires BOTH ARCHIVELOG and LOCAL UNDO.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ARCHIVELOG + LOCAL UNDO + reachable (hot clone)' -ScriptBlock {
    $q = "SELECT 'LOGMODE='||log_mode FROM v`$database;`nSELECT 'LOCALUNDO='||property_value FROM database_properties WHERE property_name='LOCAL_UNDO_ENABLED';"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch 'LOGMODE=ARCHIVELOG') { throw 'not in ARCHIVELOG mode' }
    if ($out -notmatch '(?i)LOCALUNDO=TRUE') { throw 'LOCAL UNDO not enabled' }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('ERROR: local hot clone needs the CDB in ARCHIVELOG mode AND LOCAL UNDO enabled.')
    exit $rc
}

$sql = "DEFINE SRC_PDB=$Src`nDEFINE TGT_PDB=$Tgt`nDEFINE CLONE_KIND=$Kind`nDEFINE FILE_CONV=$FileConvert`nDEFINE STORAGE_MAX=$StorageMax`n@$SqlDir/pdb_clone.sql"
$rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; tgt = $Tgt } -Msg 'clone create failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "clone $Tgt present" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM cdb_pdbs WHERE UPPER(pdb_name)=UPPER('$Tgt');" | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'clone not found after create' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

if (-not $NoOpen) {
    & "$PSScriptRoot/pdb_open_close.ps1" -Pdb $Tgt -Action open -OpenMode 'READ WRITE' --execute
    if ($LASTEXITCODE -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; tgt = $Tgt } -Msg 'clone created but OPEN failed'
        exit $script:EX_GENERAL
    }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ src = $Src; tgt = $Tgt; kind = $Kind } -Msg 'PDB clone ensured'
exit $script:EX_OK
