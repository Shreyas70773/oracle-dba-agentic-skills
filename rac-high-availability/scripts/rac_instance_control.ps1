# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rac_instance_control.ps1 - Start / stop / check a single RAC database INSTANCE
# via Grid Infrastructure srvctl. Behaviour-equivalent to rac_instance_control.sh.
#
# Mechanism: "script" (host/OS). srvctl is a host binary and CANNOT run through the
# SQLcl MCP server (restrict level 4 = no host commands). Candidate to later front a
# guarded "oracle-dba-ops" MCP.
#
# Subcommands:
#   status   (T1) srvctl status database -d <db> ; read-only, runs now.
#   start    (T2) srvctl start instance -d <db> -i <inst>
#   stop     (T2) srvctl stop  instance -d <db> -i <inst> [-StopOpt <opt>]
#
# Idempotency: start when already running -> NOOP; stop when already down -> NOOP.
#
# Usage:
#   .\rac_instance_control.ps1 status -Db ORCLCDB
#   .\rac_instance_control.ps1 start  -Db ORCLCDB -Instance ORCLCDB1 --execute
#   .\rac_instance_control.ps1 stop   -Db ORCLCDB -Instance ORCLCDB1 -StopOpt immediate --execute
#
# Secrets: none on argv. srvctl uses OS / Grid-owner authentication.
# 19c & 23ai EE: srvctl instance syntax is identical.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Db,
    [string]$Instance,
    [string]$StopOpt = 'immediate',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'rac'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SrvctlBin = if ($env:ODB_SRVCTL_BIN) { $env:ODB_SRVCTL_BIN } else { 'srvctl' }

function Show-Usage {
    [Console]::Error.WriteLine(@"
Usage: rac_instance_control.ps1 <status|start|stop> -Db <db_unique_name> [-Instance <name>] [-StopOpt <opt>] [--dry-run|--execute]
  status   read-only cluster status (T1)
  start    start one instance (T2; --dry-run default, --execute to act)
  stop     stop  one instance (T2; --dry-run default, --execute to act)
  -Db        database unique name (srvctl -d)
  -Instance  instance name (srvctl -i), required for start/stop
  -StopOpt   normal|immediate|transactional|abort (default immediate)
             NOTE: 'abort' is a SHUTDOWN ABORT - it skips a clean shutdown and forces
             instance/crash recovery on the next start. Still reversible (start
             re-mounts/opens and recovers), but harder than 'immediate'; use deliberately.
"@)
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

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}$') }

if (-not $Db -or -not (Test-Ident $Db)) {
    [Console]::Error.WriteLine('ERROR: -Db <db_unique_name> is required and must be a valid identifier.')
    Write-LogEvent -Skill $Skill -Task "inst-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Db'
    exit $script:EX_USAGE
}

function Test-SrvctlPresent { return [bool](Get-Command $SrvctlBin -ErrorAction SilentlyContinue) }

# Is the named instance running? Parses `srvctl status database`.
function Test-InstanceRunning {
    $out = & $SrvctlBin status database -d $Db 2>&1 | Out-String
    return ($out -match "(?i)instance $([regex]::Escape($Instance)) is running")
}

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note "srvctl status database -d $Db (read-only)"
    if (-not (Test-SrvctlPresent)) {
        Write-LogEvent -Skill $Skill -Task 'inst-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "srvctl '$SrvctlBin' not found"
        exit $script:EX_CONNECT
    }
    $out = & $SrvctlBin status database -d $Db 2>&1
    $rc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task 'inst-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db } -Msg "srvctl status failed (rc=$rc)"
        exit $script:EX_GENERAL
    }
    Write-LogEvent -Skill $Skill -Task 'inst-status' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db } -Msg 'instance status reported'
    exit $script:EX_OK
}

# ============================ START / STOP (T2) ============================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Instance -or -not (Test-Ident $Instance)) {
    [Console]::Error.WriteLine("ERROR: -Instance <name> is required for '$Subcommand' and must be a valid identifier.")
    Write-LogEvent -Skill $Skill -Task "inst-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Instance'
    exit $script:EX_USAGE
}
if (-not (Test-SrvctlPresent)) {
    Write-LogEvent -Skill $Skill -Task "inst-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "srvctl '$SrvctlBin' not found"
    exit $script:EX_CONNECT
}

if ($Subcommand -eq 'start') {
    $Task = 'inst-start'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "srvctl start instance -d $Db -i $Instance ; --dry-run default, --execute to act"

    if (Test-InstanceRunning) {
        [Console]::Error.WriteLine("[noop] instance $Instance of $Db is already running.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ db = $Db; inst = $Instance } -Msg 'instance already running; nothing to do'
        exit $script:EX_OK
    }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin start instance -d $Db -i $Instance -----")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; inst = $Instance } -Msg 'dry-run preview; --execute to start instance'
        exit $script:EX_OK
    }

    $out = & $SrvctlBin start instance -d $Db -i $Instance 2>&1
    $rc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; inst = $Instance } -Msg "srvctl start instance failed (rc=$rc)"
        exit $script:EX_GENERAL
    }

    $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "instance $Instance running" -ScriptBlock {
        if (-not (Test-InstanceRunning)) { throw 'instance not running after start' }
    }
    if ($pc -ne $script:EX_OK) { exit $pc }
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'instance_started' -Value '1'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; inst = $Instance } -Msg "instance started; reversible via 'stop'"
    exit $script:EX_OK
}

if ($Subcommand -eq 'stop') {
    $Task = 'inst-stop'
    if ($StopOpt -notin @('normal','immediate','transactional','abort')) {
        [Console]::Error.WriteLine("ERROR: -StopOpt '$StopOpt' invalid (normal|immediate|transactional|abort).")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid stop option'
        exit $script:EX_USAGE
    }
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "srvctl stop instance -d $Db -i $Instance -o $StopOpt ; --dry-run default, --execute to act"
    if ($StopOpt -eq 'abort') {
        [Console]::Error.WriteLine('WARNING: -StopOpt abort is a SHUTDOWN ABORT: no clean shutdown; the instance will undergo')
        [Console]::Error.WriteLine("         crash/instance recovery on the next start. Reversible, but harder than 'immediate'.")
    }

    if (-not (Test-InstanceRunning)) {
        [Console]::Error.WriteLine("[noop] instance $Instance of $Db is already stopped.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ db = $Db; inst = $Instance } -Msg 'instance already down; nothing to do'
        exit $script:EX_OK
    }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin stop instance -d $Db -i $Instance -o $StopOpt -----")
        [Console]::Error.WriteLine("(reversible: restart with: rac_instance_control.ps1 start -Db $Db -Instance $Instance --execute)")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; inst = $Instance; stopopt = $StopOpt } -Msg 'dry-run preview; --execute to stop instance'
        exit $script:EX_OK
    }

    $out = & $SrvctlBin stop instance -d $Db -i $Instance -o $StopOpt 2>&1
    $rc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; inst = $Instance } -Msg "srvctl stop instance failed (rc=$rc)"
        exit $script:EX_GENERAL
    }

    $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "instance $Instance stopped" -ScriptBlock {
        if (Test-InstanceRunning) { throw 'instance still running after stop' }
    }
    if ($pc -ne $script:EX_OK) { exit $pc }
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'instance_stopped' -Value '1'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; inst = $Instance; stopopt = $StopOpt } -Msg "instance stopped; reversible via 'start'"
    exit $script:EX_OK
}
