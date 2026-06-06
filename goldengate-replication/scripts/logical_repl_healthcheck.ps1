# TIER: T1 | OBSERVE | read-only logical-replication / GoldenGate health triage
#
# Logical-replication troubleshooting collector for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to logical_repl_healthcheck.sh.
#
# WHAT THIS DOES (read-only L1 automation behind the L3 "Logical replication
# troubleshooting" task):
#   * Runs in-DB diagnostics (sql/logical_repl_diagnostics.sql) + lag gate
#     (sql/replication_lag.sql) via wallet-backed dba_ai_conn.
#   * OPTIONALLY collects host-side GoldenGate status via a READ-ONLY OBEY script fed
#     to the admin client (INFO ALL / LAG / STATS). No START/STOP/ALTER. Mechanism
#     "script" (SQLcl MCP cannot run host commands); will later front oracle-dba-ops MCP.
#   * Bundles a timestamped triage report under the canonical Windows log dir.
#
# T1 read-only; no dry-run needed. FIXES (reposition, SKIPTRANSACTION, reinstantiate,
#   repair corrupt trail) are TIER 3 -> references/runbooks.md#logical-repl-troubleshooting.
#
# Usage:
#   .\logical_repl_healthcheck.ps1 [-MaxLagSecs N] [-AdminClient PATH] [-ConnectUrl URL]
#
# Exit codes: 0 ok, 2 usage, 4 connect, 7 postcheck (lag breach), 8 secret. Read-only.

[CmdletBinding()]
param(
    [int]$MaxLagSecs = -1,
    [string]$AdminClient,
    [string]$ConnectUrl,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Task  = 'logical-repl-troubleshoot'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'logical-replication troubleshooting collector ; read-only'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

# Guard: CONNECT URL must not carry a plaintext password.
if ($ConnectUrl -and ($ConnectUrl -match '(?i)password=' -or $ConnectUrl -match '//[^/]+:[^/]+@')) {
    [Console]::Error.WriteLine('ERROR: -ConnectUrl must not contain a password; use a credential-store alias.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext in connect-url rejected'
    exit $script:EX_SECRET
}

$ReportDir = Join-Path $script:ODB_LOG_ROOT $Skill
if (-not (Test-Path $ReportDir)) { New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null }
$Stamp  = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$Report = Join-Path $ReportDir "repl_triage_$Stamp.txt"

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ report = $Report } -Msg 'starting logical-replication triage (read-only)'

# ---- 1. in-DB diagnostics via dba_ai_conn ----
$header = @(
    '====================================================================',
    " GoldenGate / logical-replication triage  $Stamp",
    '====================================================================',
    '--- in-DB diagnostics (dba_ai_conn) ---'
)
Set-Content -LiteralPath $Report -Value $header -Encoding utf8

try {
    $diag = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/logical_repl_diagnostics.sql" | Out-String
    Add-Content -LiteralPath $Report -Value $diag -Encoding utf8
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'diagnostics SQL connect failed'
    [Console]::Error.WriteLine("WARNING: in-DB diagnostics failed to run (see $Report).")
}

# ---- 2. lag gate (optional fail on breach) ----
Add-Content -LiteralPath $Report -Value "`n--- replication lag ---" -Encoding utf8
$lagRc = 0
try {
    if ($MaxLagSecs -ge 0) {
        $sql = "VARIABLE max_lag_secs NUMBER`nEXEC :max_lag_secs := $MaxLagSecs;`n@$SqlDir/replication_lag.sql"
        $lagOut = Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String
        Add-Content -LiteralPath $Report -Value $lagOut -Encoding utf8
        # replication_lag.sql exits 7 on breach -> Connect-Db maps non-zero to EX_CONNECT;
        # we treat a non-OK return under a threshold as a lag breach signal.
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { $lagRc = $script:EX_POSTCHECK }
    } else {
        $lagOut = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/replication_lag.sql" | Out-String
        Add-Content -LiteralPath $Report -Value $lagOut -Encoding utf8
    }
} catch {
    if ($MaxLagSecs -ge 0) { $lagRc = $script:EX_POSTCHECK }
    Add-Content -LiteralPath $Report -Value "lag check error: $($_.Exception.Message)" -Encoding utf8
}

# ---- 3. optional host-side admin-client INFO (read-only OBEY) ----
if ($AdminClient) {
    Add-Content -LiteralPath $Report -Value "`n--- host-side GoldenGate status (read-only INFO/LAG/STATS) ---" -Encoding utf8
    $resolved = Get-Command $AdminClient -ErrorAction SilentlyContinue
    if ($resolved -or (Test-Path -LiteralPath $AdminClient)) {
        $obeyTmp = Join-Path ([System.IO.Path]::GetTempPath()) ("gg_info_{0}.oby" -f ([System.IO.Path]::GetRandomFileName()))
        try {
            $obey = @()
            if ($ConnectUrl) { $obey += "CONNECT $ConnectUrl" }
            $obey += 'INFO ALL'
            $obey += 'LAG EXTRACT *'
            $obey += 'LAG REPLICAT *'
            $obey += 'STATS REPLICAT *, TOTALSONLY *, LATEST'
            Set-Content -LiteralPath $obeyTmp -Value $obey -Encoding utf8
            $infoOut = & $AdminClient OBEY $obeyTmp 2>&1 | Out-String
            Add-Content -LiteralPath $Report -Value $infoOut -Encoding utf8
        } finally {
            if (Test-Path -LiteralPath $obeyTmp) { Remove-Item -LiteralPath $obeyTmp -Force -ErrorAction SilentlyContinue }
        }
    } else {
        Add-Content -LiteralPath $Report -Value "NOTE: admin client '$AdminClient' not found/executable; skipped host-side status." -Encoding utf8
    }
}

[Console]::Error.WriteLine("=== triage report written: $Report ===")
Get-Content -LiteralPath $Report | ForEach-Object { [Console]::Error.WriteLine($_) }

$bytes = (Get-Item -LiteralPath $Report -ErrorAction SilentlyContinue).Length
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'triage_report_bytes' -Value ([string]([int64]$bytes))

if ($lagRc -eq $script:EX_POSTCHECK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; max_lag = $MaxLagSecs } -Msg 'lag exceeds threshold; see runbook #logical-repl-troubleshooting'
    exit $script:EX_POSTCHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ report = $Report } -Msg 'logical-replication triage complete'
exit $script:EX_OK
