# TIER: T1 | OBSERVE | read-only Data Guard status report (role, mode, apply lag, gaps)
#
# dg_status.ps1 - Read-only Data Guard health snapshot for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Behaviour-equivalent to dg_status.sh. Fronts the
# in-DB report sql/dg_status.sql (run via the SQLcl saved connection dba_ai_conn /
# wallet) and, when dgmgrl is available, prints the broker's read-only SHOW
# CONFIGURATION. NO changes are made. Self-executes freely (T1, read-only).
#
# Subcommands:
#   db        (default) in-DB role/mode/lag/gap report via dba_ai_conn.
#   broker    dgmgrl SHOW CONFIGURATION + SHOW CONFIGURATION LAG (read-only).
#   all       both.
#
# Secrets: wallet only. dgmgrl connects with "/" (OS auth) by default; override with
# $env:ODB_DGMGRL_CONNECT but NEVER a plaintext password. 19c & 23ai: identical.
#
# Usage:
#   .\dg_status.ps1 [db|broker|all]

[CmdletBinding()]
param(
    [Parameter(Position = 0)][ValidateSet('db','broker','all')][string]$Subcommand = 'db',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'data-guard'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

$DgmgrlBin     = if ($env:ODB_DGMGRL_BIN)     { $env:ODB_DGMGRL_BIN }     else { 'dgmgrl' }
$DgmgrlConnect = if ($env:ODB_DGMGRL_CONNECT) { $env:ODB_DGMGRL_CONNECT } else { '/' }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'Data Guard status report (read-only)'

function Invoke-DbReport {
    if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task 'dg-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
        return $script:EX_CONNECT
    }
    $rc = Connect-Db -Skill $Skill -Task 'dg-status' -Sql "@$SqlDir/dg_status.sql"
    if ($rc -ne $script:EX_OK) { return $script:EX_CONNECT }
    Write-LogEvent -Skill $Skill -Task 'dg-status' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ view = 'db' } -Msg 'in-DB Data Guard status reported'
    return $script:EX_OK
}

function Invoke-BrokerReport {
    if ($DgmgrlConnect -match '.+/.+@' -or $DgmgrlConnect -match '(?i)password=') {
        Write-LogEvent -Skill $Skill -Task 'dg-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext dgmgrl credential refused; use OS auth or a wallet alias'
        return $script:EX_SECRET
    }
    if (-not (Get-Command $DgmgrlBin -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('[info] dgmgrl not found on PATH; skipping broker view (broker may not be in use).')
        Write-LogEvent -Skill $Skill -Task 'dg-status' -Tier $Tier -DryRun $false -Outcome noop -Extra @{ view = 'broker' } -Msg 'dgmgrl not present; broker view skipped'
        return $script:EX_OK
    }
    $cmds = "SHOW CONFIGURATION;`nSHOW CONFIGURATION LAG;`n"
    $out  = $cmds | & $DgmgrlBin -silent $DgmgrlConnect 2>&1
    $rc   = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task 'dg-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; view = 'broker' } -Msg "dgmgrl SHOW CONFIGURATION returned $rc"
        return $script:EX_GENERAL
    }
    Write-LogEvent -Skill $Skill -Task 'dg-status' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ view = 'broker' } -Msg 'broker configuration reported'
    return $script:EX_OK
}

$rc = $script:EX_OK
switch ($Subcommand) {
    'db'     { $rc = Invoke-DbReport }
    'broker' { $rc = Invoke-BrokerReport }
    'all'    { $r1 = Invoke-DbReport; $r2 = Invoke-BrokerReport; $rc = if ($r1 -ne 0) { $r1 } else { $r2 } }
}
exit $rc
