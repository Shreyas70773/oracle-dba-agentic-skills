# TIER: T1 | OBSERVE | read-only Fleet Patching & Provisioning (FPP) inventory via rhpctl query ; self-executes freely
#
# fpp_query.ps1 - L1 observability for Fleet Patching & Provisioning (FPP). Behaviour-
# equivalent to fpp_query.sh. Runs ONLY rhpctl `query` subcommands (image catalogue,
# working copies, clients, series, roles, audit). NEVER imports/moves/upgrades a working
# copy - provisioning/patch ops are TIER 3 -> references/runbooks.md#fpp.
#
# rhpctl is a Grid Infrastructure host tool (no SQLcl MCP) -> .sh/.ps1 mechanism.
# Read-only & idempotent.
#
# Usage:
#   fpp_query.ps1 [--rhpctl PATH] [--client NAME]
# Exit codes: 0 ok, 2 usage, 3 precheck (rhpctl missing).

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$Skill = 'patching'
$Task  = 'fpp-query-l1'
$Tier  = 'T1'

$Rhpctl = if ($env:ODB_RHPCTL) { $env:ODB_RHPCTL } else { '' }
$Client = ''

function Show-Usage {
    Write-Output @'
Usage: fpp_query.ps1 [--rhpctl PATH] [--client NAME]
  --rhpctl PATH   rhpctl binary (default $env:ORACLE_HOME/bin/rhpctl or rhpctl on PATH).
  --client NAME   restrict to one FPP client.
  --help          Show this help.
Read-only (T1): only 'rhpctl query ...' is run. Provisioning/patch ops are T3 (runbook #fpp).
'@
}

for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '--rhpctl' { $Rhpctl = $Args[$i + 1]; $i++ }
        '--client' { $Client = $Args[$i + 1]; $i++ }
        '--help'   { Show-Usage; exit $script:EX_OK }
        '-h'       { Show-Usage; exit $script:EX_OK }
    }
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only FPP inventory (rhpctl query)'

if (-not $Rhpctl) {
    if ($env:ORACLE_HOME) {
        $cand = Join-Path $env:ORACLE_HOME 'bin/rhpctl.bat'
        if (-not (Test-Path $cand)) { $cand = Join-Path $env:ORACLE_HOME 'bin/rhpctl' }
        if (Test-Path $cand) { $Rhpctl = $cand }
    }
    if (-not $Rhpctl -and (Get-Command rhpctl -ErrorAction SilentlyContinue)) { $Rhpctl = 'rhpctl' }
}
if (-not $Rhpctl -or (-not (Get-Command $Rhpctl -ErrorAction SilentlyContinue) -and -not (Test-Path $Rhpctl))) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'rhpctl not found; is this an FPP server/client with GI?'
    exit $script:EX_PRECHECK
}

function Invoke-Query { param([string]$Label, [string[]]$QArgs)
    [Console]::Error.WriteLine("=== rhpctl query $Label ===")
    $out = & $Rhpctl query @QArgs 2>&1
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ rhpctl = $Rhpctl; client = $(if ($Client) { $Client } else { 'ALL' }) } -Msg 'collecting FPP inventory (read-only)'

Invoke-Query -Label 'server'    -QArgs @('server')
Invoke-Query -Label 'image'     -QArgs @('image')
Invoke-Query -Label 'imagetype' -QArgs @('imagetype')
Invoke-Query -Label 'series'    -QArgs @('series')
Invoke-Query -Label 'role'      -QArgs @('role')
if ($Client) {
    Invoke-Query -Label "client $Client"       -QArgs @('client', '-client', $Client)
    Invoke-Query -Label 'workingcopy (client)' -QArgs @('workingcopy', '-client', $Client)
} else {
    Invoke-Query -Label 'client'      -QArgs @('client')
    Invoke-Query -Label 'workingcopy' -QArgs @('workingcopy')
}
Invoke-Query -Label 'audit (recent FPP jobs)' -QArgs @('audit')

$wc = & $Rhpctl query workingcopy 2>$null
$wcCount = (@($wc) | Where-Object { $_ -match '(?i)working ?copy' }).Count
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fpp_working_copies' -Value "$wcCount"

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'FPP inventory report complete (read-only). Provisioning/patch is T3: runbook #fpp'
exit $script:EX_OK
