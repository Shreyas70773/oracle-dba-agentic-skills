# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set-ac/set-taf=T2 (--dry-run default ; --execute to act)
#
# configure_service_ac.ps1 - Configure Application Continuity (AC) or Transparent
# Application Failover (TAF) attributes on an EXISTING clustered service via srvctl.
# Behaviour-equivalent to configure_service_ac.sh. Modifying attributes is REVERSIBLE
# and low blast-radius -> T2 with dry-run default. CREATING the service / full AC
# rollout / failover drills are T3 -> references/runbooks.md#app-continuity.
#
# Why a script and not SQLcl MCP: srvctl is a HOST-level GI tool (SQLcl MCP restrict
# 4 = no host commands). Mechanism "script". In-DB view: sql/services_taf_status.sql.
#
# Subcommands:
#   show    -Db DB -Service SVC                 (T1) srvctl config service. Read-only.
#   set-ac  -Db DB -Service SVC                 (T2) Application Continuity attrs. Idempotent.
#   set-taf -Db DB -Service SVC                 (T2) classic SELECT TAF attrs. Idempotent.
#
# Tunables: -ReplayTimeout (300), -DrainTimeout (60), -FailoverRetry (30),
#   -FailoverDelay (10), -GridHome PATH.
#
# Secrets: none. srvctl uses OS auth. NEVER pass DB credentials.
#
# Usage:
#   .\configure_service_ac.ps1 show    -Db ORCL -Service OLTP_SVC
#   .\configure_service_ac.ps1 set-ac  -Db ORCL -Service OLTP_SVC [-ReplayTimeout 300] [--execute]
#   .\configure_service_ac.ps1 set-taf -Db ORCL -Service RPT_SVC  [-FailoverRetry 30] [--execute]

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [Alias('d')][string]$Db,
    [Alias('s')][string]$Service,
    [int]$ReplayTimeout = 300,
    [int]$DrainTimeout  = 60,
    [int]$FailoverRetry = 30,
    [int]$FailoverDelay = 10,
    [string]$GridHome,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$Skill = 'rac'

if (-not $GridHome) { if ($env:GRID_HOME) { $GridHome = $env:GRID_HOME } elseif ($env:ORACLE_HOME) { $GridHome = $env:ORACLE_HOME } }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('show','set-ac','set-taf')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected show|set-ac|set-taf).")
    exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ids {
    param([string]$Tier)
    foreach ($pair in @(@{n=$Db;l='db';f='-Db'}, @{n=$Service;l='service';f='-Service'})) {
        if (-not $pair.n) {
            [Console]::Error.WriteLine("ERROR: $($pair.f) ($($pair.l)) is required.")
            Write-LogEvent -Skill $Skill -Task "svc-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "missing $($pair.l)"
            exit $script:EX_USAGE
        }
        if ($pair.n -notmatch '^[A-Za-z][A-Za-z0-9_.$-]{0,63}$') {
            [Console]::Error.WriteLine("ERROR: $($pair.l) '$($pair.n)' is not a valid identifier.")
            Write-LogEvent -Skill $Skill -Task "svc-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "invalid $($pair.l)"
            exit $script:EX_USAGE
        }
    }
}

function Find-Bin {
    param([string]$Name)
    if ($GridHome) {
        foreach ($ext in @('.bat','.exe')) {
            $p = Join-Path (Join-Path $GridHome 'bin') "$Name$ext"
            if (Test-Path $p) { return $p }
        }
    }
    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}
$Srvctl = Find-Bin 'srvctl'
if (-not $Srvctl) {
    [Console]::Error.WriteLine("ERROR: srvctl not found (set -GridHome or ORACLE_HOME).")
    Write-LogEvent -Skill $Skill -Task "svc-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'srvctl not found'
    exit $script:EX_PRECHECK
}

# ============================ SHOW (T1) ====================================
if ($Subcommand -eq 'show') {
    $Tier = 'T1'; $Task = 'svc-show'
    Test-Ids -Tier $Tier
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'show service config + AC/TAF attributes (read-only)'
    [Console]::Error.WriteLine("### srvctl config service -d $Db -s $Service")
    $out = & $Srvctl config service -d $Db -s $Service 2>&1
    $rc  = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; service = $Service; srvctl_rc = $rc } -Msg 'service config reported'
    [Console]::Error.WriteLine('(For the in-DB view of all services, run sql/services_taf_status.sql via dba_ai_conn.)')
    exit $script:EX_OK
}

# ============================ SET-AC / SET-TAF (T2) ========================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-Ids -Tier $Tier

if ($Subcommand -eq 'set-ac') { $Task = 'svc-set-ac'; $Desired = 'TRANSACTION' } else { $Task = 'svc-set-taf'; $Desired = 'SELECT' }

function Get-ModifyArgs {
    if ($Subcommand -eq 'set-ac') {
        return @('modify','service','-d',$Db,'-s',$Service,
                 '-failovertype','TRANSACTION',
                 '-commit_outcome','TRUE',
                 '-failover_restore','AUTO',
                 '-replay_init_time',"$ReplayTimeout",
                 '-retention','86400',
                 '-session_state','DYNAMIC',
                 '-drain_timeout',"$DrainTimeout",
                 '-stopoption','IMMEDIATE',
                 '-notification','TRUE')
    } else {
        return @('modify','service','-d',$Db,'-s',$Service,
                 '-failovertype','SELECT',
                 '-failovermethod','BASIC',
                 '-failoverretry',"$FailoverRetry",
                 '-failoverdelay',"$FailoverDelay",
                 '-notification','TRUE')
    }
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "set service failover attrs ($Desired) ; --dry-run default ; --execute to act"

function Test-AlreadySet {
    $out = (& $Srvctl config service -d $Db -s $Service 2>$null | Out-String)
    return ($out -match "(?im)failover\s*type\s*[:=]?\s*$Desired")
}

$modArgs = Get-ModifyArgs

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: $Srvctl $($modArgs -join ' ') -----")
    if (Test-AlreadySet) {
        [Console]::Error.WriteLine("(idempotent: -failovertype is already $Desired; --execute would be a no-op)")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; service = $Service; desired = $Desired } -Msg "dry-run: already $Desired; no-op on execute"
    } else {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ db = $Db; service = $Service; desired = $Desired } -Msg "dry-run preview; --execute to apply $Desired failover attrs"
    }
    exit $script:EX_OK
}

# ---- execute path ----
if (Test-AlreadySet) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ db = $Db; service = $Service; desired = $Desired } -Msg "service already configured for $Desired failover; skipping"
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "service $Service exists on db $Db" -ScriptBlock {
    & $Srvctl config service -d $Db -s $Service | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "service not found (srvctl rc=$LASTEXITCODE)" }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('HINT: create the service first (see runbook #app-continuity); this T2 helper only modifies an existing service.')
    exit $rc
}

$out = & $Srvctl @modArgs 2>&1
$rc  = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db = $Db; service = $Service } -Msg "srvctl modify service exited $rc"
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "failovertype is $Desired" -ScriptBlock {
    if (-not (Test-AlreadySet)) { throw "failovertype not $Desired after modify" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'service_failover_configured' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ db = $Db; service = $Service; desired = $Desired } -Msg 'service failover attributes applied; verify clients are FAN/ONS-aware (see runbook)'
[Console]::Error.WriteLine('NOTE: AC/TAF only protects FAN/ONS-aware clients with a replay-capable driver.')
[Console]::Error.WriteLine('      Confirm client side (UCP / JDBC replay / OCI) per runbook #app-continuity.')
exit $script:EX_OK
