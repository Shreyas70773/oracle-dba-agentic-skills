<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only host CPU / memory / IO monitor (self-executes freely)

.DESCRIPTION
  Host CPU / memory / IO monitoring (L1). Host-level collection (cannot go via SQLcl MCP):
    CPU : Get-Counter '\Processor(_Total)\% Processor Time'.
    MEM : Get-CimInstance Win32_OperatingSystem (Free vs Total visible memory).
    IO  : Get-Counter '\PhysicalDisk(_Total)\% Disk Time' (capped at 100).
  Read-only: collects metrics only, never tunes the OS. Emits metrics + threshold findings.
  Behaviour-equivalent to check_host_resources.sh.

.PARAMETER CpuWarn  Flag when CPU used% >= N (default 85).
.PARAMETER MemWarn  Flag when memory used% >= N (default 90).
.PARAMETER IoWarn   Flag when disk %time >= N (default 90).
#>
# TIER: T1 | OBSERVE | read-only host CPU/memory/IO report
[CmdletBinding()]
param(
    [int]$CpuWarn = 85,
    [int]$MemWarn = 90,
    [int]$IoWarn  = 90,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'host-resources-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: check_host_resources.ps1 [-CpuWarn N] [-MemWarn N] [-IoWarn N] [-Help]"
    Write-Host "  Read-only (T1). Host metric collector (Get-Counter / Get-CimInstance). Never tunes the OS."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only host CPU/memory/IO report'

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ cpu_warn = $CpuWarn; mem_warn = $MemWarn; io_warn = $IoWarn } -Msg 'collecting host CPU/memory/IO (read-only)'

# ---- CPU used% ------------------------------------------------------------
$cpuUsed = 'NA'
try {
    $c = Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop
    $cpuUsed = [int][math]::Round(($c.CounterSamples | Select-Object -First 1).CookedValue)
} catch {
    try {
        $p = (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
        if ($null -ne $p) { $cpuUsed = [int][math]::Round($p) }
    } catch { $cpuUsed = 'NA' }
}

# ---- Memory used% ---------------------------------------------------------
$memUsed = 'NA'
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    if ($os.TotalVisibleMemorySize -gt 0) {
        $memUsed = [int][math]::Round(100 * ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize)
    }
} catch { $memUsed = 'NA' }

# ---- IO busiest device %time (cap 100) -----------------------------------
$ioUtil = 'NA'
try {
    $d = Get-Counter '\PhysicalDisk(_Total)\% Disk Time' -ErrorAction Stop
    $v = [math]::Round(($d.CounterSamples | Select-Object -First 1).CookedValue)
    if ($v -gt 100) { $v = 100 }
    $ioUtil = [int]$v
} catch { $ioUtil = 'NA' }

function Test-Num($v) {
    if ($null -eq $v -or $v -eq 'NA' -or $v -eq 'NULL') { return $false }
    return ("$v" -match '^[0-9]+$')
}

if (Test-Num $cpuUsed) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'host_cpu_used_pct' -Value "$cpuUsed" }
if (Test-Num $memUsed) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'host_mem_used_pct' -Value "$memUsed" }
if (Test-Num $ioUtil)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'host_io_busiest_util_pct' -Value "$ioUtil" }

Write-Output ("host CPU used%=$cpuUsed  MEM used%=$memUsed  IO busiest util%=$ioUtil")

$findings = 0
if ((Test-Num $cpuUsed) -and ([int]$cpuUsed -ge $CpuWarn)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'cpu_high'; pct = $cpuUsed; threshold = $CpuWarn } -Msg 'host CPU utilisation at/over threshold'
    $findings++
}
if ((Test-Num $memUsed) -and ([int]$memUsed -ge $MemWarn)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'mem_high'; pct = $memUsed; threshold = $MemWarn } -Msg 'host memory utilisation at/over threshold (swap risk)'
    $findings++
}
if ((Test-Num $ioUtil) -and ([int]$ioUtil -ge $IoWarn)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'io_high'; pct = $ioUtil; threshold = $IoWarn } -Msg 'busiest block device near saturation'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'host resource report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'host resource report complete; within thresholds'
}

exit $script:EX_OK
