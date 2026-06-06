<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only Exadata health check (exachk via AHF) + in-DB summary

.DESCRIPTION
  Behaviour-equivalent to run_exachk.sh. Executes the Exadata health check (Oracle AHF
  / exachk) and pairs it with the read-only in-DB summary
  (sql/exadata_health_summary.sql via dba_ai_conn). exachk is a READ-ONLY assessment;
  it writes an HTML/zip report and changes nothing. Self-executes freely (T1).

  Mechanism: script (host) for ahfctl/exachk (OS binaries SQLcl MCP cannot run at
  restrict level 4); sqlcl-mcp for the in-DB summary. Idempotent: read-only; a run in
  progress (lock present) no-ops. A failing best-practice is a FINDING, not a failure.

.PARAMETER Profile      exachk profile (default 'exadata').
.PARAMETER OutputDir    where exachk writes its report (default $env:ODB_EXACHK_OUTDIR
                        or C:/ProgramData/oracle-dba/logs/exadata/exachk).
.PARAMETER Silent       pass -s to exachk (no prompts).
.PARAMETER SkipInDb     skip the SQLcl in-DB summary.
#>
# TIER: T1 | OBSERVE | read-only Exadata exachk health check + in-DB summary
[CmdletBinding()]
param(
    [string]$Profile = 'exadata',
    [string]$OutputDir,
    [switch]$Silent,
    [switch]$SkipInDb,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'exadata'
$Task  = 'exachk-health-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'exadata_health_summary.sql'
$AhfctlBin = if ($env:ODB_AHFCTL_BIN) { $env:ODB_AHFCTL_BIN } else { 'ahfctl' }
$ExachkBin = if ($env:ODB_EXACHK_BIN) { $env:ODB_EXACHK_BIN } else { 'exachk' }
if (-not $OutputDir) {
    $OutputDir = if ($env:ODB_EXACHK_OUTDIR) { $env:ODB_EXACHK_OUTDIR } else { 'C:/ProgramData/oracle-dba/logs/exadata/exachk' }
}

if ($Help) {
    Write-Host 'Usage: run_exachk.ps1 [-Profile <name>] [-OutputDir <dir>] [-Silent] [-SkipInDb]'
    Write-Host '  Read-only (T1). Uses ahfctl/exachk (OS auth) + SQLcl dba_ai_conn. No credentials on argv.'
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only Exadata exachk health check + in-DB summary'

if (-not (Test-Path $OutputDir)) { New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null }
$Lock = Join-Path $OutputDir '.exachk.running'

# Idempotency: a run already in progress -> no-op.
if (Test-Path -LiteralPath $Lock) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Msg "exachk run already in progress (lock $Lock); skipping"
    exit $script:EX_OK
}

# Resolve which health-check binary to call. Prefer ahfctl, fall back to exachk.
$Runner = $null
if (Get-Command $AhfctlBin -ErrorAction SilentlyContinue) { $Runner = 'ahfctl' }
elseif (Get-Command $ExachkBin -ErrorAction SilentlyContinue) { $Runner = 'exachk' }

function Invoke-HealthCheck {
    New-Item -ItemType File -Path $Lock -Force | Out-Null
    try {
        if ($Runner -eq 'ahfctl') {
            $a = @('analysis', '--type', 'exachk', '--output', $OutputDir)
            if ($Silent) { $a += '-s' }
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
                -Extra @{ runner = 'ahfctl'; profile = $Profile; outdir = $OutputDir } -Msg 'launching ahfctl exachk analysis (read-only)'
            $out = & $AhfctlBin @a 2>&1
        } else {
            $a = @('-o', $OutputDir)
            if ($Silent) { $a += '-s' }
            if ($Profile) { $a += @('-profile', $Profile) }
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
                -Extra @{ runner = 'exachk'; profile = $Profile; outdir = $OutputDir } -Msg 'launching exachk (read-only)'
            $out = & $ExachkBin @a 2>&1
        }
        $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        return $rc
    } finally {
        Remove-Item -LiteralPath $Lock -Force -ErrorAction SilentlyContinue
    }
}

if (-not $Runner) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
        -Msg 'neither ahfctl nor exachk found on PATH; skipping host health check, running in-DB summary only'
} else {
    $rc = Invoke-HealthCheck
    if ($null -eq $rc) { $rc = 0 }
    if ($rc -eq 0) {
        $newest = Get-ChildItem -Path $OutputDir -Include *.zip, *.html -File -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($newest) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
                -Extra @{ report = $newest.FullName } -Msg 'exachk report produced'
        }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'exachk_runs' -Value '1'
    } else {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = 'exachk_nonzero_exit' } -Msg "exachk returned non-zero (findings likely); review the report in $OutputDir"
    }
}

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
            -Extra @{ code = $rc } -Msg 'in-DB Exadata summary failed'
        exit $rc
    }
    Write-Output $reportText
    foreach ($k in @('cell_count', 'asm_dg_max_pct_used', 'asm_disks_not_normal', 'asm_rebalance_active')) {
        $m = [regex]::Matches($reportText, "KEYVAL $([regex]::Escape($k))=([^\s]+)")
        if ($m.Count -gt 0) {
            Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key $k -Value $m[$m.Count - 1].Groups[1].Value
        }
    }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'exachk health check + in-DB summary complete'
exit $script:EX_OK
