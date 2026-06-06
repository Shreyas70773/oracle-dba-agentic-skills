# TIER: T1 | OBSERVE | read-only opatch conflict/prereq analysis for a candidate patch ; self-executes freely
#
# patch_conflict_check.ps1 - L1 conflict DETECTION for a candidate patch BEFORE applying it.
# Behaviour-equivalent to patch_conflict_check.sh. Runs opatch's read-only prereq analyzers
# (CheckConflictAgainstOHWithDetail, CheckSystemSpace, CheckApplicable) + lsinventory.
# Never applies/rolls back anything. Actual conflict RESOLUTION is TIER 3 ->
# references/runbooks.md#patch-conflict.
#
# Usage:
#   patch_conflict_check.ps1 --oracle-home DIR --patch-dir DIR
# Exit codes: 0 ok (conflicts reported as findings, not errors), 2 usage, 3 precheck, 1 opatch error.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$Skill = 'patching'
$Task  = 'patch-conflict-check-l1'
$Tier  = 'T1'

$OracleHomeArg = if ($env:ORACLE_HOME) { $env:ORACLE_HOME } else { '' }
$PatchDir = ''

function Show-Usage {
    Write-Output @'
Usage: patch_conflict_check.ps1 --oracle-home DIR --patch-dir DIR
  --oracle-home DIR   ORACLE_HOME the patch would be applied to (default $env:ORACLE_HOME).
  --patch-dir DIR     Directory of the UNZIPPED candidate patch.
  --help              Show this help.
Read-only (T1): runs opatch prereq analyzers only. Never applies/rolls back a patch.
'@
}

for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '--oracle-home' { $OracleHomeArg = $Args[$i + 1]; $i++ }
        '--patch-dir'   { $PatchDir = $Args[$i + 1]; $i++ }
        '--help'        { Show-Usage; exit $script:EX_OK }
        '-h'            { Show-Usage; exit $script:EX_OK }
    }
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only opatch conflict/prereq analysis'

$opatchExe = $null
if ($OracleHomeArg) {
    $cand = Join-Path $OracleHomeArg 'OPatch/opatch.bat'
    if (-not (Test-Path $cand)) { $cand = Join-Path $OracleHomeArg 'OPatch/opatch' }
    if (Test-Path $cand) { $opatchExe = $cand }
}
if (-not $opatchExe) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK; home = $(if ($OracleHomeArg) { $OracleHomeArg } else { 'unset' }) } -Msg 'opatch not found under ORACLE_HOME/OPatch'
    exit $script:EX_PRECHECK
}
if (-not $PatchDir -or -not (Test-Path $PatchDir -PathType Container)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK; patch_dir = $(if ($PatchDir) { $PatchDir } else { 'unset' }) } -Msg 'patch directory missing; unzip the patch first'
    exit $script:EX_PRECHECK
}

$env:ORACLE_HOME = $OracleHomeArg
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ home = $OracleHomeArg; patch_dir = $PatchDir } -Msg 'running read-only opatch prereq analyzers'

function Invoke-OPatch { param([string[]]$OpArgs)
    $out = & $opatchExe @OpArgs 2>&1
    $script:LastOpatchRc = $LASTEXITCODE
    return ($out | Out-String)
}

[Console]::Error.WriteLine('=== opatch version ===')
(Invoke-OPatch @('version')) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

[Console]::Error.WriteLine("=== CheckConflictAgainstOHWithDetail (patch dir: $PatchDir) ===")
$conflictOut = Invoke-OPatch @('prereq', 'CheckConflictAgainstOHWithDetail', '-phBaseDir', $PatchDir)
$rcConf = $script:LastOpatchRc
$conflictOut | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

[Console]::Error.WriteLine('=== CheckSystemSpace ===')
(Invoke-OPatch @('prereq', 'CheckSystemSpace', '-phBaseDir', $PatchDir)) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

[Console]::Error.WriteLine('=== CheckApplicable ===')
(Invoke-OPatch @('prereq', 'CheckApplicable', '-phBaseDir', $PatchDir)) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

[Console]::Error.WriteLine('=== lsinventory (current home patch set) ===')
(Invoke-OPatch @('lsinventory')) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

$conflicts = 0
if ($conflictOut -match '(?i)conflict|are not compatible|Prereq .* failed|patches .* conflict') { $conflicts = 1 }
$passed = 0
if ($conflictOut -match '(?i)Prereq .* passed|passes') { $passed = 1 }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'patch_conflicts_detected' -Value "$conflicts"

if ($rcConf -ne 0 -and $conflicts -eq 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "opatch prereq analyzer returned $rcConf (see output)"
    exit $script:EX_GENERAL
}

if ($conflicts -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'patch_conflict'; patch_dir = $PatchDir } -Msg 'CONFLICT detected; DO NOT apply. Resolve via runbook #patch-conflict (rollback/merge/MLR/napply)'
    [Console]::Error.WriteLine('')
    [Console]::Error.WriteLine('FINDING: patch conflict detected. Resolution is TIER 3 (human + approval token):')
    [Console]::Error.WriteLine('  references/runbooks.md#patch-conflict')
} elseif ($passed -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'none' } -Msg 'no conflicts; prereq checks passed (still apply via the patch runbook/OPatchAuto, never auto)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'indeterminate' } -Msg 'analyzer output did not clearly pass/conflict; review output above manually'
}

exit $script:EX_OK
