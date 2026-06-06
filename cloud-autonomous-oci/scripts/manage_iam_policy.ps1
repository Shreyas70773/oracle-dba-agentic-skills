<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  manage_iam_policy.ps1 - Manage an OCI IAM policy that governs database access (e.g. who
  may manage/operate Autonomous/Base DBs, Vault secrets, backups). Reversible (statements
  can be reverted; the policy can be deleted), dry-run by default, logged, with a
  control-plane postcheck. The DESIRED statements come from a versioned policy file -
  policy-as-code, never ad-hoc grants. Behaviour-equivalent to manage_iam_policy.sh.

    -DryRun (DEFAULT) print the create/update plan + a statement diff; change nothing.
    -Execute          create the policy (if absent) or update its statements (if changed).

  IDEMPOTENT: looks up the policy by -Name in the compartment. Absent -> create. Present
    and statements already equal the desired file -> noop, exit 0. Present but different ->
    update-statements (reversible). Never deletes here (delete is a T3 escape hatch in
    references/runbooks.md#iam-policy-remove).

  SECRETS: none. OCI auth = host OCI CLI config / instance principal; never passed here.
  A statements file contains POLICY TEXT, never credentials.

  Runs against OCI IAM (version-neutral re Oracle 19c/23ai).

.PARAMETER CompartmentOcid  Compartment the policy lives in (or env ODB_COMPARTMENT_OCID). Required.
.PARAMETER Name             Policy name (or env ODB_IAM_POLICY_NAME). Required.
.PARAMETER StatementsFile   Path to a JSON array file of policy statements (or env ODB_IAM_STATEMENTS). Required.
.PARAMETER Description       Policy description (optional).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$CompartmentOcid = $env:ODB_COMPARTMENT_OCID,
    [string]$Name            = $env:ODB_IAM_POLICY_NAME,
    [string]$StatementsFile  = $env:ODB_IAM_STATEMENTS,
    [string]$Description      = $(if ($env:ODB_IAM_DESCRIPTION) { $env:ODB_IAM_DESCRIPTION } else { 'managed by oracle-dba-cloud-autonomous-oci (policy-as-code)' }),
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'cloud-oci'
$Task  = 'manage-iam-policy'
$Tier  = 'T2'

$OciBin = if ($env:ODB_OCI_BIN) { $env:ODB_OCI_BIN } else { 'oci' }

function Show-Usage {
    Write-Host "Usage: manage_iam_policy.ps1 [-DryRun|-Execute] [-CompartmentOcid OCID] -Name NAME -StatementsFile PATH [-Description TEXT]"
    Write-Host "  -StatementsFile PATH  JSON array of OCI policy statement strings (the DESIRED state)."
    Write-Host "  -DryRun (DEFAULT)     print the create/update plan + statement diff; change nothing."
    Write-Host "  -Execute              create the policy if absent, or update statements if changed (idempotent)."
    Write-Host "Reversible: never deletes (policy removal is T3 -> references/runbooks.md#iam-policy-remove)."
    Write-Host "Secrets: none. OCI auth comes from the host OCI CLI config / instance principal."
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OCI IAM policy management (policy-as-code) ; --dry-run default, --execute to act'
Require-DryRun -Argv $argv

try {
    Assert-NoPlaintextSecret -Args @($CompartmentOcid, $Name)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext-credential pattern in an argument'
    exit $script:EX_SECRET
}

foreach ($pair in @(@{k='compartment';v=$CompartmentOcid}, @{k='name';v=$Name}, @{k='statements-file';v=$StatementsFile})) {
    if (-not $pair.v) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_USAGE } -Msg "missing required input: $($pair.k)"
        Show-Usage; exit $script:EX_USAGE
    }
}

if (-not (Test-Path -LiteralPath $StatementsFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg "statements file not found: $StatementsFile"
    exit $script:EX_USAGE
}

if (-not (Get-Command $OciBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg "OCI CLI '$OciBin' not found"
    exit $script:EX_CONNECT
}

# Normalise a JSON statements array to a sorted, lowercased form for diffing.
function ConvertTo-NormStatements([string]$Json) {
    if (-not $Json) { return @() }
    try {
        $arr = $Json | ConvertFrom-Json
        return @($arr | ForEach-Object { "$_".ToLower().Trim() } | Sort-Object)
    } catch {
        # tolerant fallback: extract quoted strings.
        $m = [regex]::Matches($Json, '"([^"]+)"')
        return @($m | ForEach-Object { $_.Groups[1].Value.ToLower().Trim() } | Sort-Object)
    }
}

$desired = ConvertTo-NormStatements (Get-Content -LiteralPath $StatementsFile -Raw)

# --- Look up the existing policy by name (idempotency probe) -----------------
function Get-PolicyId {
    try {
        (& $OciBin iam policy list --compartment-id $CompartmentOcid --name $Name --query 'data[0].id' --raw-output 2>$null | Out-String).Trim()
    } catch { '' }
}

$policyId = Get-PolicyId
$action = 'create'
if ($policyId -and $policyId -ne 'null') {
    $curRaw = (& $OciBin iam policy get --policy-id $policyId --query 'data.statements' 2>$null | Out-String)
    $current = ConvertTo-NormStatements $curRaw
    if (-not (Compare-Object $current $desired)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
            -Extra @{ policy = $Name } -Msg 'policy statements already match desired; idempotent no-op'
        [Console]::Error.WriteLine("[noop] policy '$Name' statements already match the desired file. Nothing to do.")
        exit $script:EX_OK
    }
    $action = 'update'
}

# Build the create/update argument array.
if ($action -eq 'create') {
    $ociArgs = @(
        'iam','policy','create',
        '--compartment-id', $CompartmentOcid,
        '--name', $Name,
        '--description', $Description,
        '--statements', "file://$StatementsFile"
    )
} else {
    $ociArgs = @(
        'iam','policy','update',
        '--policy-id', $policyId,
        '--statements', "file://$StatementsFile",
        '--force'
    )
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] action=$action policy=$Name")
    if ($action -eq 'update') {
        [Console]::Error.WriteLine("[dry-run] statements DIFFER from current; the update would set them to $StatementsFile.")
    }
    [Console]::Error.WriteLine('[dry-run] Would run:')
    [Console]::Error.WriteLine("  $OciBin $($ociArgs -join ' ')")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ action = $action; policy = $Name } -Msg "dry-run: printed IAM policy $action plan; changed nothing"
    exit $script:EX_OK
}

# --- Execute path ------------------------------------------------------------
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ action = $action; policy = $Name } -Msg "applying IAM policy ($action)"

$out = & $OciBin @ociArgs 2>&1
$rc  = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; rc = $rc; action = $action } -Msg "IAM policy $action failed"
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'policy statements match desired' -ScriptBlock {
    $vpid = Get-PolicyId
    if (-not $vpid -or $vpid -eq 'null') { throw 'policy not found after apply' }
    $raw = (& $OciBin iam policy get --policy-id $vpid --query 'data.statements' 2>$null | Out-String)
    $cur = ConvertTo-NormStatements $raw
    if (Compare-Object $cur $desired) { throw 'policy applied but statements do not match desired' }
}
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK } -Msg 'policy applied but statements do not match desired'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'iam_policy_applied' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ action = $action; policy = $Name } -Msg 'IAM policy applied and verified'
exit $script:EX_OK
