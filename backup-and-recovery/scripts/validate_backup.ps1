<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | non-destructive backup validation ; --dry-run preview (default) ; --execute to run

.DESCRIPTION
  Backup validation (L2). Runs RMAN RESTORE ... VALIDATE and/or VALIDATE BACKUPSET.
  These read backups and verify they are restorable / not corrupt; they make NO
  changes to the database or the backups (nothing is actually restored). Classified
  T2 because they are I/O-intensive, so they follow the dry-run-default contract:
  with no flags the script PRINTS the exact RMAN it would run; -Execute performs it.

  Runs on Oracle 19c and 23ai, Enterprise Edition. Behaviour-equivalent to
  validate_backup.sh. Idempotent: validation has no side effects.

  Secrets: RMAN connects to the target via the wallet (ODB_RMAN_TARGET alias or OS
  auth '/'); never pass user/pass. SYS not used.

.PARAMETER Mode        database | spfile | controlfile | backupset (default database)
.PARAMETER CheckLogical Add CHECK LOGICAL.
.PARAMETER Tag          Restrict backupset validation to this RMAN tag.
.PARAMETER Execute      Actually run validation (default is dry-run preview only).
.PARAMETER DryRun       Force preview mode (default).
#>
# TIER: T2 | REVERSIBLE | non-destructive validation; -Execute to run
[CmdletBinding()]
param(
    [ValidateSet('database', 'spfile', 'controlfile', 'backupset')]
    [string]$Mode = 'database',
    [switch]$CheckLogical,
    [string]$Tag = '',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'backup'
$Task  = 'validate-backup-l2'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: validate_backup.ps1 [-Mode database|spfile|controlfile|backupset] [-CheckLogical] [-Tag T] [-Execute]"
    Write-Host "  NON-DESTRUCTIVE. Default is dry-run preview. Uses wallet-backed RMAN connection only."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'non-destructive validation; -Execute to run'

# Translate switches to the shared dry-run contract args.
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Tag -match '.+/.+@' -or $Tag -match '(?i)password=') {
    Write-Host 'ERROR: secret-like -Tag rejected' ; exit $script:EX_SECRET
}

$chk = if ($CheckLogical) { ' CHECK LOGICAL' } else { '' }

switch ($Mode) {
    'database'    { $rmanCmd = "RESTORE DATABASE VALIDATE$chk;" }
    'spfile'      { $rmanCmd = 'RESTORE SPFILE VALIDATE;' }
    'controlfile' { $rmanCmd = 'RESTORE CONTROLFILE VALIDATE;' }
    'backupset'   {
        if ($Tag) { $rmanCmd = "VALIDATE$chk BACKUPSET TAG '$Tag';" }
        else      { $rmanCmd = "VALIDATE$chk BACKUP;" }
    }
}
$rmanScript = "RUN { $rmanCmd }"

function Invoke-RmanTarget([string]$ScriptText) {
    if (-not (Get-Command rman -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_CONNECT } -Msg 'rman binary not found'
        return $script:EX_CONNECT
    }
    $target = if ($env:ODB_RMAN_TARGET) { $env:ODB_RMAN_TARGET } else { '/' }
    if ($target -match '.+/.+@' -or $target -match '(?i)password=') {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_SECRET } -Msg 'refused plaintext RMAN target'
        return $script:EX_SECRET
    }
    $rmanInput = "$ScriptText`nEXIT;`n"
    $out = $rmanInput | & rman target $target 2>&1
    $script:RmanRc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    return $script:RmanRc
}

# Precheck: target instance reachable (read-only probe via dba_ai_conn).
# Capture Connect-Db's return code and throw on failure so an unreachable
# dba_ai_conn aborts at precheck (EX_PRECHECK), matching the .sh behaviour.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    # Connect-Db streams (redacted) output then returns its rc as the final value.
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Would run RMAN validation (non-destructive, no restore):")
    [Console]::Error.WriteLine("  rman target <wallet-resolved alias or '/'>")
    [Console]::Error.WriteLine("  $rmanScript")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ mode = $Mode; check_logical = [int]$CheckLogical.IsPresent } -Msg 'preview only; pass -Execute to validate'
    exit $script:EX_OK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ mode = $Mode; check_logical = [int]$CheckLogical.IsPresent } -Msg "starting RMAN $rmanScript"

$valOut = Invoke-RmanTarget $rmanScript
$rc = $script:RmanRc
if ($null -eq $rc) { $rc = 0 }
$valText = ($valOut | Out-String)
Write-Output $valText

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc; mode = $Mode } -Msg 'RMAN validation reported errors'
    exit $rc
}

if ($valText -match '(?i)validation failed|corrupt|ORA-19[0-9]{3}') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK; mode = $Mode } -Msg 'validation output indicates corruption/failure'
    exit $script:EX_POSTCHECK
}

# Postcheck: no recorded block corruption after validate.
$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'no recorded block corruption' -ScriptBlock {
    $out = Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT COUNT(*) AS c FROM v$database_block_corruption;'
    $txt = ($out | Out-String)
    if ($txt -notmatch '(^|\s)0(\s|$)') { throw 'corruption recorded' }
}
if ($post -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK } -Msg 'block corruption recorded after validate'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'validate_mode_ok' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ mode = $Mode } -Msg 'backup validation completed clean'
exit $script:EX_OK
