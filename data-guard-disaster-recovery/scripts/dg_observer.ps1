# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; start/stop=T2 (--dry-run default ; --execute to act)
#
# Data Guard Fast-Start Failover (FSFO) OBSERVER setup & management for
# Oracle 19c & 23ai, EE, Data Guard. Behaviour-equivalent to dg_observer.sh.
#
# The observer only WATCHES; starting/stopping it changes nothing in the databases,
# so observer start/stop is T2 (reversible).
#
# Scope boundary (T3 -> references/runbooks.md, refused here):
#   ENABLE FAST_START FAILOVER (#fsfo-enable), manual FAILOVER (#failover),
#   SWITCHOVER (#switchover). This script does NOT enable FSFO.
#
# HOST/OS operation: dgmgrl observer is an OS process; cannot go through SQLcl MCP.
# AUTH: dgmgrl /@<wallet_alias> only. No plaintext.
#
# Subcommands:
#   status                               (T1) SHOW FAST_START FAILOVER + SHOW OBSERVER.
#   start -ConfigFile PATH [-Name N]     (T2) START OBSERVER (background). Idempotent. --dry-run default.
#   stop  [-Name N]                      (T2) STOP OBSERVER. Idempotent.
#
# Usage:
#   .\dg_observer.ps1 status
#   .\dg_observer.ps1 start -ConfigFile C:/oracle/observer/fsfo.dat [-Name OBS1] [--execute]
#   .\dg_observer.ps1 stop  [-Name OBS1] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$ConfigFile,
    [string]$Name,
    [string]$ConnectAlias = 'dba_ai_conn',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'data-guard'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$DgmgrlBin = if ($env:ODB_DGMGRL_BIN) { $env:ODB_DGMGRL_BIN } else { 'dgmgrl' }
$ObsLogDir = if ($env:ODB_OBSERVER_LOG_DIR) { $env:ODB_OBSERVER_LOG_DIR } else { 'C:/ProgramData/oracle-dba/logs/data-guard' }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('status','start','stop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected status|start|stop).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# Reject any unknown remaining argument (parity with the .sh unknown-argument guard).
foreach ($a in $Rest) {
    if ($a -ne '--execute' -and $a -ne '--dry-run') {
        [Console]::Error.WriteLine("ERROR: unknown argument '$a'")
        Show-Usage
        exit $script:EX_USAGE
    }
}

if ($ConnectAlias -match '.+/.+@' -or $ConnectAlias -match '(?i)password=') {
    [Console]::Error.WriteLine("ERROR: -ConnectAlias must be a wallet TNS alias, never user/pass.")
    Write-LogEvent -Skill $Skill -Task "observer-$Subcommand" -Tier T2 -DryRun $true -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext alias rejected'
    exit $script:EX_SECRET
}
if ($Name -and $Name -notmatch '^[A-Za-z][A-Za-z0-9_]{0,29}$') {
    [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid observer name.")
    Write-LogEvent -Skill $Skill -Task "observer-$Subcommand" -Tier T2 -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad observer name'
    exit $script:EX_USAGE
}

function Invoke-Dgmgrl {
    param([string]$Commands)
    $out = $Commands | & $DgmgrlBin -silent "/@$ConnectAlias" 2>&1
    $script:DgRc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact
}

function Assert-Dgmgrl {
    param([string]$Tier = 'T2')
    if (-not (Get-Command $DgmgrlBin -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine("ERROR: dgmgrl binary '$DgmgrlBin' not found on PATH.")
        Write-LogEvent -Skill $Skill -Task "observer-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'dgmgrl not found'
        exit $script:EX_CONNECT
    }
}

function Test-ObserverRunning {
    $proc = Get-CimInstance Win32_Process -Filter "Name = 'dgmgrl.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match '(?i)START OBSERVER' }
    if ($proc) { return $true }
    $out = (Invoke-Dgmgrl -Commands "SHOW OBSERVER;" | Out-String)
    return ($out -match '(?i)Observer .*Started|Observer.*Name')
}

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'show FSFO + observer status (read-only)'
    Assert-Dgmgrl -Tier $Tier
    Invoke-Dgmgrl -Commands "SHOW FAST_START FAILOVER;`nSHOW OBSERVER;"
    if ($script:DgRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task 'observer-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'dgmgrl observer status failed'
        exit $script:EX_CONNECT
    }
    Write-LogEvent -Skill $Skill -Task 'observer-status' -Tier $Tier -DryRun $false -Outcome ok -Msg 'observer/FSFO status reported'
    exit $script:EX_OK
}

# ============================ START / STOP (T2) ============================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Assert-Dgmgrl -Tier $Tier

if ($Subcommand -eq 'start') {
    $Task = 'observer-start'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'START observer (monitoring only; no DB change) ; --dry-run default ; --execute to act'

    if (-not $ConfigFile) {
        [Console]::Error.WriteLine("ERROR: start requires -ConfigFile PATH (observer config/logfile location).")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -ConfigFile'
        exit $script:EX_USAGE
    }
    if ($ConfigFile -match '.+/.+@' -or $ConfigFile -match '(?i)password=') {
        [Console]::Error.WriteLine("ERROR: -ConfigFile looks like it contains a credential.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext config-file rejected'
        exit $script:EX_SECRET
    }

    if (Test-ObserverRunning) {
        [Console]::Error.WriteLine('[noop] an observer is already running on this host (nothing to start).')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'observer already running; idempotent no-op'
        exit $script:EX_OK
    }

    if (-not (Test-Path $ObsLogDir)) { New-Item -ItemType Directory -Force -Path $ObsLogDir | Out-Null }
    $nameClause = if ($Name) { " $Name" } else { '' }
    $startCmd = "START OBSERVER$nameClause FILE IS '$ConfigFile' LOGFILE IS '$ObsLogDir/observer.log';"

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would launch observer (background) via dgmgrl /@$ConnectAlias -----")
        [Console]::Error.WriteLine($startCmd)
        [Console]::Error.WriteLine('(observer only WATCHES; it can initiate failover ONLY if FSFO is already ENABLED - that enable is T3/runbook)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ config = $ConfigFile; name = ($(if ($Name) { $Name } else { 'default' })) } -Msg 'dry-run preview; --execute to start observer'
        exit $script:EX_OK
    }

    $proc = Start-Process -FilePath $DgmgrlBin `
        -ArgumentList @('-silent', "/@$ConnectAlias", $startCmd) `
        -RedirectStandardOutput "$ObsLogDir/observer.out" `
        -RedirectStandardError  "$ObsLogDir/observer.err" `
        -PassThru -WindowStyle Hidden
    Start-Sleep -Seconds 2

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'observer process running' -ScriptBlock {
        if (-not (Test-ObserverRunning)) { throw 'observer not running after start' }
    }
    if ($rc -ne $script:EX_OK) {
        [Console]::Error.WriteLine("ERROR: observer did not come up; see $ObsLogDir/observer.out / .err")
        exit $script:EX_POSTCHECK
    }
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'observer_pid' -Value "$($proc.Id)"
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ config = $ConfigFile; name = ($(if ($Name) { $Name } else { 'default' })); pid = $proc.Id } -Msg 'observer started'
    exit $script:EX_OK
}

if ($Subcommand -eq 'stop') {
    $Task = 'observer-stop'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'STOP observer (monitoring only; no DB change) ; --dry-run default ; --execute to act'

    if (-not (Test-ObserverRunning)) {
        [Console]::Error.WriteLine('[noop] no observer running on this host (nothing to stop).')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'no observer running; idempotent no-op'
        exit $script:EX_OK
    }

    $nameClause = if ($Name) { " $Name" } else { '' }
    $stopCmd = "STOP OBSERVER$nameClause;"

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run via dgmgrl /@$ConnectAlias -----")
        [Console]::Error.WriteLine($stopCmd)
        [Console]::Error.WriteLine('(reversible: stopping the observer pauses FSFO monitoring; restart with start)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = ($(if ($Name) { $Name } else { 'default' })) } -Msg 'dry-run preview; --execute to stop observer'
        exit $script:EX_OK
    }

    Invoke-Dgmgrl -Commands $stopCmd
    if ($script:DgRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = ($(if ($Name) { $Name } else { 'default' })) } -Msg 'STOP OBSERVER failed'
        exit $script:EX_GENERAL
    }
    Start-Sleep -Seconds 2

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'observer process stopped' -ScriptBlock {
        if (Test-ObserverRunning) { throw 'observer still running after stop' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = ($(if ($Name) { $Name } else { 'default' })) } -Msg 'observer stopped'
    exit $script:EX_OK
}
