<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only ASM disk group space check (self-executes freely)

.DESCRIPTION
  L1 monitoring: "ASM disk group space monitoring". Runs sql/asm_diskgroup_usage.sql
  via the SQLcl saved connection dba_ai_conn (wallet-backed; point it at the +ASM
  instance), emits metrics, and raises (non-fatal) findings for high usage / degraded
  disks. Read-only. Mechanism: sqlcl-mcp. Behaviour-equivalent to the .sh.

  If ASM is not visible from the connection the SQL reports asm_visible=0 and this
  script logs a NOTE and exits 0 (absence of ASM is not a failure). Host fallback:
  `asmcmd lsdg` under the GI owner (host path, would later be fronted by a future
  guarded host-level MCP). Runs on Oracle 19c and 23ai, Enterprise Edition.

.PARAMETER WarnPct  Warn when a disk group exceeds this percent used (default 80).
.PARAMETER CritPct  Critical when a disk group exceeds this percent used (default 90).
#>
# TIER: T1 | OBSERVE | read-only ASM disk group usage report
[CmdletBinding()]
param(
    [int]$WarnPct = 80,
    [int]$CritPct = 90,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'asm-diskgroup-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'asm_diskgroup_usage.sql'

if ($Help) {
    Write-Host "Usage: check_asm_diskgroup.ps1 [-WarnPct N] [-CritPct N]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn (point at +ASM). No creds on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only ASM disk group usage report'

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
    -Extra @{ warn_pct = $WarnPct; crit_pct = $CritPct } -Msg 'collecting ASM disk group usage (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'ASM disk group query failed'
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

$visible    = Get-KeyVal $reportText 'asm_visible'
$maxPct     = Get-KeyVal $reportText 'asm_max_pct_used'
$dgCount    = Get-KeyVal $reportText 'asm_diskgroup_count'
$notMounted = Get-KeyVal $reportText 'asm_dg_not_mounted'
$degraded   = Get-KeyVal $reportText 'asm_disks_degraded'

if ($visible -ne '1') {
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'asm_visible' -Value '0'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ note = 'no_asm_visible' } -Msg 'no ASM disk groups visible from dba_ai_conn (point at +ASM, or use asmcmd lsdg on host); not a failure'
    exit $script:EX_OK
}

if ($maxPct)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'asm_max_pct_used' -Value $maxPct }
if ($dgCount)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'asm_diskgroup_count' -Value $dgCount }
if ($degraded) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'asm_disks_degraded' -Value $degraded }

$findings = 0
if ((Test-Num $maxPct) -and ([double]$maxPct -ge $CritPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'asm_critical'; pct_used = $maxPct; threshold = $CritPct } -Msg 'ASM disk group at/over CRITICAL'
    $findings++
} elseif ((Test-Num $maxPct) -and ([double]$maxPct -ge $WarnPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'asm_warn'; pct_used = $maxPct; threshold = $WarnPct } -Msg 'ASM disk group at/over WARN'
    $findings++
}
if ((Test-Num $degraded) -and ([double]$degraded -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'asm_disks_degraded'; count = $degraded } -Msg 'ASM disks not CACHED/ONLINE/NORMAL'
    $findings++
}
if ((Test-Num $notMounted) -and ([double]$notMounted -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'asm_dg_not_mounted'; count = $notMounted } -Msg 'ASM disk group(s) not mounted/connected'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'ASM disk group report complete WITH findings'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'ASM disk group report complete; no threshold findings'
}

exit $script:EX_OK
