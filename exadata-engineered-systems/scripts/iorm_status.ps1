<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only IO Resource Manager (IORM) visibility — cell-side + in-DB

.DESCRIPTION
  Behaviour-equivalent to iorm_status.sh. Read-only IORM picture across BOTH layers:
    1) inter-database / category IORM plan -> on the storage CELLS; read with
       `cellcli -e LIST IORMPLAN DETAIL` (+ LIST METRICCURRENT for IORM_DATABASE).
       Host-side; SQLcl MCP cannot reach it.
    2) intra-database DBRM consumer-group plan -> in the DB; read via dba_ai_conn
       with sql/iorm_status.sql.
  Reports both; changes NOTHING. Cell IORMPLAN config (ALTER IORMPLAN) is TIER 3 ->
  references\runbooks.md#iorm-config. Activating an in-DB DBRM plan is the separate
  T2 dbrm_plan_apply.ps1.

  Mechanism: script (host) for cellcli/dcli; sqlcl-mcp for the in-DB half. Idempotent.

.PARAMETER CellGroup  dcli group file of cell hostnames.
.PARAMETER Cell       single cell host.
.PARAMETER SkipCell   skip the cell-side IORMPLAN read.
.PARAMETER SkipInDb   skip the in-DB DBRM summary.
#>
# TIER: T1 | OBSERVE | read-only IORM visibility (cell IORMPLAN + in-DB DBRM)
[CmdletBinding()]
param(
    [string]$CellGroup,
    [string]$Cell,
    [switch]$SkipCell,
    [switch]$SkipInDb,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'exadata'
$Task  = 'iorm-status-l3'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlFile    = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'iorm_status.sql'
$CellcliBin = if ($env:ODB_CELLCLI_BIN) { $env:ODB_CELLCLI_BIN } else { 'cellcli' }
$DcliBin    = if ($env:ODB_DCLI_BIN)    { $env:ODB_DCLI_BIN }    else { 'dcli' }
if (-not $CellGroup -and $env:ODB_CELL_GROUP) { $CellGroup = $env:ODB_CELL_GROUP }

if ($Help) {
    Write-Host 'Usage: iorm_status.ps1 [-CellGroup <file>] [-Cell <host>] [-SkipCell] [-SkipInDb]'
    Write-Host '  Read-only (T1). Cell IORMPLAN config is T3 #iorm-config; in-DB activate is T2 dbrm_plan_apply.'
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only IORM visibility (cell IORMPLAN + in-DB DBRM)'

# ---- Cell-side IORM plan (read-only) ----
if (-not $SkipCell) {
    if (-not $Cell -and -not $CellGroup) {
        foreach ($f in @('/opt/oracle.SupportTools/onecommand/cell_group', 'C:/oracle/cell_group')) {
            if (Test-Path -LiteralPath $f -PathType Leaf) { $CellGroup = $f; break }
        }
    }
    $runner = $null
    if ($CellGroup -and (Test-Path -LiteralPath $CellGroup -PathType Leaf) -and (Get-Command $DcliBin -ErrorAction SilentlyContinue)) {
        $runner = 'dcli'
    } elseif (Get-Command $CellcliBin -ErrorAction SilentlyContinue) {
        $runner = 'cellcli'
    }

    if (-not $runner) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
            -Msg 'no reachable cellcli/dcli (off-cluster?); skipping cell IORMPLAN, in-DB DBRM only'
    } else {
        function Invoke-Verb {
            param([string]$Verb)
            if ($runner -eq 'dcli') { $out = & $DcliBin -g $CellGroup cellcli -e $Verb 2>&1 }
            elseif ($Cell)          { $out = & $CellcliBin -h $Cell -e $Verb 2>&1 }
            else                    { $out = & $CellcliBin -e $Verb 2>&1 }
            return ($out | Out-String)
        }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ runner = $runner } -Msg 'reading cell IORMPLAN (read-only)'
        Write-Output '===== cellcli: LIST IORMPLAN DETAIL ====='
        try { (Invoke-Verb -Verb 'LIST IORMPLAN DETAIL' | Invoke-OdbRedact) | ForEach-Object { Write-Output $_ } } catch { Write-Output $_.Exception.Message }
        Write-Output "===== cellcli: LIST METRICCURRENT WHERE objectType = 'IORM_DATABASE' ====="
        try { (Invoke-Verb -Verb "LIST METRICCURRENT ATTRIBUTES name,metricObjectName,metricValue WHERE objectType = 'IORM_DATABASE'" | Invoke-OdbRedact) | ForEach-Object { Write-Output $_ } } catch { Write-Output $_.Exception.Message }
    }
}

# ---- In-DB DBRM plan (read-only via dba_ai_conn) ----
if (-not $SkipInDb) {
    if (-not (Test-Path -LiteralPath $SqlFile)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
        exit $script:EX_GENERAL
    }
    $pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
        if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
    }
    if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

    $report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
    $rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
    $reportText = ($report | Out-String)
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $rc } -Msg 'in-DB DBRM/IORM summary failed'
        exit $rc
    }
    Write-Output $reportText
    foreach ($k in @('active_top_plan', 'consumer_groups_active')) {
        $m = [regex]::Matches($reportText, "KEYVAL $([regex]::Escape($k))=([^\s]+)")
        if ($m.Count -gt 0) {
            Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key $k -Value $m[$m.Count - 1].Groups[1].Value
        }
    }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Msg 'IORM visibility complete (cell IORMPLAN config is T3 #iorm-config; in-DB DBRM activate is T2 dbrm_plan_apply)'
exit $script:EX_OK
