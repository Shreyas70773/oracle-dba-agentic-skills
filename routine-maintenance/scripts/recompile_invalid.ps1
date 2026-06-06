# TIER: T2 | REVERSIBLE | recompile INVALID objects (UTL_RECOMP, the utlrp engine)
#
# recompile_invalid.ps1 - Recompile INVALID database objects on Oracle 19c & 23ai (EE;
# single_instance / Data Guard). Behaviour-equivalent to recompile_invalid.sh. Runs
# sql/recompile_invalid.sql through the SQLcl saved connection dba_ai_conn (wallet) via
# Connect-Db. Uses UTL_RECOMP (the supported utlrp engine) so no SYSDBA / @?/ path.
#
# WHY T2: recompilation re-derives object code from stored source; it changes NO data,
# and a still-invalid object can be recompiled again. Dry-run is DEFAULT (counts INVALID
# and previews); --execute actually recompiles. Idempotent: 0 INVALID -> no-op.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   -Degree N    parallel recompile degree (0 = serial/auto; default 0)
#   -Execute     actually recompile (otherwise dry-run preview only)
#   -DryRun      force preview (default)
#   -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [int]$Degree = 0,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'recompile-invalid'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 21 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}
if ($Degree -lt 0) {
    [Console]::Error.WriteLine('ERROR: -Degree must be a non-negative integer.')
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'recompile invalid objects (UTL_RECOMP) ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Get-InvalidCount {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'CNT='||COUNT(*) FROM dba_objects WHERE status='INVALID';"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    $m = [regex]::Match($out, 'CNT=(\d+)')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

$cnt = Get-InvalidCount
if ($null -eq $cnt) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg 'could not read invalid-object count over dba_ai_conn'
    exit $script:EX_CONNECT
}

if ($cnt -eq 0) {
    [Console]::Error.WriteLine('[noop] 0 INVALID objects; nothing to recompile.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ invalid = $cnt } -Msg 'no invalid objects; idempotent no-op'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] $cnt INVALID object(s) found -----")
    [Console]::Error.WriteLine("would run: UTL_RECOMP.RECOMP_PARALLEL(threads => $Degree)  (via @$SqlDir/recompile_invalid.sql)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ invalid = $cnt; degree = $Degree } -Msg 'dry-run preview; --execute to recompile'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) { throw 'sqlcl not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ invalid_before = $cnt; degree = $Degree } -Msg 'starting recompile of invalid objects'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE RECOMP_DEGREE=$Degree`n@$SqlDir/recompile_invalid.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg 'recompile_invalid.sql failed'
    exit $script:EX_GENERAL
}

$after = Get-InvalidCount
if ($null -eq $after) { $after = $cnt }
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "invalid count not increased ($after <= $cnt)" -ScriptBlock {
    if ($after -gt $cnt) { throw "invalid count increased ($after > $cnt)" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'invalid_after' -Value "$after"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ invalid_before = $cnt; invalid_after = $after } -Msg 'recompile complete'
exit $script:EX_OK
