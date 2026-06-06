# TIER: T2 | REVERSIBLE | start/stop GoldenGate processes ; --dry-run default ; --execute to act
#
# Start / stop / restart GoldenGate Extract / Replicat / Distribution-path processes for
# OGG 19c & 21c+ (Classic ggsci OR Microservices adminclient), against Oracle DB 19c &
# 23ai, EE, single_instance / Data Guard. Behaviour-equivalent to process_control.sh.
#
# Why T2 (reversible): START and STOP are inverses; neither drops the process definition
# nor the trail. Gated by dry-run default + explicit --execute, with precheck + postcheck.
#   KILL / DELETE / UNREGISTER / CLEANUP are NOT supported here (T3 -> runbooks.md#gg-install).
#
# Idempotency: if the named target is already in the requested state it is a clean no-op.
#
# Credentials: ggsci/adminclient authenticate via the GG credential store
# (USERIDALIAS / wallet); NEVER a password on the CLI. No SYSDBA. No plaintext.
#
# Usage:
#   .\process_control.ps1 start   -Group EXT1 [-GgHome DIR] [-Mode classic|micro] [--execute]
#   .\process_control.ps1 stop    -Group REP1 [--execute]
#   .\process_control.ps1 restart -Group EXT1 [--execute]
#   .\process_control.ps1 start   -AllExtracts  [--execute]
#   .\process_control.ps1 stop    -AllReplicats [--execute]
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Group,
    [switch]$AllExtracts,
    [switch]$AllReplicats,
    [string]$GgHome,
    [ValidateSet('classic','micro','auto')][string]$Mode = 'auto',
    [string]$Deployment,
    [switch]$ForceStop,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('start','stop','restart')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected start|stop|restart).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Task = "proc-$Subcommand"
if (-not $GgHome) { if ($env:OGG_HOME) { $GgHome = $env:OGG_HOME } elseif ($env:GG_HOME) { $GgHome = $env:GG_HOME } }

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# ---- validate target selection ----
$allKind = ''
if ($AllExtracts)  { $allKind = 'extracts' }
if ($AllReplicats) { $allKind = 'replicats' }

if (-not $Group -and -not $allKind) {
    [Console]::Error.WriteLine('ERROR: specify -Group NAME or -AllExtracts / -AllReplicats.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'no target selected'
    exit $script:EX_USAGE
}
if ($Group -and $allKind) {
    [Console]::Error.WriteLine('ERROR: -Group and -All* are mutually exclusive.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'conflicting target selection'
    exit $script:EX_USAGE
}
if ($Group -and ($Group -notmatch '^[A-Za-z][A-Za-z0-9_]{0,30}$')) {
    [Console]::Error.WriteLine("ERROR: -Group '$Group' is not a valid GoldenGate group name.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid group name'
    exit $script:EX_USAGE
}
try { Assert-NoPlaintextSecret -Args @($GgHome, $Deployment, $Group) }
catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in args'
    exit $script:EX_SECRET
}

# Build the OGG target token + label.
if ($Group)                  { $target = $Group;       $label = $Group }
elseif ($allKind -eq 'extracts')  { $target = 'EXTRACT *';  $label = 'all-extracts' }
else                              { $target = 'REPLICAT *'; $label = 'all-replicats' }

# ---- locate the GoldenGate CLI ----
$ggCli = $null; $ggKind = $null
function Find-GgCli {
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

function Invoke-GgCmds {
    param([string]$Body)
    if ($ggKind -eq 'classic') {
        Push-Location (Split-Path -Parent $ggCli)
        try { "$Body`nEXIT" | & $ggCli 2>&1 | Invoke-OdbRedact }
        finally { Pop-Location }
    }
    else {
        $connect = 'CONNECT https://localhost AS ggadmin'
        if ($Deployment) { $connect += " DEPLOYMENT $Deployment" }
        "$connect`n$Body`nEXIT" | & $ggCli 2>&1 | Invoke-OdbRedact
    }
}

function Get-GgCommandFor {
    param([string]$Verb)   # START | STOP
    $sel = $target
    if ($Verb -eq 'STOP' -and $ForceStop -and $Group) { return "STOP $sel !" }
    return "$Verb $sel"
}

function Get-GgInfo { Invoke-GgCmds -Body "INFO $target" | Out-String }

if (-not (Find-GgCli)) {
    [Console]::Error.WriteLine('ERROR: could not locate ggsci/adminclient (set -GgHome or $OGG_HOME).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'GoldenGate CLI not found'
    exit $script:EX_CONNECT
}
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "$Subcommand $label ; --dry-run default ; --execute to act"

switch ($Subcommand) {
    'start'   { $verbs = @('START') }
    'stop'    { $verbs = @('STOP') }
    'restart' { $verbs = @('STOP','START') }
}

# ---- idempotency (named group only) ----
function Test-AlreadyInState {
    param([string]$Want)   # RUNNING | STOPPED
    if (-not $Group) { return $false }
    $info = ''
    try { $info = Get-GgInfo } catch { return $false }
    switch ($Want) {
        'RUNNING' { return ($info -match '(?i)RUNNING') }
        'STOPPED' { return (($info -match '(?i)(STOPPED|ABENDED)') -and ($info -notmatch '(?i)RUNNING')) }
    }
    return $false
}

if ($Subcommand -eq 'start' -and (Test-AlreadyInState 'RUNNING')) {
    [Console]::Error.WriteLine("[noop] $label already RUNNING; nothing to do.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ target = $label } -Msg 'already running; idempotent no-op'
    exit $script:EX_OK
}
if ($Subcommand -eq 'stop' -and (Test-AlreadyInState 'STOPPED')) {
    [Console]::Error.WriteLine("[noop] $label already STOPPED; nothing to do.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ target = $label } -Msg 'already stopped; idempotent no-op'
    exit $script:EX_OK
}

# ---- DRY-RUN preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] GoldenGate commands that WOULD run ($ggKind) -----")
    foreach ($v in $verbs) { [Console]::Error.WriteLine((Get-GgCommandFor -Verb $v)) }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ target = $label; verbs = ($verbs -join ',') } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# ---- EXECUTE ----
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'GoldenGate CLI/Manager reachable' -ScriptBlock {
    $out = (Invoke-GgCmds -Body 'INFO MANAGER' | Out-String)
    if ($out -notmatch '(?i)(Manager|RUNNING|MANAGER)') { throw 'Manager not reachable' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

foreach ($v in $verbs) {
    $cmd = Get-GgCommandFor -Verb $v
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $label } -Msg "issuing: $cmd"
    try { Invoke-GgCmds -Body $cmd | Out-Null }
    catch {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; target = $label } -Msg "command failed: $cmd"
        exit $script:EX_GENERAL
    }
}

# ---- Postcheck (named group only) ----
if ($Group) {
    if ($Subcommand -in @('start','restart')) {
        $desc = "$Group RUNNING"
        $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description $desc -ScriptBlock {
            if ((Get-GgInfo) -notmatch '(?i)RUNNING') { throw 'not RUNNING after start' }
        }
    }
    else {
        $desc = "$Group STOPPED"
        $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description $desc -ScriptBlock {
            if ((Get-GgInfo) -notmatch '(?i)(STOPPED|ABENDED)') { throw 'not STOPPED after stop' }
        }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $label; verbs = ($verbs -join ',') } -Msg "GoldenGate $Subcommand completed"
exit $script:EX_OK
