# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; configure=T2 (--dry-run default ; --execute to act)
#
# Result Cache configuration (L3). Behaviour-equivalent to result_cache.sh.
# RESULT_CACHE_MODE / MAX_SIZE / MAX_RESULT are DYNAMIC (ALTER SYSTEM, no restart) and
# fully reversible; MAX_SIZE=0 disables the cache. Server-side Result Cache is EE on 19c/23ai.
#
# In multitenant, run in the intended PDB/CDB scope -- dba_ai_conn is bound to the
# correct container.
#
# Subcommands:
#   report                                          (T1) read-only config + hit/miss statistics
#   configure -Mode MANUAL|FORCE -MaxMb N [-MaxResultPct P] [-Scope BOTH|MEMORY|SPFILE]  (T2)
#
# Idempotent: configure only ALTERs parameters that differ; otherwise no-op.
#
# Usage:
#   .\result_cache.ps1 report
#   .\result_cache.ps1 configure -Mode MANUAL -MaxMb 64 -MaxResultPct 5 -Scope BOTH [--execute]
#   .\result_cache.ps1 configure -Mode MANUAL -MaxMb 0 [--execute]     # disable
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Mode,
    [string]$MaxMb,
    [string]$MaxResultPct = '5',
    [string]$Scope = 'BOTH',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'advanced-features'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('report', 'configure')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected report|configure).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# ============================ REPORT (T1) =================================
if ($Subcommand -eq 'report') {
    $Tier = 'T1'; $Task = 'result-cache-report-l1'
    $SqlFile = Join-Path $SqlDir 'result_cache_report.sql'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only Result Cache config + statistics'
    if (-not (Test-Path -LiteralPath $SqlFile)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
        exit $script:EX_GENERAL
    }
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    $report = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile" | Out-String)
    $rc = $LASTEXITCODE
    if ($rc -and $rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'result cache report query failed'
        exit $rc
    }
    Write-Output $report
    $status = ([regex]::Match($report, 'KEYVAL result_cache_status=(\S+)')).Groups[1].Value
    if ($status) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'result_cache_status' -Value $status }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'result cache report complete'
    exit $script:EX_OK
}

# ============================ CONFIGURE (T2) ==============================
$Tier = 'T2'; $Task = 'result-cache-configure'
$SqlFile = Join-Path $SqlDir 'result_cache_configure.sql'

$ModeUc  = ''
if ($Mode)  { $ModeUc  = $Mode.ToUpper() }
$ScopeUc = $Scope.ToUpper()
if ($ModeUc -notin @('MANUAL', 'FORCE'))         { [Console]::Error.WriteLine('ERROR: -Mode must be MANUAL|FORCE.'); exit $script:EX_USAGE }
if ($ScopeUc -notin @('BOTH', 'MEMORY', 'SPFILE')) { [Console]::Error.WriteLine('ERROR: -Scope must be BOTH|MEMORY|SPFILE.'); exit $script:EX_USAGE }
if ($MaxMb -notmatch '^[0-9]+$')        { [Console]::Error.WriteLine('ERROR: -MaxMb must be a non-negative integer (MB).'); exit $script:EX_USAGE }
if ($MaxResultPct -notmatch '^[0-9]+$') { [Console]::Error.WriteLine('ERROR: -MaxResultPct must be an integer.'); exit $script:EX_USAGE }

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'configure Result Cache (dynamic ALTER SYSTEM) ; --dry-run default ; --execute to act'

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would set: result_cache_mode=$ModeUc, result_cache_max_size=${MaxMb}MB, result_cache_max_result=$MaxResultPct (SCOPE=$ScopeUc) -----")
    [Console]::Error.WriteLine('(idempotent: only parameters that differ from current are ALTERed; matching values -> no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ mode = $ModeUc; max_mb = $MaxMb } -Msg 'dry-run preview; --execute to configure result cache'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'result cache parameters present' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM v`$parameter WHERE name IN ('result_cache_mode','result_cache_max_size');" | Out-String)
    if ($out -notmatch '(^|\s)2(\s|$)') { throw 'result cache parameters not present' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$sql = "DEFINE RC_MODE=$ModeUc`nDEFINE RC_MAX_MB=$MaxMb`nDEFINE RC_MAX_RESULT=$MaxResultPct`nDEFINE RC_SCOPE=$ScopeUc`n@$SqlFile"
$rc  = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; mode = $ModeUc } -Msg 'result cache configure failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "result_cache_mode=$ModeUc" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT UPPER(value) FROM v`$parameter WHERE name='result_cache_mode';" | Out-String)
    if ($out -notmatch $ModeUc) { throw "result_cache_mode not $ModeUc after configure" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ mode = $ModeUc; max_mb = $MaxMb; scope = $ScopeUc } -Msg 'result cache configured'
exit $script:EX_OK
