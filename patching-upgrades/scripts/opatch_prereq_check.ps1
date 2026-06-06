# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to run the checks
#
# opatch_prereq_check.ps1 - OPatch prerequisite & conflict analysis for an Oracle RU
# (or one-off) patch BEFORE any apply. Behaviour-equivalent to opatch_prereq_check.sh.
# NEVER applies a patch (apply/rollback are TIER 3 runbooks). Runs only read/analyze
# OPatch verbs (version, lsinventory, prereq CheckConflictAgainstOHWithDetail,
# CheckPatchApplicableOnCurrentPlatform, CheckSystemSpace) and emits a GO/NO-GO verdict.
# Mechanism: script (OS/host; OPatch binary cannot go through SQLcl MCP).
#
#   --dry-run (DEFAULT) print the exact OPatch commands that WOULD run; touch nothing.
#   --execute           run the analyze/prereq verbs and produce the verdict.
#
# Idempotent: read-only analysis; re-running yields the same verdict, changes no state.
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_ORACLE_HOME, ODB_PATCH_DIR, ODB_PATCH_ID, ODB_OPATCH_BIN (default $OH\OPatch\opatch.bat),
#   ODB_MIN_SPACE_MB (default 10240).
# 19c & 23ai: OPatch verbs identical; 23ai ships a newer OPatch. See references/version-notes.md.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'patching'
$Task  = 'opatch-prereq'
$Tier  = 'T2'

$OracleHome = if ($env:ODB_ORACLE_HOME) { $env:ODB_ORACLE_HOME } elseif ($env:ORACLE_HOME) { $env:ORACLE_HOME } else { '' }
$PatchDir   = if ($env:ODB_PATCH_DIR) { $env:ODB_PATCH_DIR } else { '' }
$PatchId    = if ($env:ODB_PATCH_ID)  { $env:ODB_PATCH_ID }  else { '' }
$MinSpaceMb = if ($env:ODB_MIN_SPACE_MB) { [int]$env:ODB_MIN_SPACE_MB } else { 10240 }
$OpatchBin  = if ($env:ODB_OPATCH_BIN) { $env:ODB_OPATCH_BIN } else { '' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OPatch prereq/conflict analysis (no apply) ; --dry-run default, --execute to run'

foreach ($a in $Args) {
    if ($a -eq '-h' -or $a -eq '--help') {
        Write-Output 'Usage: opatch_prereq_check.ps1 [--dry-run|--execute]  (inputs via ODB_* env vars; see header)'
        exit $script:EX_OK
    }
}

Require-DryRun -Argv $Args | Out-Null

if (-not $OracleHome) {
    [Console]::Error.WriteLine('ERROR: ORACLE_HOME not set (set ORACLE_HOME or ODB_ORACLE_HOME).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'ORACLE_HOME unset'
    exit $script:EX_USAGE
}
if (-not $OpatchBin) { $OpatchBin = Join-Path $OracleHome 'OPatch/opatch.bat' }

# Defensive secret guard (OPatch needs none).
if ("$OracleHome$PatchDir$PatchId" -match '.+/.+@' -or "$OracleHome$PatchDir$PatchId" -match '(?i)password=') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in args'
    exit $script:EX_SECRET
}

function Get-CmdPlan {
    $plan = @(
        "`"$OpatchBin`" version -oh `"$OracleHome`"",
        "`"$OpatchBin`" lsinventory -oh `"$OracleHome`""
    )
    if ($PatchDir) {
        $plan += "`"$OpatchBin`" prereq CheckConflictAgainstOHWithDetail -ph `"$PatchDir`" -oh `"$OracleHome`""
        $plan += "`"$OpatchBin`" prereq CheckPatchApplicableOnCurrentPlatform -ph `"$PatchDir`""
        $plan += "`"$OpatchBin`" prereq CheckSystemSpace -ph `"$PatchDir`""
    }
    return $plan
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] ORACLE_HOME=$OracleHome  PATCH_DIR=$(if($PatchDir){$PatchDir}else{'<none>'})  PATCH_ID=$(if($PatchId){$PatchId}else{'<none>'})")
    [Console]::Error.WriteLine('[dry-run] The following OPatch analyze/prereq commands WOULD run (no apply, ever):')
    Get-CmdPlan | ForEach-Object { [Console]::Error.WriteLine("    $_") }
    [Console]::Error.WriteLine('[dry-run] A GO/NO-GO verdict is produced only on --execute.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ home = $OracleHome; patch = $(if($PatchId){$PatchId}else{'none'}) } -Msg 'dry-run: printed OPatch prereq plan; ran nothing'
    exit $script:EX_OK
}

# ---- execute ---------------------------------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'opatch present + ORACLE_HOME exists' -ScriptBlock {
    if (-not (Test-Path $OpatchBin)) { throw 'opatch missing' }
    if (-not (Test-Path $OracleHome)) { throw 'oracle home missing' }
}
if ($pc -ne 0) {
    [Console]::Error.WriteLine("ERROR: opatch not found at '$OpatchBin' or ORACLE_HOME missing.")
    exit $script:EX_PRECHECK
}

function Invoke-Opatch {
    param([string]$Label, [string[]]$OpatchArgs)
    [Console]::Error.WriteLine("----- opatch $Label -----")
    $out = & $OpatchBin @OpatchArgs 2>&1
    $rc  = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    return @{ rc = $rc; out = ($out | Out-String) }
}

$Verdict   = 'GO'
$Conflicts = 'unknown'
$SpaceOk   = 'unknown'

Invoke-Opatch -Label 'version' -OpatchArgs @('version', '-oh', $OracleHome) | Out-Null
$lsi = Invoke-Opatch -Label 'lsinventory' -OpatchArgs @('lsinventory', '-oh', $OracleHome)
if ($lsi.rc -ne 0) {
    $Verdict = 'NO-GO'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'lsinventory failed (inventory may be corrupt/locked)'
}

if ($PatchDir) {
    if (-not (Test-Path $PatchDir)) {
        [Console]::Error.WriteLine("ERROR: ODB_PATCH_DIR '$PatchDir' does not exist.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'patch dir missing'
        exit $script:EX_USAGE
    }
    $cf = Invoke-Opatch -Label 'CheckConflictAgainstOHWithDetail' -OpatchArgs @('prereq', 'CheckConflictAgainstOHWithDetail', '-ph', $PatchDir, '-oh', $OracleHome)
    if ($cf.rc -eq 0 -and $cf.out -match '(?i)Prereq "checkConflictAgainstOHWithDetail" passed') { $Conflicts = 'none' }
    else { $Conflicts = 'present'; $Verdict = 'NO-GO' }

    $ap = Invoke-Opatch -Label 'CheckPatchApplicableOnCurrentPlatform' -OpatchArgs @('prereq', 'CheckPatchApplicableOnCurrentPlatform', '-ph', $PatchDir)
    if ($ap.rc -ne 0) { $Verdict = 'NO-GO' }

    $sp = Invoke-Opatch -Label 'CheckSystemSpace' -OpatchArgs @('prereq', 'CheckSystemSpace', '-ph', $PatchDir)
    if ($sp.rc -eq 0 -and $sp.out -match '(?i)passed') { $SpaceOk = 'yes' } else { $SpaceOk = 'no'; $Verdict = 'NO-GO' }
} else {
    [Console]::Error.WriteLine('[note] ODB_PATCH_DIR not set: ran inventory/version only (no conflict/space prereq).')
}

# Raw free-space cross-check on the ORACLE_HOME drive.
$homeFreeMb = $null
try {
    $drive = (Get-Item $OracleHome).PSDrive.Name
    $d = Get-PSDrive -Name $drive -ErrorAction Stop
    $homeFreeMb = [int]($d.Free / 1MB)
    if ($homeFreeMb -lt $MinSpaceMb) {
        [Console]::Error.WriteLine("WARN: ORACLE_HOME free space ${homeFreeMb}MB < required ${MinSpaceMb}MB.")
        $Verdict = 'NO-GO'
    }
} catch { }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'oh_free_mb' -Value "$(if ($null -ne $homeFreeMb) { $homeFreeMb } else { 'unknown' })"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ home = $OracleHome; patch = $(if($PatchId){$PatchId}else{'none'}); conflicts = $Conflicts; space_ok = $SpaceOk; verdict = $Verdict } -Msg 'OPatch prereq analysis complete'

[Console]::Error.WriteLine('================================================================')
[Console]::Error.WriteLine(" OPatch prereq VERDICT: $Verdict  (conflicts=$Conflicts space=$SpaceOk)")
[Console]::Error.WriteLine(' GO  => proceed to the apply RUNBOOK (references/runbooks.md#ru-apply)')
[Console]::Error.WriteLine(' NO-GO => resolve conflicts/space; do NOT apply. See runbook pre-flight.')
[Console]::Error.WriteLine('================================================================')

$verdictKnown = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'prereq verdict produced' -ScriptBlock {
    if ($Verdict -ne 'GO' -and $Verdict -ne 'NO-GO') { throw 'no verdict' }
}
if ($verdictKnown -ne 0) { exit $script:EX_POSTCHECK }

if ($Verdict -eq 'NO-GO') { exit $script:EX_PRECHECK }
exit $script:EX_OK
