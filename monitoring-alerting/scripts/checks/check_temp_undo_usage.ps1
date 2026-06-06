<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only TEMP + UNDO tablespace usage check (self-executes freely)

.DESCRIPTION
  L1 monitoring: "Temp tablespace usage monitoring" + "Undo tablespace usage
  monitoring". Runs sql/temp_undo_usage.sql via the SQLcl saved connection
  dba_ai_conn (wallet-backed), emits metrics, and raises (non-fatal) findings for
  high TEMP/UNDO usage and recent ORA-01555 / out-of-space events.
  Read-only: no DML/DDL. Mechanism: sqlcl-mcp. Behaviour-equivalent to the .sh.

  Runs on Oracle 19c and 23ai, Enterprise Edition. Findings surfaced + logged, NOT fatal.

.PARAMETER TempWarnPct  Warn when TEMP usage exceeds this percent (default 85).
.PARAMETER UndoWarnPct  Warn when UNDO in-use exceeds this percent (default 85).
#>
# TIER: T1 | OBSERVE | read-only TEMP+UNDO usage report
[CmdletBinding()]
param(
    [int]$TempWarnPct = 85,
    [int]$UndoWarnPct = 85,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'temp-undo-usage-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'temp_undo_usage.sql'

if ($Help) {
    Write-Host "Usage: check_temp_undo_usage.ps1 [-TempWarnPct N] [-UndoWarnPct N]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only TEMP+UNDO usage report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ temp_warn = $TempWarnPct; undo_warn = $UndoWarnPct } -Msg 'collecting TEMP/UNDO usage (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'TEMP/UNDO usage query failed'
    exit $rc
}
Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$tempPct = Get-KeyVal $reportText 'temp_max_pct_used'
$undoPct = Get-KeyVal $reportText 'undo_max_pct_inuse'
$ora1555 = Get-KeyVal $reportText 'undo_ora01555_24h'
$nospace = Get-KeyVal $reportText 'undo_nospace_24h'

if ($tempPct) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'temp_max_pct_used' -Value $tempPct }
if ($undoPct) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'undo_max_pct_inuse' -Value $undoPct }
if ($ora1555) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'undo_ora01555_24h' -Value $ora1555 }
if ($nospace) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'undo_nospace_24h' -Value $nospace }

$findings = 0
if ((Test-Num $tempPct) -and ([double]$tempPct -ge $TempWarnPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'temp_high'; pct_used = $tempPct; threshold = $TempWarnPct } -Msg 'TEMP usage over warn threshold'
    $findings++
}
if ((Test-Num $undoPct) -and ([double]$undoPct -ge $UndoWarnPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'undo_high'; pct_inuse = $undoPct; threshold = $UndoWarnPct } -Msg 'UNDO active+unexpired over warn threshold'
    $findings++
}
if ((Test-Num $ora1555) -and ([double]$ora1555 -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'ora01555'; count = $ora1555 } -Msg 'ORA-01555 snapshot-too-old in last 24h (consider undo_retention)'
    $findings++
}
if ((Test-Num $nospace) -and ([double]$nospace -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'undo_nospace'; count = $nospace } -Msg 'UNDO out-of-space (ORA-30036) in last 24h'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'TEMP/UNDO report complete WITH findings'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'TEMP/UNDO report complete; no threshold findings'
}

exit $script:EX_OK
