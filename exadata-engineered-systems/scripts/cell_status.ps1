<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only Exadata storage-cell status via cellcli/dcli (no mutation)

.DESCRIPTION
  Behaviour-equivalent to cell_status.sh. Read-only storage-cell management VISIBILITY for
  Exadata. Runs the safe, LIST-only cellcli verbs across one or all cells (via dcli when a
  cell group file is present) to surface cell/celldisk/griddisk/flashcache/flashlog health
  and unexamined critical alerts. Performs NO mutation. Destructive cell-management actions
  (drop/recreate griddisks, resize, flashcache create, firmware) are TIER 3 and live in
  references\runbooks.md#cell-management.

  Mechanism: script (host). cellcli/dcli are OS binaries SQLcl MCP cannot run (restrict
  level 4). On Windows these run via a remote shell / management host with the cell tools
  in PATH; off-cluster the script logs noop and exits 0.

  Idempotent: read-only; safe to schedule. A cell ALERT or non-NORMAL griddisk is a
  FINDING (logged), not a script failure.

.PARAMETER CellGroup  dcli group file of cell hostnames (default: auto-detect).
.PARAMETER Cell       single cell host (mutually exclusive with CellGroup).
.PARAMETER Detail     use LIST ... DETAIL for fuller attribute dumps.

  Env (never credentials; cellcli/dcli use key-based SSH set up out of band):
    ODB_CELLCLI_BIN / ODB_DCLI_BIN / ODB_CELL_GROUP
#>
# TIER: T1 | OBSERVE | read-only cellcli/dcli storage-cell status (no mutation)
[CmdletBinding()]
param(
    [string]$CellGroup,
    [string]$Cell,
    [switch]$Detail,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'exadata'
$Task  = 'cell-status-l3'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$CellcliBin = if ($env:ODB_CELLCLI_BIN) { $env:ODB_CELLCLI_BIN } else { 'cellcli' }
$DcliBin    = if ($env:ODB_DCLI_BIN)    { $env:ODB_DCLI_BIN }    else { 'dcli' }
if (-not $CellGroup -and $env:ODB_CELL_GROUP) { $CellGroup = $env:ODB_CELL_GROUP }

if ($Help) {
    Write-Host 'Usage: cell_status.ps1 [-CellGroup <file>] [-Cell <host>] [-Detail]'
    Write-Host '  Read-only (T1) cellcli/dcli LIST verbs. No mutation. Cell mutation is T3 #cell-management.'
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only cellcli/dcli storage-cell status (no mutation)'

# Auto-detect a cell group file if neither -Cell nor -CellGroup given.
if (-not $Cell -and -not $CellGroup) {
    foreach ($f in @('/opt/oracle.SupportTools/onecommand/cell_group', 'C:/oracle/cell_group')) {
        if (Test-Path -LiteralPath $f -PathType Leaf) { $CellGroup = $f; break }
    }
}

$det = if ($Detail) { ' DETAIL' } else { '' }

# READ-ONLY cellcli verbs. LIST only — never CREATE/ALTER/DROP.
$verbs = @(
    "LIST CELL ATTRIBUTES name,status,cellsrvStatus,msStatus,rsStatus$det",
    "LIST CELLDISK ATTRIBUTES name,status,disktype,errorCount$det",
    "LIST GRIDDISK ATTRIBUTES name,status,asmmodestatus,asmdeactivationoutcome$det",
    "LIST PHYSICALDISK ATTRIBUTES name,status,physicalSerial,errorCount WHERE status != 'normal'",
    "LIST FLASHCACHE ATTRIBUTES name,status,size,degradedCelldisks$det",
    "LIST FLASHLOG ATTRIBUTES name,status,size$det",
    "LIST IORMPLAN ATTRIBUTES name,catPlan,dbPlan,status$det",
    "LIST ALERTHISTORY ATTRIBUTES name,severity,alertMessage,examinedBy WHERE severity = 'critical' AND examinedBy = ''"
)

# Decide runner: dcli for a group, cellcli for a single/local cell.
$runner = $null
if ($CellGroup -and (Test-Path -LiteralPath $CellGroup -PathType Leaf) -and (Get-Command $DcliBin -ErrorAction SilentlyContinue)) {
    $runner = 'dcli'
} elseif (Get-Command $CellcliBin -ErrorAction SilentlyContinue) {
    $runner = 'cellcli'
}

if (-not $runner) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
        -Msg 'no reachable cellcli/dcli (off-cluster?); skipping host cell status. Use sql/exadata_health_summary.sql for in-DB signal.'
    exit $script:EX_OK
}

function Invoke-Verb {
    param([string]$Verb)
    if ($runner -eq 'dcli') {
        $out = & $DcliBin -g $CellGroup cellcli -e $Verb 2>&1
    } else {
        if ($Cell) { $out = & $CellcliBin -h $Cell -e $Verb 2>&1 }
        else       { $out = & $CellcliBin -e $Verb 2>&1 }
    }
    return ($out | Out-String)
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ runner = $runner; group = $(if ($CellGroup) { $CellGroup } else { 'none' }); cell = $(if ($Cell) { $Cell } else { 'all' }) } `
    -Msg 'collecting read-only cell status'

$findings = 0
$alertsOut = ''
$griddiskOut = ''
foreach ($verb in $verbs) {
    Write-Output "===== cellcli: $verb ====="
    $out = ''
    try { $out = Invoke-Verb -Verb $verb } catch { $out = "$($_.Exception.Message)" }
    ($out | Invoke-OdbRedact) | ForEach-Object { Write-Output $_ }
    if ($verb -match 'ALERTHISTORY') { $alertsOut = $out }
    if ($verb -match 'GRIDDISK')     { $griddiskOut = $out }
}

# Findings (surfaced, non-fatal): unexamined critical alerts, non-NORMAL griddisks.
if ($alertsOut -and $alertsOut -imatch 'critical') {
    $n = ([regex]::Matches($alertsOut, '(?i)critical')).Count
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'unexamined_critical_alerts'; count = $n } -Msg 'critical cell alerts not yet examined; investigate'
    $findings++
}
if ($griddiskOut -and $griddiskOut -imatch 'OFFLINE|SYNCING|inactive') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'griddisk_not_normal' } -Msg 'one or more griddisks not ONLINE/active; check ASM rebalance / cell health'
    $findings++
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'cell_status_findings' -Value "$findings"
if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'cell status report complete WITH findings (review above); mutation is T3 #cell-management'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'cell status report complete; no findings'
}
exit $script:EX_OK
