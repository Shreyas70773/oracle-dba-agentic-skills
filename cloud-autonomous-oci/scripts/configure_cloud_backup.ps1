<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  configure_cloud_backup.ps1 - Configure managed cloud backup for an OCI database.
  Reversible (retention can be changed back), low blast-radius (no data destroyed),
  dry-run by default, fully logged, with a control-plane postcheck. Behaviour-equivalent
  to configure_cloud_backup.sh.

  Supports two targets via -Target:
    adb       Autonomous Database: set automatic-backup retention (days) via
              `oci db autonomous-database update --backup-retention-period-in-days`.
    base-db   Base Database (managed auto backups): set the database's auto-backup
              window/retention via `oci db database update` with a db-backup-config JSON
              (autoBackupEnabled + recoveryWindowInDays).

  IDEMPOTENT: reads current retention first; if it already matches desired -> noop, exit 0.

  SECRETS: none. OCI auth = host OCI CLI config / instance principal; never passed here.
  This is CLOUD-managed backup config (on-prem RMAN/scheduled-backup wrappers live in the
  backup-and-recovery skill).

  Runs against OCI for both 19c and 23ai databases.

.PARAMETER Target        adb | base-db. Required.
.PARAMETER RetentionDays Desired retention in days (default 30).
.PARAMETER AdbOcid       Autonomous DB OCID (for -Target adb; or env ODB_ADB_OCID).
.PARAMETER DatabaseOcid  Base DB database OCID (for -Target base-db; or env ODB_BDB_DATABASE_OCID).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [ValidateSet('adb','base-db')][string]$Target,
    [int]$RetentionDays  = $(if ($env:ODB_BACKUP_RETENTION) { [int]$env:ODB_BACKUP_RETENTION } else { 30 }),
    [string]$AdbOcid     = $env:ODB_ADB_OCID,
    [string]$DatabaseOcid = $env:ODB_BDB_DATABASE_OCID,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'cloud-oci'
$Task  = 'configure-cloud-backup'
$Tier  = 'T2'

$OciBin = if ($env:ODB_OCI_BIN) { $env:ODB_OCI_BIN } else { 'oci' }

function Show-Usage {
    Write-Host "Usage: configure_cloud_backup.ps1 -Target adb|base-db [-DryRun|-Execute] [-RetentionDays N]"
    Write-Host "          [-AdbOcid OCID] [-DatabaseOcid OCID]"
    Write-Host "  -DryRun (DEFAULT) print the update plan; change nothing."
    Write-Host "  -Execute          apply the retention change if it differs from current (idempotent)."
    Write-Host "Secrets: none. OCI auth comes from the host OCI CLI config / instance principal."
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OCI cloud backup configuration ; --dry-run default, --execute to act'
Require-DryRun -Argv $argv

try {
    Assert-NoPlaintextSecret -Args @($AdbOcid, $DatabaseOcid)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext-credential pattern in an argument'
    exit $script:EX_SECRET
}

if (-not $Target) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg '--target must be adb|base-db'
    Show-Usage; exit $script:EX_USAGE
}
if ($Target -eq 'adb' -and -not $AdbOcid) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg '--target adb requires -AdbOcid (or ODB_ADB_OCID)'
    Show-Usage; exit $script:EX_USAGE
}
if ($Target -eq 'base-db' -and -not $DatabaseOcid) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg '--target base-db requires -DatabaseOcid (or ODB_BDB_DATABASE_OCID)'
    Show-Usage; exit $script:EX_USAGE
}
if ($RetentionDays -le 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg '-RetentionDays must be a positive integer'
    exit $script:EX_USAGE
}

if (-not (Get-Command $OciBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg "OCI CLI '$OciBin' not found"
    exit $script:EX_CONNECT
}

# --- Read current retention (idempotency probe) ------------------------------
function Get-CurrentRetention {
    try {
        if ($Target -eq 'adb') {
            $s = & $OciBin db autonomous-database get --autonomous-database-id $AdbOcid `
                    --query 'data."backup-retention-period-in-days"' --raw-output 2>$null
        } else {
            $s = & $OciBin db database get --database-id $DatabaseOcid `
                    --query 'data."db-backup-config"."recovery-window-in-days"' --raw-output 2>$null
        }
        return ($s | Out-String).Trim()
    } catch { return '' }
}

$cur = Get-CurrentRetention
if ($cur -and $cur -eq "$RetentionDays") {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ target = $Target; retention_days = $RetentionDays } -Msg "retention already $RetentionDays days; idempotent no-op"
    [Console]::Error.WriteLine("[noop] $Target backup retention already $RetentionDays days. Nothing to do.")
    exit $script:EX_OK
}

# Build the update argument array.
if ($Target -eq 'adb') {
    $updateArgs = @(
        'db','autonomous-database','update',
        '--autonomous-database-id', $AdbOcid,
        '--backup-retention-period-in-days', "$RetentionDays",
        '--force',
        '--wait-for-state', 'AVAILABLE'
    )
} else {
    $cfg = '{"autoBackupEnabled": true, "recoveryWindowInDays": ' + $RetentionDays + '}'
    $updateArgs = @(
        'db','database','update',
        '--database-id', $DatabaseOcid,
        '--db-backup-config', $cfg,
        '--force',
        '--wait-for-state', 'AVAILABLE'
    )
}

if ($script:ODB_DRY_RUN) {
    $shown = if ($cur) { $cur } else { '<unknown>' }
    [Console]::Error.WriteLine("[dry-run] current retention: $shown days -> desired: $RetentionDays days")
    [Console]::Error.WriteLine('[dry-run] Would run:')
    [Console]::Error.WriteLine("  $OciBin $($updateArgs -join ' ')")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ target = $Target; current = $(if ($cur) { $cur } else { 'unknown' }); desired = $RetentionDays } `
        -Msg 'dry-run: printed backup-config update plan; changed nothing'
    exit $script:EX_OK
}

# --- Execute path ------------------------------------------------------------
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ target = $Target; current = $(if ($cur) { $cur } else { 'unknown' }); desired = $RetentionDays } `
    -Msg 'updating cloud backup retention'

$out = & $OciBin @updateArgs 2>&1
$rc  = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; rc = $rc } -Msg 'backup-config update failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "retention now $RetentionDays days" -ScriptBlock {
    $s = Get-CurrentRetention
    if ($s -ne "$RetentionDays") { throw "update ran but retention not $RetentionDays (got $s)" }
}
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK } -Msg "update ran but retention not $RetentionDays"
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'backup_retention_days' -Value "$RetentionDays"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ target = $Target; retention_days = $RetentionDays } -Msg 'cloud backup retention configured'
exit $script:EX_OK
