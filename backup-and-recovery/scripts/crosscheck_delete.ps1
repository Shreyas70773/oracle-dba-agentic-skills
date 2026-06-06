<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | crosscheck + DELETE OBSOLETE/EXPIRED within retention ; -DryRun preview (default) ; -Execute to act

.DESCRIPTION
  Crosscheck & delete obsolete/expired (L2). Reconciles the RMAN repository with
  physical backups (CROSSCHECK), then DELETEs only OBSOLETE (beyond CONFIGURED
  retention) and/or EXPIRED (records whose file is gone) backups. Reversible/low
  blast-radius. Behaviour-equivalent to crosscheck_delete.sh.

  HARD SAFETY RULES (enforced):
    * -DryRun is the DEFAULT: runs CROSSCHECK + REPORT/LIST only, previews DELETE,
      removes NOTHING.
    * Deletion happens ONLY with -Execute and is always DELETE NOPROMPT, scoped to
      OBSOLETE/EXPIRED WITHIN the configured policy.
    * DELETE FORCE is NEVER issued. -Force is REFUSED (T3) and points at the runbook.

  Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent: nothing obsolete/
  expired => outcome=noop, exit 0. Uses wallet-backed RMAN connection only.

.PARAMETER Scope     obsolete | expired | both (default both)
.PARAMETER Device    disk | sbt | all (default all)
.PARAMETER Redundancy            Override to REDUNDANCY N (else CONFIGURED policy).
.PARAMETER RecoveryWindowDays    Override to RECOVERY WINDOW OF N DAYS.
.PARAMETER Execute   Perform crosscheck + DELETE NOPROMPT (default preview only).
.PARAMETER DryRun    Force preview (default).
.PARAMETER Force     Refused: DELETE FORCE is T3 (see runbook).
#>
# TIER: T2 | REVERSIBLE | crosscheck + delete obsolete/expired within retention
[CmdletBinding()]
param(
    [ValidateSet('obsolete', 'expired', 'both')][string]$Scope = 'both',
    [ValidateSet('disk', 'sbt', 'all')][string]$Device = 'all',
    [int]$Redundancy = 0,
    [int]$RecoveryWindowDays = 0,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Force,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill   = 'backup'
$Task    = 'crosscheck-prune-l2'
$Tier    = 'T2'
$Runbook = 'references/runbooks.md#delete-force'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: crosscheck_delete.ps1 [-Scope obsolete|expired|both] [-Device disk|sbt|all]"
    Write-Host "       [-Redundancy N | -RecoveryWindowDays N] [-Execute] [-DryRun]"
    Write-Host "  SAFETY: deletes only OBSOLETE/EXPIRED within retention; never DELETE FORCE."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'crosscheck + delete obsolete/expired within retention'

if ($Force) {
    # DELETE FORCE is T3. Refuse and emit the runbook pointer.
    Require-ApprovalToken -Skill $Skill -Task $Task -RunbookPath $Runbook -Token '' | Out-Null
    exit $script:EX_APPROVAL
}

if ($Redundancy -gt 0 -and $RecoveryWindowDays -gt 0) {
    Write-Host 'ERROR: choose at most one of -Redundancy / -RecoveryWindowDays'; exit $script:EX_USAGE
}

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# CROSSCHECK clauses by device scope.
$cc = switch ($Device) {
    'disk' { 'CROSSCHECK BACKUP DEVICE TYPE DISK; CROSSCHECK ARCHIVELOG ALL;' }
    'sbt'  { 'CROSSCHECK BACKUP DEVICE TYPE SBT;' }
    'all'  { 'CROSSCHECK BACKUP; CROSSCHECK COPY; CROSSCHECK ARCHIVELOG ALL;' }
}

# OBSOLETE selector: explicit override else CONFIGURED policy (empty string).
$sel = ''
if ($Redundancy -gt 0)         { $sel = "REDUNDANCY $Redundancy" }
elseif ($RecoveryWindowDays -gt 0) { $sel = "RECOVERY WINDOW OF $RecoveryWindowDays DAYS" }

function Build-Report {
    # -IncludeCrosscheck:$false (dry-run) omits CROSSCHECK so the preview changes
    # NOTHING (CROSSCHECK reconciles repository record status — reversible, but
    # still a write). The -Execute path includes CROSSCHECK.
    param([bool]$IncludeCrosscheck = $true)
    $rep = if ($IncludeCrosscheck) { $cc } else { '' }
    if ($Scope -in @('expired', 'both'))  { $rep += ' LIST EXPIRED BACKUP; LIST EXPIRED ARCHIVELOG ALL;' }
    if ($Scope -in @('obsolete', 'both')) {
        if ($sel) { $rep += " REPORT OBSOLETE $sel;" } else { $rep += ' REPORT OBSOLETE;' }
    }
    return "RUN { $rep }"
}
function Build-Delete {
    $del = $cc
    if ($Scope -in @('expired', 'both'))  { $del += ' DELETE NOPROMPT EXPIRED BACKUP; DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;' }
    if ($Scope -in @('obsolete', 'both')) {
        if ($sel) { $del += " DELETE NOPROMPT OBSOLETE $sel;" } else { $del += ' DELETE NOPROMPT OBSOLETE;' }
    }
    return "RUN { $del }"
}

function Invoke-RmanTarget([string]$ScriptText) {
    if (-not (Get-Command rman -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_CONNECT } -Msg 'rman binary not found'
        $script:RmanRc = $script:EX_CONNECT; return ''
    }
    $target = if ($env:ODB_RMAN_TARGET) { $env:ODB_RMAN_TARGET } else { '/' }
    if ($target -match '.+/.+@' -or $target -match '(?i)password=') {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_SECRET } -Msg 'refused plaintext RMAN target'
        $script:RmanRc = $script:EX_SECRET; return ''
    }
    $rmanInput = "$ScriptText`nEXIT;`n"
    $out = $rmanInput | & rman target $target 2>&1
    $script:RmanRc = $LASTEXITCODE
    if ($null -eq $script:RmanRc) { $script:RmanRc = 0 }
    return (($out | Out-String) | Invoke-OdbRedact | Out-String)
}

# Precheck: target reachable. Capture and act on Connect-Db's return code so an
# unreachable dba_ai_conn aborts at precheck (EX_PRECHECK), matching the .sh.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    # Connect-Db streams (redacted) output then returns its rc as the final value.
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

# Dry-run: REPORT/LIST only (no CROSSCHECK) so the preview changes NOTHING.
# Execute: include CROSSCHECK to reconcile record status before deleting.
$reportScript = Build-Report -IncludeCrosscheck (-not $script:ODB_DRY_RUN)
$deleteScript = Build-Delete

# Run the report first. Execute mode CROSSCHECKs (reconciles AVAILABLE/EXPIRED record
# status — reversible, deletes nothing) then REPORTs/LISTs; dry-run REPORTs/LISTs ONLY.
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
    -Extra @{ scope = $Scope; device = $Device } -Msg 'report preview (crosscheck only under -Execute)'
$previewText = Invoke-RmanTarget $reportScript
$prc = $script:RmanRc
Write-Output $previewText
if ($prc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $prc } -Msg 'crosscheck/report failed'
    exit $prc
}

# Idempotency: detect nothing to delete.
$nothingObsolete = ($previewText -match '(?i)no obsolete backups found')
$hasExpired      = ($previewText -match 'EXPIRED')

$isNoop = $false
switch ($Scope) {
    'obsolete' { if ($nothingObsolete) { $isNoop = $true } }
    'expired'  { if (-not $hasExpired) { $isNoop = $true } }
    'both'     { if ($nothingObsolete -and -not $hasExpired) { $isNoop = $true } }
}
if ($isNoop) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ scope = $Scope } -Msg 'nothing obsolete/expired to delete; idempotent no-op'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] Crosscheck+report shown above. Would DELETE (NOPROMPT, within retention) via:')
    [Console]::Error.WriteLine("  rman target <wallet alias or '/'>")
    [Console]::Error.WriteLine("  $deleteScript")
    [Console]::Error.WriteLine("Pass -Execute to perform the deletion. (DELETE FORCE is NOT used; that is T3 - see $($Runbook).)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ scope = $Scope; device = $Device } -Msg 'preview only; -Execute to delete obsolete/expired'
    exit $script:EX_OK
}

# -Execute path.
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ scope = $Scope; device = $Device } -Msg "deleting obsolete/expired within retention: $deleteScript"
$delText = Invoke-RmanTarget $deleteScript
$drc = $script:RmanRc
Write-Output $delText
if ($drc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $drc } -Msg 'delete obsolete/expired failed'
    exit $drc
}

$deletedN = $null
$m = [regex]::Match($delText, '(?i)Deleted (\d+) objects')
if ($m.Success) { $deletedN = $m.Groups[1].Value }
if ($deletedN) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'deleted_objects' -Value $deletedN }

# Postcheck (OBSOLETE scope): re-report; nothing OBSOLETE should remain.
if ($Scope -in @('obsolete', 'both')) {
    $recheck = if ($sel) { "RUN { REPORT OBSOLETE $sel; }" } else { 'RUN { REPORT OBSOLETE; }' }
    $rechkText = Invoke-RmanTarget $recheck
    if ($rechkText -match '(?i)no obsolete backups found') {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ check = 'no obsolete remaining' } -Msg 'postcheck passed'
    } else {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_POSTCHECK } -Msg 'obsolete backups still present after delete'
        exit $script:EX_POSTCHECK
    }
}

# Postcheck (EXPIRED scope): re-list EXPIRED; nothing should remain EXPIRED after
# DELETE EXPIRED. Verifies an expired-only delete (previously not postchecked).
if ($Scope -in @('expired', 'both')) {
    $expRechkText = Invoke-RmanTarget 'RUN { LIST EXPIRED BACKUP; LIST EXPIRED ARCHIVELOG ALL; }'
    if ($expRechkText -match 'EXPIRED') {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_POSTCHECK } -Msg 'expired records still present after delete'
        exit $script:EX_POSTCHECK
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ check = 'no expired remaining' } -Msg 'postcheck passed'
}

$deletedDisplay = if ($deletedN) { $deletedN } else { 'unknown' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ scope = $Scope; deleted = $deletedDisplay } -Msg 'crosscheck+delete complete'
exit $script:EX_OK
