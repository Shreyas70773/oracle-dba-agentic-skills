# TIER: T1/T2 | OBSERVE+REVERSIBLE | candidates=T1 ; reorg=T2 (--dry-run default ; --execute)
#
# segment_reorg.ps1 - Online table/segment reorganization via ALTER TABLE ... MOVE ONLINE
# through the SQLcl saved connection dba_ai_conn (wallet). Behaviour-equivalent to
# segment_reorg.sh. In-DB DDL in sql/segment_reorg.sql.
#
# Subcommands:
#   candidates             (T1, OBSERVE) rank reorg candidates by reclaimable space. Read-only.
#   reorg                  (T2, REVERSIBLE) MOVE ONLINE a table to a target tablespace, keeping
#                          indexes usable (UPDATE INDEXES) and rebuilding any UNUSABLE index online.
#                          Reversible: move it back; no data dropped. Needs free space (~size of
#                          the segment) in the target tablespace during the move (precheck).
#
# Idempotent-aware: moving a table already in the target tablespace simply re-packs it
# (still valid and safe); --dry-run is the default for reorg.
#
# Args:
#   -Owner SCHEMA          table owner (required for reorg)
#   -Table NAME            table name (required for reorg)
#   -TargetTs TS           destination tablespace (default: current tablespace = in-place repack)
#   -NoIndexes             skip the defensive online index rebuild loop
#   -OwnerFilter PAT       (candidates only) owner LIKE pattern, default %
#   --execute | --dry-run
#
# Secrets: wallet only. Online MOVE requires EE. Stable across Oracle 19c & 23ai EE.
# See references/version-notes.md for LOB/partition/domain-index caveats.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Table,
    [string]$TargetTs,
    [switch]$NoIndexes,
    [string]$OwnerFilter = '%',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill  = 'storage'
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 27 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('candidates','reorg')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected candidates|reorg).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

# ============================ CANDIDATES (T1) ==============================
if ($Subcommand -eq 'candidates') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'reorg candidates report (read-only)'
    $filter = $OwnerFilter
    if (-not (Test-Ident ($filter -replace '%','A'))) { $filter = '%' }   # keep % usable
    $rc = Connect-Db -Skill $Skill -Task 'reorg-candidates' -Sql "DEFINE SEG_OWNER=$filter`n@$SqlDir/reorg_candidates.sql"
    if ($rc -ne $script:EX_OK) { exit $script:EX_CONNECT }
    Write-LogEvent -Skill $Skill -Task 'reorg-candidates' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ filter = $filter } -Msg 'reorg candidates reported'
    exit $script:EX_OK
}

# ============================ REORG (T2) ===================================
$Tier = 'T2'
$Task = 'seg-reorg'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'online MOVE table to defragment ; --dry-run default ; --execute to act'

if (-not $Owner -or -not $Table) {
    [Console]::Error.WriteLine('ERROR: -Owner and -Table are required for reorg.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Owner/-Table'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Table)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Table must be valid identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner/table'
    exit $script:EX_USAGE
}
$DoIndexes = if ($NoIndexes) { 'NO' } else { 'YES' }

# Default target tablespace = current tablespace of the table (in-place repack).
function Resolve-Target {
    if ($TargetTs) {
        if (-not (Test-Ident $TargetTs)) { [Console]::Error.WriteLine('ERROR: -TargetTs invalid identifier.'); exit $script:EX_USAGE }
        return $TargetTs
    }
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT tablespace_name FROM dba_tables WHERE owner=UPPER('$Owner') AND table_name=UPPER('$Table');" | Out-String)
    $m = [regex]::Match($out, '(?m)^\s*([A-Z][A-Z0-9_$#]+)\s*$')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    $tgt = Resolve-Target
    if (-not $tgt) { $tgt = '<current>' }
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER TABLE ""$Owner"".""$Table"" MOVE ONLINE TABLESPACE ""$tgt"" UPDATE INDEXES -----")
    if ($DoIndexes -eq 'YES') { [Console]::Error.WriteLine('  + defensively REBUILD ONLINE any UNUSABLE indexes') }
    [Console]::Error.WriteLine('  (reversible: move back to the original tablespace; needs ~segment-size free in target during move)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $Owner; table = $Table; target = $tgt } -Msg 'dry-run preview; --execute to reorg'
    exit $script:EX_OK
}

$TgtTs = Resolve-Target
if (-not $TgtTs) {
    [Console]::Error.WriteLine('ERROR: could not resolve target tablespace (table not found?).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'target tablespace unresolved'
    exit $script:EX_PRECHECK
}

# ---- precheck: target free space >= segment size (the move needs a fresh copy) ----
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "free space in $TgtTs >= segment size" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql @"
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT CASE WHEN free_mb >= seg_mb THEN 'OK_SPACE' ELSE 'NO_SPACE' END
FROM (
  SELECT (SELECT NVL(SUM(bytes),0)/1048576 FROM dba_free_space WHERE tablespace_name=UPPER('$TgtTs')) free_mb,
         (SELECT NVL(SUM(bytes),0)/1048576 FROM dba_segments WHERE owner=UPPER('$Owner') AND segment_name=UPPER('$Table') AND segment_type='TABLE') seg_mb
  FROM dual);
"@ | Out-String)
    if ($out -notmatch 'OK_SPACE') { throw 'insufficient free space in target tablespace' }
}
if ($pc -ne $script:EX_OK) {
    [Console]::Error.WriteLine("HINT: grow $TgtTs (bigfile_manage.ps1 resize / add datafile) or pick a larger -TargetTs.")
    exit $script:EX_PRECHECK
}

# ---- act ----
$defines = "DEFINE SEG_OWNER=$Owner`nDEFINE SEG_NAME=$Table`nDEFINE TGT_TS=$TgtTs`nDEFINE DO_INDEXES=$DoIndexes"
$rc = Connect-Db -Skill $Skill -Task $Task -Sql "$defines`n@$SqlDir/segment_reorg.sql"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; owner = $Owner; table = $Table } -Msg 'online MOVE failed'
    exit $script:EX_GENERAL
}

# ---- postcheck: table now in target TS and no UNUSABLE indexes remain ----
$pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Owner.$Table in $TgtTs, indexes usable" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql @"
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'TS='||tablespace_name FROM dba_tables WHERE owner=UPPER('$Owner') AND table_name=UPPER('$Table');
SELECT 'UNUSABLE='||COUNT(*) FROM dba_indexes WHERE table_owner=UPPER('$Owner') AND table_name=UPPER('$Table') AND status='UNUSABLE';
"@ | Out-String)
    if ($out -notmatch "(?i)TS=$([regex]::Escape($TgtTs))") { throw 'table not in target tablespace' }
    if ($out -notmatch 'UNUSABLE=0') { throw 'UNUSABLE indexes remain' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'segment_reorg' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; table = $Table; target = $TgtTs } -Msg 'table reorganized online'
exit $script:EX_OK
