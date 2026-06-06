<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | set a segment's CELL_FLASH_CACHE attribute ; --dry-run default ; --execute

.DESCRIPTION
  Behaviour-equivalent to flashcache_hint.sh. In-DB half of Exadata Smart Flash Cache
  tuning: set a table's CELL_FLASH_CACHE storage attribute (KEEP | DEFAULT | NONE) so the
  cells pin/keep a hot segment in flash. REVERSIBLE: metadata attribute; revert by setting
  it back to DEFAULT (prior value printed). Does NOT move data. Idempotent: already-set
  -> no-op.

  Mechanism: sqlcl-mcp via sql/flashcache_hint_apply.sql through dba_ai_conn (wallet).
  Cell-side flashcache sizing/creation (cellcli) is host-side and DESTRUCTIVE -> TIER 3
  references\runbooks.md#flashcache-tuning.

.PARAMETER Owner     segment owner.
.PARAMETER Table     table name.
.PARAMETER Mode      KEEP | DEFAULT | NONE.
.PARAMETER Execute   apply (default is dry-run preview).
.PARAMETER DryRun    explicit preview (default).
#>
# TIER: T2 | REVERSIBLE | set CELL_FLASH_CACHE attribute ; --dry-run default ; --execute to act
[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Table,
    [string]$Mode,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill   = 'exadata'
$Task    = 'flashcache-hint-l3'
$Tier    = 'T2'
$Runbook = 'references/runbooks.md#flashcache-tuning'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'flashcache_hint_apply.sql'

if ($Help) {
    Write-Host 'Usage: flashcache_hint.ps1 -Owner HR -Table EMP -Mode KEEP [--execute]'
    Write-Host '  --dry-run (DEFAULT) report current attribute + would-be ALTER; change nothing.'
    Write-Host '  --execute           apply (idempotent: already-set -> no-op).'
    Write-Host '  Cell-side flashcache sizing/creation (cellcli) is TIER 3: references\runbooks.md#flashcache-tuning'
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'set CELL_FLASH_CACHE attribute ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$identRe = '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'
if (-not $Owner -or -not $Table -or -not $Mode) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg '-Owner, -Table and -Mode are all required'
    exit $script:EX_USAGE
}
if (($Owner -notmatch $identRe) -or ($Table -notmatch $identRe)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner/table identifier'
    exit $script:EX_USAGE
}
$ModeUc = $Mode.ToUpperInvariant()
if ($ModeUc -notin @('KEEP', 'DEFAULT', 'NONE')) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg '-Mode must be KEEP, DEFAULT or NONE'
    exit $script:EX_USAGE
}

function Invoke-FcSql {
    $sql = "DEFINE 1=`"$Owner`"`nDEFINE 2=`"$Table`"`nDEFINE 3=`"$ModeUc`"`n@$SqlFile"
    Connect-Db -Skill $Skill -Task $Task -Sql $sql
}
function Report-Current {
    Connect-Db -Skill $Skill -Task $Task -Sql "SELECT owner, table_name, cell_flash_cache FROM dba_tables WHERE UPPER(owner)=UPPER('$Owner') AND UPPER(table_name)=UPPER('$Table');"
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Would run: ALTER TABLE `"$Owner`".`"$Table`" STORAGE (CELL_FLASH_CACHE $ModeUc)")
    [Console]::Error.WriteLine("[dry-run] (idempotent: if already $ModeUc, the action is a no-op)")
    [Console]::Error.WriteLine("[dry-run] NOTE: cell-side flashcache sizing/creation (cellcli) is TIER 3: $Runbook")
    $pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
        if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
    }
    if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }
    Report-Current | Out-Null
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ seg = "$Owner.$Table"; mode = $ModeUc } -Msg 'dry-run: reported current attribute; no change'
    exit $script:EX_OK
}

# --execute
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ seg = "$Owner.$Table"; mode = $ModeUc } -Msg 'applying CELL_FLASH_CACHE attribute (idempotent)'

$out = Invoke-FcSql
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc; seg = "$Owner.$Table" } -Msg 'CELL_FLASH_CACHE apply failed'
    exit $rc
}

if ($outText -match 'flashcache_apply_outcome=blocked') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked `
        -Extra @{ seg = "$Owner.$Table"; mode = $ModeUc } -Msg 'apply blocked (table not found or bad mode); see output'
    exit $script:EX_PRECHECK
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "CELL_FLASH_CACHE=$ModeUc on $Owner.$Table" -ScriptBlock {
    $o = (Report-Current | Out-String)
    if ($o -notmatch [regex]::Escape($ModeUc)) { throw 'attribute not set after apply' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'flashcache_hint_applied' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ seg = "$Owner.$Table"; mode = $ModeUc } -Msg 'CELL_FLASH_CACHE attribute set (reversible: set DEFAULT to revert)'
exit $script:EX_OK
