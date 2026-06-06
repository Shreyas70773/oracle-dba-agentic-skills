# TIER: T1 | OBSERVE | read-only Extract/Replicat process status (ggsci INFO ALL + DB view)
#
# GoldenGate Extract / Replicat / Distribution-path process monitoring for
# Oracle GoldenGate 19c & 21c+ (Classic ggsci OR Microservices adminclient) against
# Oracle DB 19c & 23ai, EE, single_instance / Data Guard. Behaviour-equivalent to
# process_monitor.sh.
#
# What it does (READ-ONLY — never starts/stops/alters anything):
#   * Runs the GoldenGate "INFO ALL" (+ LAG, optional per-group INFO/STATS) report.
#   * Cross-checks the in-DB view via sql/process_status.sql through dba_ai_conn.
#   * Emits machine-parseable metrics (abended/stopped counts) for alerting.
#
# Host commands (ggsci/adminclient) CANNOT go through the SQLcl MCP server (restrict
# level 4 = no host commands); they run here. A future guarded "oracle-dba-ops" MCP
# would front this host call.
#
# Credentials: ggsci/adminclient authenticate via the GG credential store
# (USERIDALIAS / wallet) — NEVER a password on the CLI. In-DB checks use the
# wallet-backed SQLcl saved connection dba_ai_conn.
#
# Usage:
#   .\process_monitor.ps1 [-GgHome DIR] [-Mode classic|micro|auto] [-Deployment NAME]
#                         [-Group NAME] [-NoDb] [-DbOnly] [-Help]
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect/tool-missing).

[CmdletBinding()]
param(
    [string]$GgHome,
    [ValidateSet('classic','micro','auto')][string]$Mode = 'auto',
    [string]$Deployment,
    [string]$Group,
    [switch]$NoDb,
    [switch]$DbOnly,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Task  = 'process-monitor'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 36 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'Extract/Replicat status (read-only)'

if (-not $GgHome) { if ($env:OGG_HOME) { $GgHome = $env:OGG_HOME } elseif ($env:GG_HOME) { $GgHome = $env:GG_HOME } }

# Guard: no plaintext creds in args.
try { Assert-NoPlaintextSecret -Args @($GgHome, $Deployment, $Group) }
catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in args'
    exit $script:EX_SECRET
}

# ---- locate the GoldenGate CLI ----
$ggCli = $null; $ggKind = $null
function Find-GgCli {
    if ($DbOnly) { return $true }
    if ($Mode -in @('classic','auto')) {
        if ($GgHome -and (Test-Path (Join-Path $GgHome 'ggsci.exe'))) { $script:ggCli = (Join-Path $GgHome 'ggsci.exe'); $script:ggKind = 'classic'; return $true }
        if ($GgHome -and (Test-Path (Join-Path $GgHome 'ggsci')))     { $script:ggCli = (Join-Path $GgHome 'ggsci');     $script:ggKind = 'classic'; return $true }
        $c = Get-Command 'ggsci' -ErrorAction SilentlyContinue
        if ($c) { $script:ggCli = $c.Source; $script:ggKind = 'classic'; return $true }
    }
    if ($Mode -in @('micro','auto')) {
        if ($GgHome -and (Test-Path (Join-Path $GgHome 'bin/adminclient.exe'))) { $script:ggCli = (Join-Path $GgHome 'bin/adminclient.exe'); $script:ggKind = 'micro'; return $true }
        if ($GgHome -and (Test-Path (Join-Path $GgHome 'bin/adminclient')))     { $script:ggCli = (Join-Path $GgHome 'bin/adminclient');     $script:ggKind = 'micro'; return $true }
        $c = Get-Command 'adminclient' -ErrorAction SilentlyContinue
        if ($c) { $script:ggCli = $c.Source; $script:ggKind = 'micro'; return $true }
    }
    return $false
}

function Invoke-GgReport {
    if ($ggKind -eq 'classic') {
        $cmds = @('INFO ALL','LAG EXTRACT *','LAG REPLICAT *')
        if ($Group) { $cmds += @("INFO $Group DETAIL", "STATS $Group TOTALSONLY *") }
        $cmds += 'EXIT'
        Push-Location (Split-Path -Parent $ggCli)
        try { ($cmds -join "`n") | & $ggCli 2>&1 | Invoke-OdbRedact }
        finally { Pop-Location }
    }
    else {
        $connect = 'CONNECT https://localhost AS ggadmin'
        if ($Deployment) { $connect += " DEPLOYMENT $Deployment" }
        $cmds = @($connect,'INFO ALL','LAG EXTRACT *','LAG REPLICAT *')
        if ($Group) { $cmds += "INFO $Group DETAIL" }
        $cmds += 'EXIT'
        ($cmds -join "`n") | & $ggCli 2>&1 | Invoke-OdbRedact
    }
}

$abended = 0; $stopped = 0

if (-not $DbOnly) {
    if (-not (Find-GgCli)) {
        [Console]::Error.WriteLine('ERROR: could not locate ggsci/adminclient (set -GgHome or $OGG_HOME, or use -DbOnly).')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'GoldenGate CLI not found'
        exit $script:EX_CONNECT
    }
    [Console]::Error.WriteLine("----- GoldenGate $ggKind report ($ggCli) -----")
    $ggOut = (Invoke-GgReport | Out-String)
    Write-Output $ggOut
    $abended = ([regex]::Matches($ggOut, '(?i)ABENDED')).Count
    $stopped = ([regex]::Matches($ggOut, '(?im)(^|\s)STOPPED(\s|$)')).Count
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'gg_abended' -Value "$abended"
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'gg_stopped' -Value "$stopped"
}

# ---- in-DB cross-check ----
if (-not $NoDb) {
    if (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue) {
        [Console]::Error.WriteLine('----- in-DB GoldenGate dictionary (process_status.sql via dba_ai_conn) -----')
        $rc = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/process_status.sql"
        if ($rc -ne $script:EX_OK) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'in-DB process_status.sql failed'
            if ($DbOnly) { exit $script:EX_CONNECT }
        }
    }
    else {
        [Console]::Error.WriteLine('NOTE: sqlcl not on PATH; skipping in-DB cross-check.')
        if ($DbOnly) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl missing for -DbOnly'; exit $script:EX_CONNECT }
    }
}

if ($abended -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ abended = $abended; stopped = $stopped } -Msg 'process monitor: ABENDED processes present — investigate'
}
else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ abended = $abended; stopped = $stopped } -Msg 'process monitor reported'
}
exit $script:EX_OK
