# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rac_service.ps1 - Create and manage cluster-managed database SERVICES via Grid
# Infrastructure srvctl. Behaviour-equivalent to rac_service.sh.
#
# Mechanism: "script" (host/OS). srvctl is a host binary -> CANNOT run through the
# SQLcl MCP server (restrict level 4). Candidate for a future guarded
# "oracle-dba-ops" MCP. In-DB attribute TUNING (CLB/RLB/FAN) is separate:
# see lb_config.ps1 and sql/service_set_lb_attrs.sql.
#
# Subcommands (all -Db <db_unique_name> -Service <service_name>):
#   status   (T1) srvctl status/config service ; read-only.
#   add      (T2) define a new service. Idempotent: exists -> NOOP.
#   start    (T2) idempotent (running -> NOOP).
#   stop     (T2) idempotent (stopped -> NOOP).
#   modify   (T2) change preferred/available instances / cardinality.
#   remove   (T2) needs -ConfirmRemove on --execute. Idempotent: absent -> NOOP.
#   relocate (T2) move from one instance to another.
#
# Usage examples:
#   .\rac_service.ps1 status -Db ORCLCDB -Service OLTP_SVC
#   .\rac_service.ps1 add    -Db ORCLCDB -Service OLTP_SVC -Preferred "ORCLCDB1" -Available "ORCLCDB2" --execute
#   .\rac_service.ps1 relocate -Db ORCLCDB -Service OLTP_SVC -Old ORCLCDB1 -New ORCLCDB2 --execute
#   .\rac_service.ps1 remove -Db ORCLCDB -Service OLTP_SVC -ConfirmRemove --execute
#
# Secrets: none. srvctl uses OS/Grid-owner auth. 19c & 23ai EE: srvctl service syntax identical.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Db,
    [string]$Service,
    [string]$Preferred,
    [string]$Available,
    [string]$Cardinality,
    [string]$Old,
    [string]$New,
    [switch]$ConfirmRemove,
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
Usage: rac_service.ps1 <status|add|start|stop|modify|remove|relocate> -Db <db> -Service <service> [opts] [--dry-run|--execute]
  -Preferred "I1,I2"  preferred instances (add/modify)
  -Available "I3"     available/failover instances (add/modify)
  -Cardinality U|S    UNIFORM|SINGLETON for policy-managed (optional)
  -Old I -New I       source/target instance for relocate
  -ConfirmRemove      extra confirmation required for 'remove' under --execute
"@)
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('status','add','start','stop','modify','remove','relocate')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand'.")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--confirm-remove') { $ConfirmRemove = $true }

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}$') }
function Test-InstList { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}(,[A-Za-z][A-Za-z0-9_$#.-]{0,63})*$') }

if (-not $Db -or -not (Test-Ident $Db)) {
    [Console]::Error.WriteLine('ERROR: -Db <db_unique_name> required and must be valid.')
    Write-LogEvent -Skill $Skill -Task "svc-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Db'
    exit $script:EX_USAGE
}
if (-not $Service -or -not (Test-Ident $Service)) {
    [Console]::Error.WriteLine('ERROR: -Service <service_name> required and must be valid.')
    Write-LogEvent -Skill $Skill -Task "svc-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Service'
    exit $script:EX_USAGE
}

function Test-SrvctlPresent { return [bool](Get-Command $SrvctlBin -ErrorAction SilentlyContinue) }
if (-not (Test-SrvctlPresent)) {
    Write-LogEvent -Skill $Skill -Task "svc-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "srvctl '$SrvctlBin' not found"
    exit $script:EX_CONNECT
}

function Test-ServiceExists {
    & $SrvctlBin config service -d $Db -s $Service *> $null
    return ($LASTEXITCODE -eq 0)
}
function Test-ServiceRunning {
    $out = & $SrvctlBin status service -d $Db -s $Service 2>&1 | Out-String
    return ($out -match '(?i)is running')
}

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note "srvctl status/config service -d $Db -s $Service (read-only)"
    [Console]::Error.WriteLine('----- srvctl config service -----')
    (& $SrvctlBin config service -d $Db -s $Service 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    [Console]::Error.WriteLine('----- srvctl status service -----')
    (& $SrvctlBin status service -d $Db -s $Service 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    Write-LogEvent -Skill $Skill -Task 'svc-status' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; svc = $Service } -Msg 'service status reported'
    exit $script:EX_OK
}

# ============================ T2 actions ===================================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Get-AddModifyFlags {
    $flags = @()
    if ($Preferred)   { $flags += @('-preferred', $Preferred) }
    if ($Available)   { $flags += @('-available', $Available) }
    if ($Cardinality) { $flags += @('-cardinality', $Cardinality) }
    return ,$flags
}

switch ($Subcommand) {
    'add' {
        $Task = 'svc-add'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl add service ; --dry-run default, --execute to act (undo: remove)'
        if ($Preferred -and -not (Test-InstList $Preferred)) { [Console]::Error.WriteLine('ERROR: -Preferred list invalid.'); exit $script:EX_USAGE }
        if ($Available -and -not (Test-InstList $Available)) { [Console]::Error.WriteLine('ERROR: -Available list invalid.'); exit $script:EX_USAGE }
        if (Test-ServiceExists) {
            [Console]::Error.WriteLine("[noop] service $Service already exists on $Db.")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'service already defined; nothing to do'
            exit $script:EX_OK
        }
        $flags = Get-AddModifyFlags
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin add service -d $Db -s $Service $($flags -join ' ') -----")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'dry-run preview; --execute to add service'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin add service -d $Db -s $Service @flags 2>&1
        $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; svc = $Service } -Msg "srvctl add service failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "service $Service defined" -ScriptBlock { if (-not (Test-ServiceExists)) { throw 'service not defined after add' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'service_added' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; svc = $Service } -Msg 'service added (not yet started); undo via remove'
        exit $script:EX_OK
    }

    'start' {
        $Task = 'svc-start'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl start service ; --dry-run default, --execute to act (undo: stop)'
        if (-not (Test-ServiceExists)) { [Console]::Error.WriteLine("ERROR: service $Service not defined; add it first."); Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'service not defined'; exit $script:EX_PRECHECK }
        if (Test-ServiceRunning) {
            [Console]::Error.WriteLine("[noop] service $Service already running.")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'service already running'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin start service -d $Db -s $Service -----")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'dry-run preview; --execute to start service'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin start service -d $Db -s $Service 2>&1
        $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; svc = $Service } -Msg "srvctl start service failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "service $Service running" -ScriptBlock { if (-not (Test-ServiceRunning)) { throw 'service not running after start' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; svc = $Service } -Msg 'service started; undo via stop'
        exit $script:EX_OK
    }

    'stop' {
        $Task = 'svc-stop'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl stop service ; --dry-run default, --execute to act (undo: start)'
        if (-not (Test-ServiceExists) -or -not (Test-ServiceRunning)) {
            [Console]::Error.WriteLine("[noop] service $Service not running (or not defined).")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'service already stopped; nothing to do'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin stop service -d $Db -s $Service -----")
            [Console]::Error.WriteLine("(reversible: restart with: rac_service.ps1 start -Db $Db -Service $Service --execute)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'dry-run preview; --execute to stop service'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin stop service -d $Db -s $Service 2>&1
        $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; svc = $Service } -Msg "srvctl stop service failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "service $Service stopped" -ScriptBlock { if (Test-ServiceRunning) { throw 'service still running after stop' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; svc = $Service } -Msg 'service stopped; undo via start'
        exit $script:EX_OK
    }

    'modify' {
        $Task = 'svc-modify'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl modify service ; --dry-run default, --execute to act'
        if (-not (Test-ServiceExists)) { [Console]::Error.WriteLine("ERROR: service $Service not defined; add it first."); Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'service not defined'; exit $script:EX_PRECHECK }
        if (-not ($Preferred -or $Available -or $Cardinality)) { [Console]::Error.WriteLine('ERROR: modify needs at least one of -Preferred/-Available/-Cardinality.'); exit $script:EX_USAGE }
        if ($Preferred -and -not (Test-InstList $Preferred)) { [Console]::Error.WriteLine('ERROR: -Preferred list invalid.'); exit $script:EX_USAGE }
        if ($Available -and -not (Test-InstList $Available)) { [Console]::Error.WriteLine('ERROR: -Available list invalid.'); exit $script:EX_USAGE }
        $flags = Get-AddModifyFlags
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin modify service -d $Db -s $Service $($flags -join ' ') -----")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'dry-run preview; --execute to modify service'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin modify service -d $Db -s $Service @flags 2>&1
        $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; svc = $Service } -Msg "srvctl modify service failed (rc=$rc)"; exit $script:EX_GENERAL }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; svc = $Service } -Msg 'service placement modified'
        exit $script:EX_OK
    }

    'relocate' {
        $Task = 'svc-relocate'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl relocate service ; --dry-run default, --execute to act'
        if (-not (Test-ServiceExists)) { [Console]::Error.WriteLine("ERROR: service $Service not defined."); Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'service not defined'; exit $script:EX_PRECHECK }
        if (-not $Old -or -not $New) { [Console]::Error.WriteLine('ERROR: relocate needs -Old and -New instance names.'); exit $script:EX_USAGE }
        if (-not (Test-Ident $Old) -or -not (Test-Ident $New)) { [Console]::Error.WriteLine('ERROR: -Old/-New must be valid identifiers.'); exit $script:EX_USAGE }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin relocate service -d $Db -s $Service -oldinst $Old -newinst $New -----")
            [Console]::Error.WriteLine("(reversible: relocate back with -Old $New -New $Old)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'dry-run preview; --execute to relocate service'
            exit $script:EX_OK
        }
        $out = & $SrvctlBin relocate service -d $Db -s $Service -oldinst $Old -newinst $New 2>&1
        $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; svc = $Service } -Msg "srvctl relocate service failed (rc=$rc)"; exit $script:EX_GENERAL }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; svc = $Service; from = $Old; to = $New } -Msg 'service relocated; reversible by relocating back'
        exit $script:EX_OK
    }

    'remove' {
        $Task = 'svc-remove'
        Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'srvctl remove service ; --dry-run default, --execute + -ConfirmRemove to act'
        [Console]::Error.WriteLine('********************************************************************************')
        [Console]::Error.WriteLine("WARNING: removing service $Service. Clients connecting via this service WILL lose it")
        [Console]::Error.WriteLine('         until it is re-added. Reversible by re-adding with the same placement,')
        [Console]::Error.WriteLine('         but in-flight sessions on it will be disconnected.')
        [Console]::Error.WriteLine('********************************************************************************')
        if (-not (Test-ServiceExists)) {
            [Console]::Error.WriteLine("[noop] service $Service not defined; nothing to remove.")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'service absent; nothing to do'
            exit $script:EX_OK
        }
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine("----- [dry-run] would run: $SrvctlBin stop service ... ; $SrvctlBin remove service -d $Db -s $Service -----")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; svc = $Service } -Msg 'dry-run preview; --execute (and -ConfirmRemove) to remove service'
            exit $script:EX_OK
        }
        if (-not $ConfirmRemove) {
            [Console]::Error.WriteLine('ERROR: removing a service requires -ConfirmRemove in addition to --execute.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked -Extra @{ code = $script:EX_USAGE; db = $Db; svc = $Service } -Msg 'remove blocked: -ConfirmRemove missing'
            exit $script:EX_USAGE
        }
        # Stop first (idempotent), then remove. Capture the stop rc EXPLICITLY and fail
        # clearly if it did not succeed (behaviour-equivalent to rac_service.sh).
        if (Test-ServiceRunning) {
            $stopOut = & $SrvctlBin stop service -d $Db -s $Service 2>&1
            $stopRc = $LASTEXITCODE
            ($stopOut | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
            if ($stopRc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; svc = $Service } -Msg "srvctl stop service (pre-remove) failed (rc=$stopRc)"; exit $script:EX_GENERAL }
        }
        $out = & $SrvctlBin remove service -d $Db -s $Service 2>&1
        $rc = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        if ($rc -ne 0) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; svc = $Service } -Msg "srvctl remove service failed (rc=$rc)"; exit $script:EX_GENERAL }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "service $Service removed" -ScriptBlock { if (Test-ServiceExists) { throw 'service still present after remove' } }
        if ($pc -ne $script:EX_OK) { exit $pc }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'service_removed' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; svc = $Service } -Msg 'service removed; re-add to restore'
        exit $script:EX_OK
    }
}
