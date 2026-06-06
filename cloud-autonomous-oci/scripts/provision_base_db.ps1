<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  provision_base_db.ps1 - Provision an OCI Base Database Service DB system (VM shape) via
  the OCI CLI. Reversible (the DB system can be terminated), low blast-radius (a NEW
  resource only), dry-run by default, fully logged, with an OCI control-plane postcheck.
  Behaviour-equivalent to provision_base_db.sh.

    -DryRun (DEFAULT) print the exact `oci db system launch` plan; change nothing.
    -Execute          launch the DB system (idempotent: NO-OP if a DB system with the same
                      display name already exists non-TERMINATED in the compartment), then
                      wait for AVAILABLE and postcheck the state.

  IDEMPOTENT: lists DB systems in the compartment and matches the display name; a non-
  TERMINATED match -> outcome=noop, exit 0 (no second launch).

  SECRETS: the SYS/admin password is NEVER passed on argv/env/file. The OCI CLI reads it
  from an OCI Vault secret reference: set ODB_BDB_PASSWORD_SECRET_OCID (or
  -PasswordSecretOcid) to a Vault secret OCID; the script passes --admin-password-secret-id
  (wallet/Vault-resolved). SSH public key is supplied via ODB_BDB_SSH_PUBKEY_FILE /
  -SshPubKeyFile (a *.pub file path - public key only). If the password secret is unset in
  -Execute mode the script STOPS with EX_SECRET (8).

  Runs against OCI Base DB for both 19c and 23ai.

.PARAMETER CompartmentOcid      Target compartment OCID (or env ODB_COMPARTMENT_OCID). Required.
.PARAMETER DisplayName          DB system display name (or env ODB_BDB_DISPLAY_NAME). Required.
.PARAMETER DbName               Database name (or env ODB_BDB_DBNAME). Required.
.PARAMETER AvailabilityDomain   AD (or env ODB_BDB_AD). Required.
.PARAMETER SubnetOcid           Subnet OCID (or env ODB_BDB_SUBNET_OCID). Required.
.PARAMETER Hostname             Host name prefix (or env ODB_BDB_HOSTNAME). Required.
.PARAMETER Shape                DB system shape (default VM.Standard2.2).
.PARAMETER CpuCoreCount         CPU core count (default 2).
.PARAMETER Edition              Database edition (default ENTERPRISE_EDITION).
.PARAMETER DbVersion            e.g. 19.0.0.0 | 23.0.0.0 (default 19.0.0.0).
.PARAMETER StorageGb            Initial data storage GB (default 256).
.PARAMETER License              LICENSE_INCLUDED|BRING_YOUR_OWN_LICENSE (default BYOL).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$CompartmentOcid    = $env:ODB_COMPARTMENT_OCID,
    [string]$DisplayName        = $env:ODB_BDB_DISPLAY_NAME,
    [string]$DbName             = $env:ODB_BDB_DBNAME,
    [string]$AvailabilityDomain = $env:ODB_BDB_AD,
    [string]$SubnetOcid         = $env:ODB_BDB_SUBNET_OCID,
    [string]$Hostname           = $env:ODB_BDB_HOSTNAME,
    [string]$Shape              = $(if ($env:ODB_BDB_SHAPE) { $env:ODB_BDB_SHAPE } else { 'VM.Standard2.2' }),
    [int]$CpuCoreCount          = $(if ($env:ODB_BDB_CPU_CORES) { [int]$env:ODB_BDB_CPU_CORES } else { 2 }),
    [string]$Edition            = $(if ($env:ODB_BDB_EDITION) { $env:ODB_BDB_EDITION } else { 'ENTERPRISE_EDITION' }),
    [string]$DbVersion          = $(if ($env:ODB_BDB_DBVERSION) { $env:ODB_BDB_DBVERSION } else { '19.0.0.0' }),
    [int]$StorageGb             = $(if ($env:ODB_BDB_STORAGE_GB) { [int]$env:ODB_BDB_STORAGE_GB } else { 256 }),
    [ValidateSet('LICENSE_INCLUDED','BRING_YOUR_OWN_LICENSE')][string]$License = $(if ($env:ODB_BDB_LICENSE) { $env:ODB_BDB_LICENSE } else { 'BRING_YOUR_OWN_LICENSE' }),
    [string]$PasswordSecretOcid = $env:ODB_BDB_PASSWORD_SECRET_OCID,
    [string]$SshPubKeyFile      = $env:ODB_BDB_SSH_PUBKEY_FILE,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'cloud-oci'
$Task  = 'provision-base-db'
$Tier  = 'T2'

$OciBin = if ($env:ODB_OCI_BIN) { $env:ODB_OCI_BIN } else { 'oci' }

function Show-Usage {
    Write-Host "Usage: provision_base_db.ps1 [-DryRun|-Execute] [-CompartmentOcid OCID] [-DisplayName NAME]"
    Write-Host "          [-DbName NAME] [-AvailabilityDomain AD] [-SubnetOcid OCID] [-Hostname PREFIX]"
    Write-Host "          [-Shape SHAPE] [-CpuCoreCount N] [-Edition EDITION] [-DbVersion VER] [-StorageGb N]"
    Write-Host "  -DryRun (DEFAULT) print the launch plan; change nothing."
    Write-Host "  -Execute          launch the DB system if it does not already exist (idempotent by display name)."
    Write-Host "Secrets: SYS/admin password comes from an OCI Vault secret (ODB_BDB_PASSWORD_SECRET_OCID),"
    Write-Host "SSH public key from ODB_BDB_SSH_PUBKEY_FILE (*.pub only). Never plaintext on argv/env/file."
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OCI Base Database provisioning ; --dry-run default, --execute to act'
Require-DryRun -Argv $argv

try {
    Assert-NoPlaintextSecret -Args @($CompartmentOcid, $DisplayName, $DbName, $SubnetOcid, $PasswordSecretOcid)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext-credential pattern in an argument'
    exit $script:EX_SECRET
}

foreach ($pair in @(
        @{k='compartment';v=$CompartmentOcid}, @{k='display-name';v=$DisplayName},
        @{k='db-name';v=$DbName}, @{k='availability-domain';v=$AvailabilityDomain},
        @{k='subnet-ocid';v=$SubnetOcid}, @{k='hostname';v=$Hostname})) {
    if (-not $pair.v) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_USAGE } -Msg "missing required input: $($pair.k)"
        Show-Usage
        exit $script:EX_USAGE
    }
}

if (-not (Get-Command $OciBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg "OCI CLI '$OciBin' not found"
    exit $script:EX_CONNECT
}

# --- Idempotency probe: does a DB system with this display name already exist? ----
function Get-ExistingState {
    $q = "data[?`"lifecycle-state`"!='TERMINATED'] | [0].`"lifecycle-state`""
    try {
        $s = & $OciBin db system list --compartment-id $CompartmentOcid `
                --display-name $DisplayName --query $q --raw-output 2>$null
        return ($s | Out-String).Trim()
    } catch { return '' }
}

$state = Get-ExistingState
if ($state -and $state -ne 'null') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ existing_state = $state; display_name = $DisplayName } -Msg 'DB system already exists; idempotent no-op'
    [Console]::Error.WriteLine("[noop] DB system '$DisplayName' already exists (state=$state). Nothing to do.")
    exit $script:EX_OK
}

# Build the launch argument array.
$launchArgs = @(
    'db','system','launch',
    '--compartment-id', $CompartmentOcid,
    '--display-name', $DisplayName,
    '--availability-domain', $AvailabilityDomain,
    '--subnet-id', $SubnetOcid,
    '--shape', $Shape,
    '--hostname', $Hostname,
    '--cpu-core-count', "$CpuCoreCount",
    '--database-edition', $Edition,
    '--db-name', $DbName,
    '--db-version', $DbVersion,
    '--initial-data-storage-size-in-gb', "$StorageGb",
    '--license-model', $License,
    '--node-count', '1',
    '--wait-for-state', 'AVAILABLE'
)
if ($SshPubKeyFile -and (Test-Path -LiteralPath $SshPubKeyFile)) {
    $launchArgs += @('--ssh-authorized-keys-file', $SshPubKeyFile)
}
if ($PasswordSecretOcid) {
    $launchArgs += @('--admin-password-secret-id', $PasswordSecretOcid)
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] Would run (admin password resolved from OCI Vault secret, never shown):')
    [Console]::Error.WriteLine("  $OciBin $($launchArgs -join ' ')")
    if (-not $PasswordSecretOcid) {
        [Console]::Error.WriteLine('[dry-run] NOTE: ODB_BDB_PASSWORD_SECRET_OCID is unset; -Execute will STOP (EX_SECRET) until a wallet/Vault secret is provided.')
    }
    if (-not $SshPubKeyFile) {
        [Console]::Error.WriteLine('[dry-run] NOTE: ODB_BDB_SSH_PUBKEY_FILE is unset; supply a *.pub file path so the launch includes an SSH key.')
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ display_name = $DisplayName; shape = $Shape; cores = $CpuCoreCount; edition = $Edition; db_version = $DbVersion } `
        -Msg 'dry-run: printed DB system launch plan; changed nothing'
    exit $script:EX_OK
}

# --- Execute path ------------------------------------------------------------
if (-not $PasswordSecretOcid) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'refusing to launch DB system without a wallet/Vault SYS-password secret (set ODB_BDB_PASSWORD_SECRET_OCID)'
    exit $script:EX_SECRET
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ display_name = $DisplayName; shape = $Shape; cores = $CpuCoreCount } `
    -Msg 'launching Base Database DB system (waiting for AVAILABLE)'

$out = & $OciBin @launchArgs 2>&1
$rc  = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; rc = $rc } -Msg 'DB system launch failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'DB system lifecycle AVAILABLE' -ScriptBlock {
    $s = Get-ExistingState
    if ($s -ne 'AVAILABLE') { throw "DB system launched but not AVAILABLE (state=$s)" }
}
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK } -Msg 'DB system launched but not AVAILABLE'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'base_db_provisioned' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ display_name = $DisplayName } -Msg 'Base Database DB system provisioned and AVAILABLE'
exit $script:EX_OK
