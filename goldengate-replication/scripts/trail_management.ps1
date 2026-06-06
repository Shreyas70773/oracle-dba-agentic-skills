# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# GoldenGate trail-file management (purge/retention) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to trail_management.sh.
#
# WHAT THIS DOES (reversible L2 half of the L3 "Trail file management" task):
#   * Reports trail-file inventory under a trail directory (count, age).
#   * Purges trail files that are BOTH older than -RetentionHours AND safely consumed
#     (seqno strictly below -MinSeq, the minimum trail seqno still referenced by a
#     downstream checkpoint -- obtain from `INFO REPLICAT <r>, DETAIL` /
#     `INFO EXTRACT <pump>, DETAIL`). If -MinSeq is omitted -> age-only mode with a
#     doubled retention margin (will not delete by sequence).
#   * Always keeps at least -KeepMin newest files.
#   * Idempotent: nothing eligible -> no-op. Dry-run is DEFAULT (lists, deletes nothing).
#
# Deleting a STILL-NEEDED trail forces resync/re-instantiation -> that recovery is
#   TIER 3 (references/runbooks.md#trail-management). This script refuses to cross it.
# Trails are OS files -> mechanism "script" (SQLcl MCP cannot touch host files).
#
# Usage:
#   .\trail_management.ps1 -TrailDir C:\ogg\dirdat -Prefix ec [options]
#   Pass --execute (or -Execute) to delete; otherwise preview only.
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 5 dryrun-guard,
#   7 postcheck).

[CmdletBinding()]
param(
    [string]$TrailDir,
    [string]$Prefix,
    # Accept as strings so a non-integer is reported as a logged EX_USAGE in the body
    # (parity with trail_management.sh) rather than an unfriendly param-binding error.
    [string]$RetentionHours = '168',
    [string]$MinSeq = '',
    [int]$KeepMin = 2,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Task  = 'trail-management'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'GoldenGate trail purge ; consumed+aged only ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 35 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# ---- validate ----
if (-not $TrailDir -or -not $Prefix) {
    [Console]::Error.WriteLine('ERROR: -TrailDir and -Prefix are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -TrailDir/-Prefix'
    exit $script:EX_USAGE
}
# Validate numeric inputs in-body (mirrors trail_management.sh ^[0-9]+$ checks) so both
# implementations emit the same structured EX_USAGE log line on a bad value.
if ($RetentionHours -notmatch '^[0-9]+$') {
    [Console]::Error.WriteLine('ERROR: -RetentionHours must be a non-negative integer.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -RetentionHours'
    exit $script:EX_USAGE
}
if ($MinSeq -ne '' -and $MinSeq -notmatch '^[0-9]+$') {
    [Console]::Error.WriteLine('ERROR: -MinSeq must be an integer (trail seqno).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -MinSeq'
    exit $script:EX_USAGE
}
# Coerce to numerics now that the format is validated. Empty -MinSeq -> -1 sentinel
# ('omitted' => age-only mode), matching the .sh's empty-MIN_SEQ behaviour.
[int]$RetentionHours = [int]$RetentionHours
if ($MinSeq -eq '') { [int]$MinSeqNum = -1 } else { [int]$MinSeqNum = [int]$MinSeq }

# ---- precheck: trail directory exists ----
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "trail dir $TrailDir exists" -ScriptBlock {
    if (-not (Test-Path -LiteralPath $TrailDir -PathType Container)) { throw "missing $TrailDir" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

# Age-only fallback uses doubled margin when no MinSeq supplied.
$seqMode = 'seq'
$effectiveHours = $RetentionHours
if ($MinSeqNum -lt 0) {
    $seqMode = 'age-only'
    $effectiveHours = $RetentionHours * 2
    [Console]::Error.WriteLine("[warn] -MinSeq omitted: age-only mode with doubled retention (${effectiveHours}h). Supply -MinSeq from 'INFO <proc>, DETAIL' for precise purge.")
}

$cutoff = (Get-Date).ToUniversalTime().AddHours(-1 * $effectiveHours)

# Trail files: <prefix><digits>. Match and sort oldest-first.
$allTrails = @(Get-ChildItem -LiteralPath $TrailDir -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match "^$([regex]::Escape($Prefix))\d+$" } |
    Sort-Object Name)

$total = $allTrails.Count
if ($total -eq 0) {
    [Console]::Error.WriteLine("[noop] No trail files matching '$Prefix*' in $TrailDir.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ trail_dir = $TrailDir; prefix = $Prefix } -Msg 'no trail files; idempotent no-op'
    exit $script:EX_OK
}

$protectFromIdx = $total - $KeepMin
if ($protectFromIdx -lt 0) { $protectFromIdx = 0 }

$eligible = @()
for ($i = 0; $i -lt $total; $i++) {
    if ($i -ge $protectFromIdx) { continue }   # protect newest KeepMin
    $f = $allTrails[$i]
    if ($f.LastWriteTimeUtc -ge $cutoff) { continue }  # age gate
    if ($seqMode -eq 'seq') {
        $m = [regex]::Match($f.Name, "^$([regex]::Escape($Prefix))0*(\d+)$")
        if ($m.Success) {
            $seq = [int64]$m.Groups[1].Value
            if ($seq -ge $MinSeqNum) { continue }  # still needed downstream
        }
    }
    $eligible += $f
}

$eligCount = $eligible.Count
[Console]::Error.WriteLine('===== trail inventory =====')
[Console]::Error.WriteLine("dir=$TrailDir prefix=$Prefix total=$total keep_min=$KeepMin mode=$seqMode retention_h=$effectiveHours min_seq=$(if ($MinSeqNum -lt 0) {'n/a'} else {$MinSeqNum})")
[Console]::Error.WriteLine("purge_eligible=$eligCount")

if ($eligCount -eq 0) {
    [Console]::Error.WriteLine('[noop] No trail files are both consumed and aged past retention.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ trail_dir = $TrailDir; total = $total; eligible = 0; mode = $seqMode } -Msg 'nothing eligible; idempotent no-op'
    exit $script:EX_OK
}

# ---- DRY-RUN ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would delete these trail files -----')
    foreach ($f in $eligible) { [Console]::Error.WriteLine("  $($f.FullName)") }
    [Console]::Error.WriteLine('----- [dry-run] PREFERRED native path: configure GoldenGate-managed retention -----')
    [Console]::Error.WriteLine("  Classic Extract/pump param: PURGEOLDEXTRACTS $TrailDir/$Prefix*, USECHECKPOINTS, MINKEEPHOURS $RetentionHours")
    [Console]::Error.WriteLine('  Microservices: define a Purge Trail task in the deployment (Admin Service) instead of OS delete.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ trail_dir = $TrailDir; eligible = $eligCount; mode = $seqMode } -Msg 'dry-run preview; --execute to purge'
    exit $script:EX_OK
}

# ---- EXECUTE ----
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ trail_dir = $TrailDir; eligible = $eligCount; mode = $seqMode; min_seq = $(if ($MinSeqNum -lt 0) {'na'} else {$MinSeqNum}) } -Msg 'purging consumed+aged trail files'
$deleted = 0
foreach ($f in $eligible) {
    try {
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
        $deleted++
    } catch {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; file = $f.FullName } -Msg 'failed to delete trail file'
    }
}

# ---- postcheck ----
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'purged trail files no longer present' -ScriptBlock {
    foreach ($g in $eligible) { if (Test-Path -LiteralPath $g.FullName) { throw "still present: $($g.FullName)" } }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'trail_files_deleted' -Value ([string]$deleted)
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ deleted = $deleted; trail_dir = $TrailDir } -Msg 'trail purge complete'
exit $script:EX_OK
