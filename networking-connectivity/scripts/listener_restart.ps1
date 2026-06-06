# TIER: T2 | REVERSIBLE | restart/start/reload a listener ; --dry-run default ; --execute to act
#
# Listener lifecycle management for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to listener_restart.sh. Host operation (cannot go through SQLcl
# MCP, restrict level 4 = no host commands) -> mechanism "script".
#
# Why T2 (reversible): a restart briefly interrupts NEW inbound connections (established
# sessions survive) and is recoverable by starting again -> reversible/low-blast-radius,
# not destructive. Not T1 because it mutates a running service.
#
# Subcommands (default: restart):
#   status   (T1) lsnrctl/srvctl status ; read-only ; runs immediately
#   reload   (T2) lsnrctl reload ; re-reads listener.ora without dropping the endpoint
#   start    (T2) start if down (idempotent: already up -> noop)
#   stop     (T2) stop the listener (drops the inbound endpoint)
#   restart  (T2) stop (if up) then start ; idempotent end-state = running
#
# RAC/Grid: set -Srvctl (or $env:ODB_USE_SRVCTL=1) so CRS does not fight you.
# Secrets: none (lsnrctl/srvctl use OS auth). NEVER pass credentials.
#
# Usage:
#   .\listener_restart.ps1 status  -Listener LISTENER
#   .\listener_restart.ps1 reload  -Listener LISTENER --execute
#   .\listener_restart.ps1 restart -Listener LISTENER --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand = 'restart',
    [string]$Listener,
    [switch]$Srvctl,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'networking'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 40 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Subcommand -notin @('status','reload','start','stop','restart')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (status|reload|start|stop|restart).")
    Show-Usage; exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--srvctl')  { $Srvctl  = $true }

if (-not $Listener) { $Listener = if ($env:ODB_LISTENER) { $env:ODB_LISTENER } else { 'LISTENER' } }
if (-not $Srvctl -and $env:ODB_USE_SRVCTL -eq '1') { $Srvctl = $true }

if ($Listener -notmatch '^[A-Za-z][A-Za-z0-9_]{0,62}$') {
    [Console]::Error.WriteLine("ERROR: -Listener '$Listener' is not a valid listener name.")
    Write-LogEvent -Skill $Skill -Task "lsnr-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid listener name'
    exit $script:EX_USAGE
}

$CtlBin = if ($Srvctl) { 'srvctl' } else { 'lsnrctl' }
if (-not (Get-Command $CtlBin -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine("ERROR: '$CtlBin' not found on PATH (set ORACLE_HOME\bin).")
    Write-LogEvent -Skill $Skill -Task "lsnr-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; tool = $CtlBin } -Msg 'control tool not found'
    exit $script:EX_GENERAL
}

function Test-Up {
    if ($Srvctl) {
        $out = & srvctl status listener -l $Listener 2>&1 | Out-String
        return ($out -match '(?i)is running')
    } else {
        & lsnrctl status $Listener *> $null
        return ($LASTEXITCODE -eq 0)
    }
}
function Invoke-Status { if ($Srvctl) { & srvctl status listener -l $Listener } else { & lsnrctl status $Listener } }
function Invoke-Start  { if ($Srvctl) { & srvctl start  listener -l $Listener } else { & lsnrctl start  $Listener } }
function Invoke-Stop   { if ($Srvctl) { & srvctl stop   listener -l $Listener } else { & lsnrctl stop   $Listener } }
function Invoke-Reload { & lsnrctl reload $Listener }

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'lsnrctl/srvctl status (read-only)'
    try { Invoke-Status } catch { }
    Write-LogEvent -Skill $Skill -Task 'lsnr-status' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ listener = $Listener; tool = $CtlBin } -Msg 'listener status reported'
    exit $script:EX_OK
}

# ============================ T2 ACTIONS ===================================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
$Task = "lsnr-$Subcommand"
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "listener $Subcommand via $CtlBin ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    switch ($Subcommand) {
        'reload'  { [Console]::Error.WriteLine("----- [dry-run] would run: $CtlBin reload $Listener -----") }
        'start'   { [Console]::Error.WriteLine("----- [dry-run] would run: $CtlBin start  $Listener (noop if already up) -----") }
        'stop'    { [Console]::Error.WriteLine("----- [dry-run] would run: $CtlBin stop   $Listener -----") }
        'restart' { [Console]::Error.WriteLine("----- [dry-run] would run: $CtlBin stop $Listener (if up) then start $Listener -----") }
    }
    if (Test-Up) { [Console]::Error.WriteLine("(current state: listener '$Listener' is UP)") }
    else         { [Console]::Error.WriteLine("(current state: listener '$Listener' is DOWN)") }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ listener = $Listener; tool = $CtlBin } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

switch ($Subcommand) {
    'reload' {
        if (-not (Test-Up)) { [Console]::Error.WriteLine("Listener '$Listener' is down; starting it instead of reload."); Invoke-Start }
        else { Invoke-Reload }
    }
    'start' {
        if (Test-Up) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ listener = $Listener } -Msg 'already up; nothing to start'
            [Console]::Error.WriteLine("Listener '$Listener' already running (noop)."); exit $script:EX_OK
        }
        Invoke-Start
    }
    'stop' {
        if (-not (Test-Up)) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ listener = $Listener } -Msg 'already down; nothing to stop'
            [Console]::Error.WriteLine("Listener '$Listener' already stopped (noop)."); exit $script:EX_OK
        }
        Invoke-Stop
    }
    'restart' {
        if (Test-Up) { Invoke-Stop } else { [Console]::Error.WriteLine("Listener '$Listener' was already down before restart.") }
        Invoke-Start
    }
}

if ($Subcommand -eq 'stop') {
    if (Test-Up) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; listener = $Listener } -Msg 'listener still up after stop'
        exit $script:EX_POSTCHECK
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ listener = $Listener } -Msg 'listener stopped'
    exit $script:EX_OK
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "listener $Listener is up" -ScriptBlock {
    if (-not (Test-Up)) { throw "listener $Listener not up after $Subcommand" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key listener_up -Value 1
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ listener = $Listener; tool = $CtlBin } -Msg "listener $Subcommand complete; endpoint up"
exit $script:EX_OK
