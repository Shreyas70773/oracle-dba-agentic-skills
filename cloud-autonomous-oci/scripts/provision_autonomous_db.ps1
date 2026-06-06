<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  provision_autonomous_db.ps1 - Provision an Autonomous Database (ATP/ADW) in OCI via the
  OCI CLI. Reversible (an ADB can be terminated), low blast-radius (new resource only),
  dry-run by default, fully logged, with an OCI control-plane postcheck. Behaviour-
  equivalent to provision_autonomous_db.sh.

    -DryRun (DEFAULT) print the exact `oci db autonomous-database create` plan; change nothing.
    -Execute          create the ADB (idempotent: NO-OP if an ADB with the same display
                      name already exists non-TERMINATED in the compartment), then wait
                      for AVAILABLE and postcheck the lifecycle state.

  IDEMPOTENT: before creating, lists ADBs in the compartment and matches the display name.
  If a non-TERMINATED match exists, logs outcome=noop and exits 0 (no second create).

  SECRETS: the ADB ADMIN password is NEVER passed on argv/env/file. The OCI CLI reads it
  from an OCI Vault secret: set ODB_ADMIN_PASSWORD_SECRET_OCID (or -AdminPasswordSecretOcid)
  to a Vault secret OCID and the script passes --admin-password-secret-id (wallet-resolved).
  If unset in -Execute mode the script STOPS with EX_SECRET (8) rather than embedding a
  plaintext password.

  Runs against OCI for both 19c and 23ai ADB.

.PARAMETER CompartmentOcid   Target compartment OCID (or env ODB_COMPARTMENT_OCID). Required.
.PARAMETER DisplayName       Display name (or env ODB_ADB_DISPLAY_NAME). Required.
.PARAMETER DbName            DB name A-Z0-9 <=30 chars (or env ODB_ADB_DBNAME). Required.
.PARAMETER Workload          OLTP|DW|AJD|APEX (default OLTP -> ATP).
.PARAMETER Ecpu              ECPU count (default 2; min 2 on ECPU model).
.PARAMETER StorageGb         Storage GB (default 20).
.PARAMETER License           LICENSE_INCLUDED|BRING_YOUR_OWN_LICENSE (default BYOL).
.PARAMETER DbVersion         19c|23ai (default 23ai).
.PARAMETER Autoscale         true|false ECPU auto-scaling at create (default false).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$CompartmentOcid = $env:ODB_COMPARTMENT_OCID,
    [string]$DisplayName     = $env:ODB_ADB_DISPLAY_NAME,
    [string]$DbName          = $env:ODB_ADB_DBNAME,
    [ValidateSet('OLTP','DW','AJD','APEX')][string]$Workload = $(if ($env:ODB_ADB_WORKLOAD) { $env:ODB_ADB_WORKLOAD } else { 'OLTP' }),
    [int]$Ecpu               = $(if ($env:ODB_ADB_ECPU) { [int]$env:ODB_ADB_ECPU } else { 2 }),
    [int]$StorageGb          = $(if ($env:ODB_ADB_STORAGE_GB) { [int]$env:ODB_ADB_STORAGE_GB } else { 20 }),
    [ValidateSet('LICENSE_INCLUDED','BRING_YOUR_OWN_LICENSE')][string]$License = $(if ($env:ODB_ADB_LICENSE) { $env:ODB_ADB_LICENSE } else { 'BRING_YOUR_OWN_LICENSE' }),
    [ValidateSet('19c','23ai')][string]$DbVersion = $(if ($env:ODB_ADB_DBVERSION) { $env:ODB_ADB_DBVERSION } else { '23ai' }),
    [ValidateSet('true','false')][string]$Autoscale = $(if ($env:ODB_ADB_AUTOSCALE) { $env:ODB_ADB_AUTOSCALE } else { 'false' }),
    [string]$AdminPasswordSecretOcid = $env:ODB_ADMIN_PASSWORD_SECRET_OCID,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'cloud-oci'
$Task  = 'provision-adb'
$Tier  = 'T2'

$OciBin = if ($env:ODB_OCI_BIN) { $env:ODB_OCI_BIN } else { 'oci' }

function Show-Usage {
    Write-Host "Usage: provision_autonomous_db.ps1 [-DryRun|-Execute] [-CompartmentOcid OCID] [-DisplayName NAME]"
    Write-Host "          [-DbName NAME] [-Workload OLTP|DW|AJD|APEX] [-Ecpu N] [-StorageGb N]"
    Write-Host "          [-DbVersion 19c|23ai] [-Autoscale true|false]"
    Write-Host "  -DryRun (DEFAULT) print the create plan; change nothing."
    Write-Host "  -Execute          create the ADB if it does not already exist (idempotent by display name)."
    Write-Host "Secrets: ADMIN password comes from an OCI Vault secret (ODB_ADMIN_PASSWORD_SECRET_OCID),"
    Write-Host "never plaintext on argv/env/file."
}
if ($Help) { Show-Usage; exit $script:EX_OK }

# Support GNU-style --execute / --dry-run in $Rest as well as the switches.
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OCI Autonomous DB provisioning ; --dry-run default, --execute to act'
Require-DryRun -Argv $argv

# Refuse plaintext secrets anywhere in the meaningful inputs.
try {
    Assert-NoPlaintextSecret -Args @($CompartmentOcid, $DisplayName, $DbName, $AdminPasswordSecretOcid)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext-credential pattern in an argument'
    exit $script:EX_SECRET
}

# Required inputs.
foreach ($pair in @(@{k='compartment';v=$CompartmentOcid}, @{k='display-name';v=$DisplayName}, @{k='db-name';v=$DbName})) {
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

# --- Idempotency probe: does an ADB with this display name already exist? ----
function Get-ExistingState {
    $q = "data[?`"lifecycle-state`"!='TERMINATED'] | [0].`"lifecycle-state`""
    try {
        $s = & $OciBin db autonomous-database list --compartment-id $CompartmentOcid `
                --display-name $DisplayName --query $q --raw-output 2>$null
        return ($s | Out-String).Trim()
    } catch { return '' }
}

$state = Get-ExistingState
if ($state -and $state -ne 'null') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ existing_state = $state; display_name = $DisplayName } -Msg 'ADB already exists; idempotent no-op'
    [Console]::Error.WriteLine("[noop] ADB '$DisplayName' already exists (state=$state). Nothing to do.")
    exit $script:EX_OK
}

# Build the create argument array (discrete args; no shell metacharacters).
$createArgs = @(
    'db','autonomous-database','create',
    '--compartment-id', $CompartmentOcid,
    '--display-name', $DisplayName,
    '--db-name', $DbName,
    '--db-workload', $Workload,
    '--compute-model', 'ECPU',
    '--compute-count', "$Ecpu",
    '--data-storage-size-in-gbs', "$StorageGb",
    '--license-model', $License,
    '--db-version', $DbVersion,
    '--is-auto-scaling-enabled', $Autoscale,
    '--wait-for-state', 'AVAILABLE'
)
if ($AdminPasswordSecretOcid) {
    $createArgs += @('--admin-password-secret-id', $AdminPasswordSecretOcid)
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] Would run (admin password resolved from OCI Vault secret, never shown):')
    [Console]::Error.WriteLine("  $OciBin $($createArgs -join ' ')")
    if (-not $AdminPasswordSecretOcid) {
        [Console]::Error.WriteLine('[dry-run] NOTE: ODB_ADMIN_PASSWORD_SECRET_OCID is unset; -Execute will STOP (EX_SECRET) until a wallet/Vault secret is provided.')
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ display_name = $DisplayName; workload = $Workload; ecpu = $Ecpu; storage_gb = $StorageGb; db_version = $DbVersion } `
        -Msg 'dry-run: printed ADB create plan; changed nothing'
    exit $script:EX_OK
}

# --- Execute path ------------------------------------------------------------
if (-not $AdminPasswordSecretOcid) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'refusing to create ADB without a wallet/Vault ADMIN-password secret (set ODB_ADMIN_PASSWORD_SECRET_OCID)'
    exit $script:EX_SECRET
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ display_name = $DisplayName; workload = $Workload; ecpu = $Ecpu } `
    -Msg 'creating Autonomous Database (waiting for AVAILABLE)'

$out = & $OciBin @createArgs 2>&1
$rc  = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; rc = $rc } -Msg 'ADB create failed'
    exit $script:EX_GENERAL
}

# Postcheck: the new ADB is present and AVAILABLE.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ADB lifecycle AVAILABLE' -ScriptBlock {
    $s = Get-ExistingState
    if ($s -ne 'AVAILABLE') { throw "ADB created but not AVAILABLE (state=$s)" }
}
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK } -Msg 'ADB created but not AVAILABLE'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'adb_provisioned' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ display_name = $DisplayName } -Msg 'Autonomous Database provisioned and AVAILABLE'
exit $script:EX_OK
