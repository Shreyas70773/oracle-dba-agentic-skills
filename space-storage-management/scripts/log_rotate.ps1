# TIER: T2 | REVERSIBLE | size/age-threshold rotation of a listener/alert log (copy+truncate) ; --dry-run default ; --execute
#
# log_rotate.ps1 - Rotate a text listener.log / alert_<SID>.log to reclaim space.
# Behaviour-equivalent to log_rotate.sh. HOST operation: these logs are plain files on the host.
# Rotation is COPY+TRUNCATE (the live file is copied to a timestamped archive, compressed, then
# truncated in place so the writer keeps appending to the same path), then rotated copies older
# than -KeepDays are pruned. It NEVER deletes datafiles/redo/controlfiles/backups.
#
# WHAT IS T2 HERE (reversible / threshold-bounded): a compressed copy is kept before truncation,
# so content is not lost. Rotation only happens when the file exceeds -MaxMb — otherwise an
# idempotent no-op. For the ADR XML alert log / listener log.xml, use diag_cleanup.ps1.
#
# Args: -LogFile PATH (required) ; -MaxMb N (default 100; >= 1) ; -KeepDays N (default 30; >= 1) ;
#       --execute | --dry-run
# Secrets: none used; filesystem only. No DB credentials. No plaintext.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 7 postcheck.

[CmdletBinding()]
param(
    [string]$LogFile,
    [int]$MaxMb = 100,
    [int]$KeepDays = 30,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'storage'
$Task  = 'log-rotate'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

if (-not $LogFile) { [Console]::Error.WriteLine('ERROR: -LogFile is required.'); Show-Usage; exit $script:EX_USAGE }
if ($MaxMb -lt 1)    { [Console]::Error.WriteLine('ERROR: -MaxMb must be >= 1.'); exit $script:EX_USAGE }
if ($KeepDays -lt 1) { [Console]::Error.WriteLine('ERROR: -KeepDays must be >= 1.'); exit $script:EX_USAGE }
try { Assert-NoPlaintextSecret -Args @($LogFile) }
catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in path arg'
    exit $script:EX_SECRET
}

$Tier = 'T2'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "rotate $LogFile if > ${MaxMb}MB (copy+truncate) ; --dry-run default ; --execute to act"
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

if (-not (Test-Path -LiteralPath $LogFile -PathType Leaf)) {
    [Console]::Error.WriteLine("NOOP: log file '$LogFile' does not exist; nothing to rotate.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ log = $LogFile } -Msg 'log file absent; idempotent no-op'
    exit $script:EX_OK
}

$curBytes = (Get-Item -LiteralPath $LogFile).Length
$maxBytes = [int64]$MaxMb * 1048576
$curMb    = [int]($curBytes / 1048576)
$stamp    = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$rotated  = "$LogFile.$stamp"
$logDir   = Split-Path -LiteralPath $LogFile -Parent
$base     = Split-Path -LiteralPath $LogFile -Leaf

# rotated-copy prune candidates (age-based; only this log's own *.gz rotations).
function Get-PruneCandidates {
    $cutoff = (Get-Date).AddDays(-$KeepDays)
    return @(Get-ChildItem -LiteralPath $logDir -File -Filter "$base.*.gz" -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff })
}

# ---- below threshold -> idempotent no-op (but still prune old rotations if executing) ----
if ($curBytes -le $maxBytes) {
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] $LogFile is ${curMb}MB <= ${MaxMb}MB threshold: would NOT rotate -----")
        [Console]::Error.WriteLine("  would prune $((Get-PruneCandidates).Count) rotated $base.*.gz older than ${KeepDays}d")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ log = $LogFile; size_mb = $curMb } -Msg 'below threshold; preview only'
        exit $script:EX_OK
    }
    $cands = Get-PruneCandidates
    foreach ($f in $cands) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ log = $LogFile; size_mb = $curMb; pruned = $cands.Count } -Msg 'below threshold; no rotation; old rotations pruned'
    exit $script:EX_OK
}

# ---- dry-run preview (over threshold) ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] $LogFile is ${curMb}MB > ${MaxMb}MB: would rotate -----")
    [Console]::Error.WriteLine("  copy '$LogFile' -> '$rotated' ; gzip ; then truncate '$LogFile' in place")
    [Console]::Error.WriteLine("  then prune $((Get-PruneCandidates).Count) rotated $base.*.gz older than ${KeepDays}d")
    [Console]::Error.WriteLine('  (Nothing changed. Pass --execute to act.)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ log = $LogFile; size_mb = $curMb } -Msg 'over threshold; preview only; --execute to rotate'
    exit $script:EX_OK
}

# ---- act: copy, compress, then truncate in place ----
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ log = $LogFile; size_mb = $curMb } -Msg 'rotating (copy+truncate)'
try {
    Copy-Item -LiteralPath $LogFile -Destination $rotated -Force
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; log = $LogFile } -Msg 'copy of log failed'
    exit $script:EX_GENERAL
}
# gzip the rotated copy (best-effort); keep raw copy if compression unavailable.
$gz = "$rotated.gz"
try {
    $inStream  = [System.IO.File]::OpenRead($rotated)
    $outStream = [System.IO.File]::Create($gz)
    $gzStream  = New-Object System.IO.Compression.GzipStream($outStream, [System.IO.Compression.CompressionMode]::Compress)
    $inStream.CopyTo($gzStream)
    $gzStream.Close(); $outStream.Close(); $inStream.Close()
    Remove-Item -LiteralPath $rotated -Force -ErrorAction SilentlyContinue
} catch {
    if ($inStream)  { $inStream.Dispose() }
    if ($gzStream)  { $gzStream.Dispose() }
    if ($outStream) { $outStream.Dispose() }
    # leave the uncompressed rotated copy in place if gzip failed
}
# truncate the live file in place (preserve the path the writer holds open)
Clear-Content -LiteralPath $LogFile -Force

# prune old rotated copies
$cands = Get-PruneCandidates
$pruned = $cands.Count
foreach ($f in $cands) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

# ---- postcheck: live log now below threshold and a rotated copy exists ----
$pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'live log truncated below threshold + rotated copy kept' -ScriptBlock {
    $now = (Get-Item -LiteralPath $LogFile).Length
    if ($now -gt $maxBytes) { throw 'live log still over threshold' }
    if (-not ((Test-Path -LiteralPath $gz) -or (Test-Path -LiteralPath $rotated))) { throw 'no rotated copy present' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'log_rotated_mb' -Value "$curMb"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ log = $LogFile; rotated = $gz; pruned = $pruned } -Msg 'log rotated and old copies pruned'
exit $script:EX_OK
