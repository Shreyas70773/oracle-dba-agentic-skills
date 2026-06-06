# TIER: T1 | OBSERVE | read-only split-brain / node-eviction evidence collector ; copies logs, changes nothing
#
# eviction_evidence.ps1 - Gathers the AUTHORITATIVE OS/GI evidence for a RAC node
# eviction / split-brain RCA. Behaviour-equivalent to eviction_evidence.sh. It only
# COPIES / excerpts existing log files and runs read-only status commands; it never
# alters clusterware state. OS half; sql/eviction_forensics.sql is the in-DB half.
#
# Why a script and not SQLcl MCP: HOST files + GI tools (SQLcl MCP restrict 4 = no
# host commands). Mechanism "script".
#
# Read-only: no -Execute. Safe to re-run; each run makes a fresh timestamped bundle.
# Secrets: none. NEVER pass DB credentials.
#
# Usage:
#   .\eviction_evidence.ps1 [-Out DIR] [-GridBase PATH] [-GridHome PATH] [-Hours N]

[CmdletBinding()]
param(
    [string]$Out,
    [string]$GridBase,
    [string]$GridHome,
    [int]$Hours = 6,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'rac'
$Task  = 'eviction-evidence'
$Tier  = 'T1'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if (-not $GridBase) { if ($env:GRID_BASE) { $GridBase = $env:GRID_BASE } elseif ($env:ORACLE_BASE) { $GridBase = $env:ORACLE_BASE } }
if (-not $GridHome) { if ($env:GRID_HOME) { $GridHome = $env:GRID_HOME } elseif ($env:ORACLE_HOME) { $GridHome = $env:ORACLE_HOME } }

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only eviction-evidence bundle (copies logs only)'

if (-not $Out) { $Out = Join-Path $script:ODB_LOG_ROOT $Skill }
$stamp  = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$bundle = Join-Path $Out "eviction_evidence_$stamp"
if (-not (Test-Path $bundle)) { New-Item -ItemType Directory -Force -Path $bundle | Out-Null }

$hostShort = $env:COMPUTERNAME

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
$Crsctl   = Find-Bin 'crsctl'
$Olsnodes = Find-Bin 'olsnodes'

# Autodetect GridBase if not supplied. On Windows GI is typically under a drive root.
if (-not $GridBase) {
    foreach ($cand in @('C:\app\grid','C:\app\oracle','C:\oracle')) {
        if (Test-Path (Join-Path $cand 'diag\crs')) { $GridBase = $cand; break }
    }
}

# Copy the last 50k lines of a log if present (bounded, redacted).
function Copy-Tail {
    param([string]$Src, [string]$Name)
    if (-not (Test-Path -LiteralPath $Src)) { return }
    try {
        Get-Content -LiteralPath $Src -Tail 50000 |
            ForEach-Object { $_ | Invoke-OdbRedact } |
            Set-Content -LiteralPath (Join-Path $bundle $Name) -Encoding utf8
        [Console]::Error.WriteLine("collected: $Src -> $Name")
    } catch { }
}

# ---- GI clusterware logs (ADR layout, 19c & 23ai) ----
if ($GridBase) {
    $crsTrace = Join-Path $GridBase ("diag\crs\$hostShort\crs\trace")
    Copy-Tail (Join-Path $crsTrace 'ocssd.trc')       'ocssd.trc'
    Copy-Tail (Join-Path $crsTrace 'ocssd.log')       'ocssd.log'
    Copy-Tail (Join-Path $crsTrace 'crsd.trc')        'crsd.trc'
    Copy-Tail (Join-Path $crsTrace 'alert.log')       'gi_alert.log'
    Copy-Tail (Join-Path $crsTrace 'cssdagent.trc')   'cssdagent.trc'
    Copy-Tail (Join-Path $crsTrace 'cssdmonitor.trc') 'cssdmonitor.trc'
    Copy-Tail (Join-Path $crsTrace 'ohasd.trc')       'ohasd.trc'
}

# ---- OS System event log around the window (eviction often == reboot/hang) ----
try {
    $since = (Get-Date).AddHours(-1 * $Hours)
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since } -ErrorAction Stop |
        Select-Object TimeCreated, Id, LevelDisplayName, ProviderName, Message |
        Format-List | Out-String |
        ForEach-Object { $_ | Invoke-OdbRedact } |
        Set-Content -LiteralPath (Join-Path $bundle 'os_system_eventlog.txt') -Encoding utf8
    [Console]::Error.WriteLine("collected: System event log last ${Hours}h -> os_system_eventlog.txt")
} catch { }

# ---- Current membership snapshot (read-only) ----
$snap = New-Object System.Collections.Generic.List[string]
$snap.Add("## eviction-evidence membership snapshot @ $stamp")
$snap.Add("## host: $hostShort  grid_home: $(if ($GridHome) { $GridHome } else { '<unset>' })  grid_base: $(if ($GridBase) { $GridBase } else { '<unset>' })")
if ($Crsctl) {
    $snap.Add(''); $snap.Add('### crsctl check crs')
    $snap.Add(((& $Crsctl check crs 2>&1) | Out-String | Invoke-OdbRedact))
    $snap.Add(''); $snap.Add('### crsctl query css votedisk')
    $snap.Add(((& $Crsctl query css votedisk 2>&1) | Out-String | Invoke-OdbRedact))
    $snap.Add(''); $snap.Add('### crsctl status resource -t')
    $snap.Add(((& $Crsctl status resource -t 2>&1) | Out-String | Invoke-OdbRedact))
}
if ($Olsnodes) {
    $snap.Add(''); $snap.Add('### olsnodes -n -i -s -t')
    $snap.Add(((& $Olsnodes -n -i -s -t 2>&1) | Out-String | Invoke-OdbRedact))
}
$snap | Set-Content -LiteralPath (Join-Path $bundle 'membership_snapshot.txt') -Encoding utf8

# ---- Eviction-signature grep across the bundle ----
$pattern = 'evict|reconfig|split.?brain|network heartbeat|disk heartbeat|missed checkin|member kill|clssnmPollingThread|clssgmDeadnode|reboot advisory|kill the node|ORA-29740|ORA-481|terminating the instance|removed from the cluster'
$sigLines = New-Object System.Collections.Generic.List[string]
$sigLines.Add('## Classic eviction / split-brain signatures found in the bundle:')
$sigLines.Add('## (timestamps here are AUTHORITATIVE for the eviction decision)')
$sigLines.Add('')
$matched = $false
Get-ChildItem -LiteralPath $bundle -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Extension -in @('.log','.trc','.txt') -and $_.Name -ne 'SIGNATURES.txt' } |
    ForEach-Object {
        $f = $_.FullName
        Select-String -LiteralPath $f -Pattern $pattern -CaseSensitive:$false -ErrorAction SilentlyContinue |
            ForEach-Object { $sigLines.Add(("{0}:{1}:{2}" -f $_.Filename, $_.LineNumber, $_.Line)); $script:matched = $true }
    }
if (-not $matched) { $sigLines.Add('(no signature lines matched in the collected excerpts)') }
$sigLines | Select-Object -Last 400 | Set-Content -LiteralPath (Join-Path $bundle 'SIGNATURES.txt') -Encoding utf8

# ---- Manifest ----
$files = Get-ChildItem -LiteralPath $bundle -File -ErrorAction SilentlyContinue | ForEach-Object { "  - $($_.Name)" }
@(
    'eviction-evidence bundle',
    "generated: $stamp (UTC)",
    "host: $hostShort",
    'files:'
) + $files + @(
    '',
    'RCA HINT: open ocssd.log/ocssd.trc and find the *first* of:',
    "  - 'network heartbeat' loss  -> private interconnect / NIC / switch fault",
    "  - 'disk heartbeat' / votedisk timeout -> SAN / multipath / voting disk I/O",
    "  - 'missed checkin'          -> node hang / CPU starvation / swap / VM stun",
    'Then correlate to sql/eviction_forensics.sql (in-DB reconfiguration timeline).'
) | Set-Content -LiteralPath (Join-Path $bundle 'MANIFEST.txt') -Encoding utf8

[Console]::Error.WriteLine("Eviction-evidence bundle written to: $bundle")
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'eviction_bundle_written' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ bundle = $bundle } -Msg 'read-only eviction evidence collected'
exit $script:EX_OK
