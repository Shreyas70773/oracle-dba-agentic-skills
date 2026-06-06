# TIER: T1 | OBSERVE | read-only patch level report (opatch lsinventory + in-DB datapatch registry) ; self-executes freely
#
# patch_status.ps1 - L1 patch/upgrade observability. Behaviour-equivalent to
# patch_status.sh. Reports the OS/home patch level (opatch lspatches/lsinventory) AND
# the in-database datapatch registry (via the SQLcl saved connection dba_ai_conn), and
# flags the classic home-vs-DB patch mismatch.
#
# Read-only: opatch query only + SELECT-only SQL. No mutation. Idempotent by nature.
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
#
# Usage:
#   patch_status.ps1 [--oracle-home DIR]
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect. Findings are reported, not fatal.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# scripts/checks/ -> _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$Skill = 'patching'
$Task  = 'patch-status-l1'
$Tier  = 'T1'

$SqlDir  = (Resolve-Path (Join-Path $PSScriptRoot '../../sql')).Path
$SqlFile = Join-Path $SqlDir 'patch_inventory.sql'

$OracleHomeArg = if ($env:ORACLE_HOME) { $env:ORACLE_HOME } else { '' }

function Show-Usage {
    Write-Output @'
Usage: patch_status.ps1 [--oracle-home DIR]
  --oracle-home DIR   ORACLE_HOME to inspect (default: $env:ORACLE_HOME).
  --help              Show this help.
Read-only (T1). Uses opatch (query) + SQLcl saved connection dba_ai_conn. No credentials on argv.
'@
}

for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '--oracle-home' { $OracleHomeArg = $Args[$i + 1]; $i++ }
        '--help'        { Show-Usage; exit $script:EX_OK }
        '-h'            { Show-Usage; exit $script:EX_OK }
    }
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only patch level report'

# ---- OS/home side: opatch (query only) -------------------------------------
$homePatches = 0
$opatchOk = $false
$opatchExe = $null
if ($OracleHomeArg) {
    $cand = Join-Path $OracleHomeArg 'OPatch/opatch.bat'
    if (-not (Test-Path $cand)) { $cand = Join-Path $OracleHomeArg 'OPatch/opatch' }
    if (Test-Path $cand) { $opatchExe = $cand; $opatchOk = $true }
}

if ($opatchOk) {
    $env:ORACLE_HOME = $OracleHomeArg
    [Console]::Error.WriteLine("=== opatch lspatches ($OracleHomeArg) ===")
    $ls = & $opatchExe lspatches 2>&1
    ($ls | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    $homePatches = (@($ls) | Where-Object { $_ -match '^\d+;' }).Count
    [Console]::Error.WriteLine('=== opatch lsinventory (first 40 lines) ===')
    $inv = & $opatchExe lsinventory 2>&1
    (@($inv) | Select-Object -First 40 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'opatch_unavailable'; home = $(if ($OracleHomeArg) { $OracleHomeArg } else { 'unset' }) } `
        -Msg 'opatch not found/executable; reporting in-DB registry only'
}
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'home_patch_count' -Value "$homePatches"

# ---- In-DB side: datapatch registry via dba_ai_conn ------------------------
if (-not (Test-Path $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $rc = Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;'
    if ($rc -ne 0) { throw 'connect failed' }
}
if ($pc -ne 0) { exit $script:EX_PRECHECK }

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
if ($report -is [int] -and $report -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $report } -Msg 'in-DB patch inventory query failed'
    exit $report
}
$reportText = ($report | Out-String)
Write-Output $reportText

function Get-KeyVal { param([string]$Text, [string]$Key)
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value } else { return $null }
}
$sqlpatchRows = Get-KeyVal -Text $reportText -Key 'sqlpatch_rows'
$sqlpatchFail = Get-KeyVal -Text $reportText -Key 'sqlpatch_failures'
$invComp      = Get-KeyVal -Text $reportText -Key 'invalid_components'

if ($sqlpatchRows) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'db_sqlpatch_rows' -Value $sqlpatchRows }
if ($sqlpatchFail) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'db_sqlpatch_failures' -Value $sqlpatchFail }
if ($invComp)      { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'invalid_components' -Value $invComp }

$findings = 0
function Test-Num { param($v) return ($v -ne $null -and $v -match '^\d+$') }

if ((Test-Num $sqlpatchFail) -and [int]$sqlpatchFail -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'datapatch_failures'; count = $sqlpatchFail } -Msg 'datapatch rows not in SUCCESS state'
    $findings++
}
if ((Test-Num $invComp) -and [int]$invComp -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'invalid_components'; count = $invComp } -Msg 'registry components not VALID'
    $findings++
}
if ($opatchOk -and (Test-Num $homePatches) -and [int]$homePatches -gt 0 -and (Test-Num $sqlpatchRows) -and [int]$sqlpatchRows -eq 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'home_db_mismatch'; home_patches = $homePatches; db_sqlpatch_rows = 0 } -Msg 'home has patches but datapatch registry is empty; run datapatch -verbose'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = $findings } -Msg 'patch status report complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = 0 } -Msg 'patch status report complete; no findings'
}

exit $script:EX_OK
