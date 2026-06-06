# TIER: T1 | OBSERVE | read-only replication lag (ggsci LAG + heartbeat/DB latency)
#
# End-to-end GoldenGate replication-lag monitoring for OGG 19c & 21c+ (Classic ggsci or
# Microservices adminclient) against Oracle DB 19c & 23ai, EE, single_instance / DG.
# Behaviour-equivalent to lag_monitor.sh.
#
# What it does (READ-ONLY):
#   * Runs "LAG EXTRACT *" / "LAG REPLICAT *" + "INFO ALL" for host-side lag per process.
#   * Runs sql/replication_lag.sql via dba_ai_conn for in-DB heartbeat / apply / capture lag.
#   * Compares worst observed lag to -Warn / -Crit and emits metrics + a severity outcome.
#     Still exits 0 (observation never fails the run; severity travels in the metric/log).
#
# Host LAG commands cannot go through the SQLcl MCP server (restrict level 4 = no host
# commands); they run here. In-DB portion goes through dba_ai_conn (wallet).
#
# Credentials: ggsci/adminclient via the GG credential store; SQLcl via dba_ai_conn.
# No passwords on any CLI. No plaintext.
#
# Usage:
#   .\lag_monitor.ps1 [-GgHome DIR] [-Mode classic|micro|auto] [-Deployment NAME]
#                     [-Warn SEC] [-Crit SEC] [-NoDb] [-DbOnly] [-Help]
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect/tool-missing).

[CmdletBinding()]
param(
    [string]$GgHome,
    [ValidateSet('classic','micro','auto')][string]$Mode = 'auto',
    [string]$Deployment,
    [int]$Warn = 60,
    [int]$Crit = 300,
    [switch]$NoDb,
    [switch]$DbOnly,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Task  = 'lag-monitor'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'replication lag (read-only)'

if (-not $GgHome) { if ($env:OGG_HOME) { $GgHome = $env:OGG_HOME } elseif ($env:GG_HOME) { $GgHome = $env:GG_HOME } }

try { Assert-NoPlaintextSecret -Args @($GgHome, $Deployment) }
catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in args'
    exit $script:EX_SECRET
}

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
        $c = Get-Command 'adminclient' -ErrorAction SilentlyContinue
        if ($c) { $script:ggCli = $c.Source; $script:ggKind = 'micro'; return $true }
    }
    return $false
}

function Invoke-GgLag {
    $cmds = @('LAG EXTRACT *','LAG REPLICAT *','INFO ALL')
    if ($ggKind -eq 'classic') {
        Push-Location (Split-Path -Parent $ggCli)
        try { (($cmds + 'EXIT') -join "`n") | & $ggCli 2>&1 | Invoke-OdbRedact }
        finally { Pop-Location }
    }
    else {
        $connect = 'CONNECT https://localhost AS ggadmin'
        if ($Deployment) { $connect += " DEPLOYMENT $Deployment" }
        ((@($connect) + $cmds + 'EXIT') -join "`n") | & $ggCli 2>&1 | Invoke-OdbRedact
    }
}

# Parse "HH:MM:SS" lag tokens out of the report and return the largest in seconds.
function Get-MaxLagSeconds {
    param([string]$Text)
    $max = 0
    foreach ($m in [regex]::Matches($Text, '\b(\d{1,3}):(\d{2}):(\d{2})\b')) {
        $s = [int]$m.Groups[1].Value * 3600 + [int]$m.Groups[2].Value * 60 + [int]$m.Groups[3].Value
        if ($s -gt $max) { $max = $s }
    }
    return $max
}

$hostMaxLag = 0

if (-not $DbOnly) {
    if (-not (Find-GgCli)) {
        [Console]::Error.WriteLine('ERROR: could not locate ggsci/adminclient (set -GgHome or $OGG_HOME, or use -DbOnly).')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'GoldenGate CLI not found'
        exit $script:EX_CONNECT
    }
    [Console]::Error.WriteLine("----- GoldenGate $ggKind LAG report -----")
    $ggOut = (Invoke-GgLag | Out-String)
    Write-Output $ggOut
    $hostMaxLag = Get-MaxLagSeconds -Text $ggOut
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'host_max_lag_sec' -Value "$hostMaxLag"
}

if (-not $NoDb) {
    if (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue) {
        [Console]::Error.WriteLine('----- in-DB lag (replication_lag.sql via dba_ai_conn) -----')
        $sql = "DEFINE LAG_WARN_SEC=$Warn`nDEFINE LAG_CRIT_SEC=$Crit`n@$SqlDir/replication_lag.sql"
        $rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
        if ($rc -ne $script:EX_OK) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'in-DB replication_lag.sql failed'
            if ($DbOnly) { exit $script:EX_CONNECT }
        }
    }
    else {
        [Console]::Error.WriteLine('NOTE: sqlcl not on PATH; skipping in-DB lag.')
        if ($DbOnly) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl missing for -DbOnly'; exit $script:EX_CONNECT }
    }
}

$sev = 'ok'; $sevNum = 0
if ($hostMaxLag -ge $Crit) { $sev = 'critical'; $sevNum = 2 }
elseif ($hostMaxLag -ge $Warn) { $sev = 'warning'; $sevNum = 1 }
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'lag_severity_numeric' -Value "$sevNum"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ host_max_lag_sec = $hostMaxLag; warn = $Warn; crit = $Crit; severity = $sev } -Msg 'lag monitor reported'
exit $script:EX_OK
