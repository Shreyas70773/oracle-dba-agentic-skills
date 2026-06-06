<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  configure_autoscaling.ps1 - Configure compute (and optionally storage) auto-scaling for
  an OCI Autonomous Database. Reversible (a flag can be toggled back), low blast-radius
  (no data destroyed; ADB stays online), dry-run by default, logged, with a postcheck.
  Behaviour-equivalent to configure_autoscaling.sh.

    -DryRun (DEFAULT) print the `oci db autonomous-database update` plan; change nothing.
    -Execute          apply the auto-scaling change if it differs from current.

  IDEMPOTENT: reads current compute (and storage) auto-scaling flags first; if they already
    match desired -> noop, exit 0.

  SECRETS: none. OCI auth = host OCI CLI config / instance principal; never passed here.
  ADB compute auto-scaling lets ECPU burst to 3x base; storage auto-scaling lets storage
  grow to 3x. Toggling is online and reversible.

  Runs against OCI ADB for both 19c and 23ai.

.PARAMETER AdbOcid  Autonomous DB OCID (or env ODB_ADB_OCID). Required.
.PARAMETER Compute  true|false desired compute (ECPU) auto-scaling (default true).
.PARAMETER Storage  true|false desired storage auto-scaling (omit to leave unchanged).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$AdbOcid = $env:ODB_ADB_OCID,
    [ValidateSet('true','false')][string]$Compute = $(if ($env:ODB_AUTOSCALE) { $env:ODB_AUTOSCALE } else { 'true' }),
    [ValidateSet('true','false')][string]$Storage = $env:ODB_AUTOSCALE_STOR,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'cloud-oci'
$Task  = 'configure-autoscaling'
$Tier  = 'T2'

$OciBin = if ($env:ODB_OCI_BIN) { $env:ODB_OCI_BIN } else { 'oci' }

function Show-Usage {
    Write-Host "Usage: configure_autoscaling.ps1 [-DryRun|-Execute] [-AdbOcid OCID] [-Compute true|false] [-Storage true|false]"
    Write-Host "  -Compute true|false  desired compute (ECPU) auto-scaling (default true)."
    Write-Host "  -Storage true|false  desired storage auto-scaling (omit to leave unchanged)."
    Write-Host "  -DryRun (DEFAULT)    print the update plan; change nothing."
    Write-Host "  -Execute             apply the change if it differs from current (idempotent)."
    Write-Host "Secrets: none. OCI auth comes from the host OCI CLI config / instance principal."
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OCI auto-scaling configuration ; --dry-run default, --execute to act'
Require-DryRun -Argv $argv

try {
    Assert-NoPlaintextSecret -Args @($AdbOcid)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext-credential pattern in -AdbOcid'
    exit $script:EX_SECRET
}

if (-not $AdbOcid) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg 'missing -AdbOcid (or ODB_ADB_OCID)'
    Show-Usage; exit $script:EX_USAGE
}

if (-not (Get-Command $OciBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg "OCI CLI '$OciBin' not found"
    exit $script:EX_CONNECT
}

# --- Read current flags (idempotency probe) ----------------------------------
function Get-CurrentCompute {
    try { (& $OciBin db autonomous-database get --autonomous-database-id $AdbOcid --query 'data."is-auto-scaling-enabled"' --raw-output 2>$null | Out-String).Trim() } catch { '' }
}
function Get-CurrentStorage {
    try { (& $OciBin db autonomous-database get --autonomous-database-id $AdbOcid --query 'data."is-auto-scaling-for-storage-enabled"' --raw-output 2>$null | Out-String).Trim() } catch { '' }
}

$curC = Get-CurrentCompute
$curS = Get-CurrentStorage

$needChange = $false
if ($curC -ne $Compute) { $needChange = $true }
if ($Storage -and ($curS -ne $Storage)) { $needChange = $true }

$storageShown = if ($Storage) { $Storage } else { 'unchanged' }
if (-not $needChange) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ compute = $Compute; storage = $storageShown } -Msg 'auto-scaling already at desired state; idempotent no-op'
    [Console]::Error.WriteLine("[noop] auto-scaling already compute=$Compute storage=$storageShown. Nothing to do.")
    exit $script:EX_OK
}

# Build the update argument array.
$updateArgs = @(
    'db','autonomous-database','update',
    '--autonomous-database-id', $AdbOcid,
    '--is-auto-scaling-enabled', $Compute,
    '--force',
    '--wait-for-state', 'AVAILABLE'
)
if ($Storage) {
    $updateArgs += @('--is-auto-scaling-for-storage-enabled', $Storage)
}

if ($script:ODB_DRY_RUN) {
    $cShown = if ($curC) { $curC } else { '<unknown>' }
    $sShown = if ($curS) { $curS } else { '<unknown>' }
    [Console]::Error.WriteLine("[dry-run] current compute=$cShown storage=$sShown -> desired compute=$Compute storage=$storageShown")
    [Console]::Error.WriteLine('[dry-run] Would run:')
    [Console]::Error.WriteLine("  $OciBin $($updateArgs -join ' ')")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ compute = $Compute; storage = $storageShown } -Msg 'dry-run: printed auto-scaling update plan; changed nothing'
    exit $script:EX_OK
}

# --- Execute path ------------------------------------------------------------
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ compute = $Compute; storage = $storageShown } -Msg 'updating Autonomous DB auto-scaling'

$out = & $OciBin @updateArgs 2>&1
$rc  = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; rc = $rc } -Msg 'auto-scaling update failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'auto-scaling at desired state' -ScriptBlock {
    $c = Get-CurrentCompute; $s = Get-CurrentStorage
    if ($c -ne $Compute) { throw "compute flag not $Compute (got $c)" }
    if ($Storage -and ($s -ne $Storage)) { throw "storage flag not $Storage (got $s)" }
}
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK } -Msg 'update ran but flags not at desired state'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'autoscaling_compute_enabled' -Value $Compute
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ compute = $Compute; storage = $storageShown } -Msg 'auto-scaling configured'
exit $script:EX_OK
