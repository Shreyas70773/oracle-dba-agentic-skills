# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; start/stop/modify=T2 (--dry-run default ; --execute to act)
#
# vip_scan_config.ps1 - Inspect and operate node VIPs and the SCAN / SCAN listeners
# via Grid Infrastructure srvctl. Behaviour-equivalent to vip_scan_config.sh.
# Automation is intentionally PARTIAL: reversible runtime ops are T2 here;
# STRUCTURAL ops (add a new node VIP, change the SCAN name/VIP set) are T3 ->
# references/runbooks.md#vip-scan-structural.
#
# Mechanism: "script" (host/OS). srvctl is a host binary -> CANNOT run through the
# SQLcl MCP server (restrict level 4). Candidate for a future guarded "oracle-dba-ops" MCP.
#
# Subcommands:
#   status                         (T1) node VIPs, SCAN config, SCAN listeners. Read-only.
#   vip-stop   -Node <node>        (T2) stop the node VIP
#   vip-start  -Node <node>        (T2) start the node VIP
#   scan-stop                      (T2) stop all SCAN listeners + SCAN
#   scan-start                     (T2) start SCAN + SCAN listeners
#   scan-modify-port -Port <port>  (T2) change SCAN listener port (reversible)
#
# Usage:
#   .\vip_scan_config.ps1 status
#   .\vip_scan_config.ps1 vip-stop  -Node racnode1 --execute
#   .\vip_scan_config.ps1 scan-modify-port -Port 1521 --execute
#
# Secrets: none. srvctl uses OS/Grid-owner auth. 19c & 23ai EE: syntax identical.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Node,
    [int]$Port,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'rac'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SrvctlBin = if ($env:ODB_SRVCTL_BIN) { $env:ODB_SRVCTL_BIN } else { 'srvctl' }
$Runbook = '.claude/skills/oracle-dba/rac-high-availability/references/runbooks.md#vip-scan-structural'

function Show-Usage {
    [Console]::Error.WriteLine(@"
Usage: vip_scan_config.ps1 <status|vip-stop|vip-start|scan-stop|scan-start|scan-modify-port> [opts] [--dry-run|--execute]
  status                       read-only: node VIPs, SCAN config, SCAN listeners (T1)
  vip-stop   -Node <node>      stop a node VIP (T2)
  vip-start  -Node <node>      start a node VIP (T2)
  scan-stop                    stop all SCAN listeners + SCAN (T2)
  scan-start                   start SCAN + SCAN listeners (T2)
  scan-modify-port -Port <p>   change SCAN listener port (T2; reversible)
NOTE: adding a NEW node VIP or changing the SCAN NAME/VIP set is STRUCTURAL (T3) -> see
      $Runbook
"@)
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('status','vip-stop','vip-start','scan-stop','scan-start','scan-modify-port')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand'.")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Node { param([string]$V) return ($V -match '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$') }
function Test-Port { param([int]$P) return ($P -ge 1 -and $P -le 65535) }

function Test-SrvctlPresent { return [bool](Get-Command $SrvctlBin -ErrorAction SilentlyContinue) }
if (-not (Test-SrvctlPresent)) {
    Write-LogEvent -Skill $Skill -Task "vipscan-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "srvctl '$SrvctlBin' not found"
    exit $script:EX_CONNECT
}

function Test-VipRunning {
    $out = & $SrvctlBin status vip -n $Node 2>&1 | Out-String
    return ($out -match '(?i)is running')
}
function Test-ScanRunning {
    # Match ONLY the running state (NOT 'is enabled'): an enabled-but-stopped SCAN
    # must not count as running, or scan-start would false-noop and its postcheck
    # would falsely pass. Behaviour-equivalent to vip_scan_config.sh scan_running().
    $out = & $SrvctlBin status scan 2>&1 | Out-String
    return ($out -match '(?i)is running')
}
function Get-CurrentScanPort {
    $out = & $SrvctlBin config scan_listener 2>&1 | Out-String
    $m = [regex]::Match($out, 'TCP:(\d+)')
    if ($m.Success) { return [int]$m.Groups[1].Value } else { return $null }
}

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'node VIPs + SCAN config/listeners (read-only)'
    foreach ($cmd in @(@('config','scan'), @('status','scan'), @('config','scan_listener'), @('status','scan_listener'))) {
        [Console]::Error.WriteLine("----- srvctl $($cmd -join ' ') -----")
        (& $SrvctlBin @cmd 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    }
    if ($Node -and (Test-Node $Node)) {
        [Console]::Error.WriteLine("----- srvctl config vip -n $Node -----")
        (& $SrvctlBin config vip -n $Node 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        [Console]::Error.WriteLine("----- srvctl status vip -n $Node -----")
        (& $SrvctlBin status vip -n $Node 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    }
    Write-LogEvent -Skill $Skill -Task 'vipscan-status' -Tier $Tier -DryRun $false -Outcome ok -Msg 'VIP/SCAN status reported'
    exit $script:EX_OK
}

# ============================ T2 actions ===================================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

switch ($Subcommand) {
    { $_ -in @('vip-stop','vip-start') } {
        if (-not $Node -or -not (Test-Node $Node)) {
            [Console]::Error.WriteLine('ERROR: -Node <node> required and must be valid.')
            Write-LogEvent -Skill $Skill -Task "vipscan-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Node'
            exit $script:EX_USAGE
        }
    }
    'scan-modify-port' {
        if (-not (Test-Port $Port)) {
            [Console]::Error.WriteLine('ERROR: -Port <port> required (1-65535).')
            Write-LogEvent -Skill $Skill -Task "vipscan-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Port'
            exit $script:EX_USAGE
        }
    }
}

switch ($Subcommand) {
    'vip-stop' {
        $Task = 'vip-stop'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "srvctl stop vip -n $Node ; --dry-run default, --execute (undo: vip-start)"
        if (-not (Test-VipRunning)) {
            [Console]::Error.WriteLine("[noop] VIP on $Node already stopped.")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ node = $Node } -Msg 'VIP already down; nothing to do'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin stop vip -n $Node -----")
            [Console]::Error.WriteLine("(reversible: vip_scan_config.ps1 vip-start -Node $Node --execute)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ node = $Node } -Msg 'dry-run preview; --execute to stop VIP'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin stop vip -n $Node 2>&1; $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; node = $Node } -Msg "srvctl stop vip failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "VIP on $Node stopped" -ScriptBlock { if (Test-VipRunning) { throw 'vip still running' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ node = $Node } -Msg 'VIP stopped; undo via vip-start'
        exit $script:EX_OK
    }

    'vip-start' {
        $Task = 'vip-start'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "srvctl start vip -n $Node ; --dry-run default, --execute (undo: vip-stop)"
        if (Test-VipRunning) {
            [Console]::Error.WriteLine("[noop] VIP on $Node already running.")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ node = $Node } -Msg 'VIP already up; nothing to do'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin start vip -n $Node -----")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ node = $Node } -Msg 'dry-run preview; --execute to start VIP'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin start vip -n $Node 2>&1; $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; node = $Node } -Msg "srvctl start vip failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "VIP on $Node running" -ScriptBlock { if (-not (Test-VipRunning)) { throw 'vip not running' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ node = $Node } -Msg 'VIP started; undo via vip-stop'
        exit $script:EX_OK
    }

    'scan-stop' {
        $Task = 'scan-stop'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl stop scan_listener + stop scan ; --dry-run default, --execute (undo: scan-start)'
        if (-not (Test-ScanRunning)) {
            [Console]::Error.WriteLine('[noop] SCAN already stopped.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'SCAN already down; nothing to do'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin stop scan_listener ; $SrvctlBin stop scan -----")
            [Console]::Error.WriteLine('(reversible: vip_scan_config.ps1 scan-start --execute)')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run preview; --execute to stop SCAN'
            exit $script:EX_OK
        }
        # Capture EACH command's exit code explicitly so a failed 'stop scan_listener'
        # is not masked by a succeeding 'stop scan' (behaviour-equivalent to vip_scan_config.sh).
        $slOut = & $SrvctlBin stop scan_listener 2>&1; $slRc = $LASTEXITCODE
        ($slOut | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $out = & $SrvctlBin stop scan 2>&1; $sRc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $rc = if ($slRc -ne 0) { $slRc } else { $sRc }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; scan_listener_rc = $slRc; scan_rc = $sRc } -Msg "srvctl stop scan failed (rc=$rc)"; exit $script:EX_GENERAL }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'SCAN stopped; undo via scan-start'
        exit $script:EX_OK
    }

    'scan-start' {
        $Task = 'scan-start'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl start scan + start scan_listener ; --dry-run default, --execute (undo: scan-stop)'
        if (Test-ScanRunning) {
            [Console]::Error.WriteLine('[noop] SCAN already running.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'SCAN already up; nothing to do'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin start scan ; $SrvctlBin start scan_listener -----")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run preview; --execute to start SCAN'
            exit $script:EX_OK
        }
        # Capture EACH command's exit code explicitly so a failed 'start scan' is not
        # masked by a succeeding 'start scan_listener' (behaviour-equivalent to vip_scan_config.sh).
        $sOut = & $SrvctlBin start scan 2>&1; $sRc = $LASTEXITCODE
        ($sOut | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $out = & $SrvctlBin start scan_listener 2>&1; $slRc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $rc = if ($sRc -ne 0) { $sRc } else { $slRc }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; scan_rc = $sRc; scan_listener_rc = $slRc } -Msg "srvctl start scan failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'SCAN running' -ScriptBlock { if (-not (Test-ScanRunning)) { throw 'scan not running' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'SCAN started; undo via scan-stop'
        exit $script:EX_OK
    }

    'scan-modify-port' {
        $Task = 'scan-modify-port'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "srvctl modify scan_listener -p $Port ; --dry-run default, --execute (undo: set old port)"
        $cur = Get-CurrentScanPort
        if ($null -ne $cur -and $cur -eq $Port) {
            [Console]::Error.WriteLine("[noop] SCAN listener already on port $Port.")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ port = $Port } -Msg 'SCAN port already set; nothing to do'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin modify scan_listener -p TCP:$Port ; (then restart scan_listener) -----")
            $curTxt = if ($null -ne $cur) { $cur } else { 'unknown' }
            [Console]::Error.WriteLine("(current port: $curTxt; reversible: re-run with -Port $curTxt)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ port = $Port; old_port = $curTxt } -Msg 'dry-run preview; --execute to change SCAN port'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin modify scan_listener -p "TCP:$Port" 2>&1; $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -eq 0) {
            (& $SrvctlBin stop scan_listener 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
            $out = & $SrvctlBin start scan_listener 2>&1; $rc = $LASTEXITCODE
            ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; port = $Port } -Msg "srvctl modify scan_listener failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "SCAN listener on port $Port" -ScriptBlock { if ((Get-CurrentScanPort) -ne $Port) { throw 'port not applied' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        $curTxt = if ($null -ne $cur) { $cur } else { 'unknown' }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ port = $Port; old_port = $curTxt } -Msg 'SCAN port changed; undo by re-running with old port'
        exit $script:EX_OK
    }
}
