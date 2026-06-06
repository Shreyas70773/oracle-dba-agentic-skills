# TIER: T2 | REVERSIBLE | report or force dynamic service registration ; --dry-run default ; --execute to act
#
# Static vs dynamic service registration (L2) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Behaviour-equivalent to service_registration.sh.
#
# Routing: an IN-DB action surfaced through a host wrapper so it shares the skill's
# tier/dry-run/logging contract. SQL runs through the SQLcl MCP saved connection
# dba_ai_conn ("sqlcl-mcp"):
#   sql\service_registration_status.sql  (T1, read-only) - what/how the instance registers
#   sql\force_service_registration.sql   (T2)            - ALTER SYSTEM REGISTER (force NOW)
#
# DYNAMIC registration: PMON/LREG registers service_names with local_listener/
# remote_listener every ~60s; ALTER SYSTEM REGISTER forces it immediately. Reversible/
# benign: only re-publishes configured services; persists nothing; re-run is a no-op effect.
#
# STATIC registration (listener.ora SID_LIST) is owned by listener_create_config.ps1.
#
# Subcommands (default: status):
#   status (T1) run service_registration_status.sql ; read-only ; runs immediately
#   force  (T2) run force_service_registration.sql (ALTER SYSTEM REGISTER) ; --execute to act
#
# Secrets: dba_ai_conn (wallet); user needs ALTER SYSTEM for "force". NEVER plaintext.
#
# Usage:
#   .\service_registration.ps1 status
#   .\service_registration.ps1 force --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand = 'status',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Skill = 'networking'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlDir    = Join-Path $PSScriptRoot '..\sql'
$StatusSql = Join-Path $SqlDir 'service_registration_status.sql'
$ForceSql  = Join-Path $SqlDir 'force_service_registration.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 38 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Subcommand -notin @('status', 'force')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (status|force).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    $Task = 'svc-reg-status'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'service registration status via dba_ai_conn (read-only)'
    if (-not (Test-Path -LiteralPath $StatusSql)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing $StatusSql"
        exit $script:EX_GENERAL
    }
    $pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $r = Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;'
        if ($LASTEXITCODE -ne 0) { throw 'connect failed' }
    }
    if ($pc -ne $script:EX_OK) { exit $pc }
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "@$StatusSql" | Out-String)
    $rc  = $LASTEXITCODE
    Write-Output $out
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'service registration status query failed'
        exit $rc
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'service registration status reported (read-only)'
    exit $script:EX_OK
}

# ============================ FORCE (T2) ===================================
$Tier = 'T2'
$Task = 'svc-reg-force'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ALTER SYSTEM REGISTER (force dynamic registration) ; --dry-run default ; --execute to act'
if (-not (Test-Path -LiteralPath $ForceSql)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing $ForceSql"
    exit $script:EX_GENERAL
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run via dba_ai_conn: ALTER SYSTEM REGISTER; (from $ForceSql) -----")
    [Console]::Error.WriteLine('(reversible/benign: only re-publishes configured dynamic services; persists nothing)')
    if (Test-Path -LiteralPath $StatusSql) {
        [Console]::Error.WriteLine('----- [dry-run] current registration state (read-only): -----')
        (Connect-Db -Skill $Skill -Task $Task -Sql "@$StatusSql" | Out-String) | Write-Output
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: printed current registration; --execute to ALTER SYSTEM REGISTER'
    exit $script:EX_OK
}

# Precheck: instance reachable + OPEN.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'instance OPEN via dba_ai_conn' -ScriptBlock {
    $r = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 1 AS ok FROM v`$instance WHERE status='OPEN';" | Out-String)
    if ($LASTEXITCODE -ne 0 -or $r -notmatch '\b1\b') { throw 'instance not OPEN' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

$out = (Connect-Db -Skill $Skill -Task $Task -Sql "@$ForceSql" | Out-String)
$rc  = $LASTEXITCODE
Write-Output $out
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'ALTER SYSTEM REGISTER failed (need ALTER SYSTEM privilege?)'
    exit $rc
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'instance OPEN after REGISTER' -ScriptBlock {
    $r = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 1 AS ok FROM v`$instance WHERE status='OPEN';" | Out-String)
    if ($r -notmatch '\b1\b') { throw 'instance not OPEN' }
}
if ($qc -ne $script:EX_OK) { exit $qc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key service_register_forced -Value 1
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'ALTER SYSTEM REGISTER issued; verify on host with: lsnrctl status <listener> (services READY, not UNKNOWN)'
exit $script:EX_OK
