<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only TDE keystore / wallet / encryption-posture report

.DESCRIPTION
  Encryption status check (supports the L3 TDE/wallet/key-rotation tasks). Runs
  sql/encryption_status.sql through the SQLcl saved connection dba_ai_conn. Reports
  keystore state, master keys, encrypted tablespaces/columns. Reads metadata only —
  NEVER key material or a keystore password. The mutating TDE operations are TIER 3
  (references/runbooks.md). Behaviour-equivalent to encryption_status_check.sh. 19c/23ai EE.
#>
# TIER: T1 | OBSERVE | read-only TDE/wallet posture report
[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'security'
$Task  = 'encryption-status-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'encryption_status.sql'

if ($Help) {
    Write-Output "Usage: encryption_status_check.ps1"
    Write-Output "  Read-only (T1) TDE/wallet posture report. Uses SQLcl saved connection dba_ai_conn."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only TDE/wallet posture report (no key material read)'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'reporting TDE/wallet posture (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'encryption status query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$walletStatus = Get-KeyVal $reportText 'wallet_status'
$walletOpen   = Get-KeyVal $reportText 'wallet_open'
$masterKeys   = Get-KeyVal $reportText 'master_keys'
$encTs        = Get-KeyVal $reportText 'encrypted_tablespaces'
$encCol       = Get-KeyVal $reportText 'encrypted_columns'

if ($masterKeys) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'master_keys' -Value $masterKeys }
if ($encTs)      { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'encrypted_tablespaces' -Value $encTs }
if ($encCol)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'encrypted_columns' -Value $encCol }

if (($walletStatus) -and ($walletStatus -ne 'NONE') -and ($walletOpen -ne 'YES')) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'keystore_not_open'; wallet_status = $walletStatus } -Msg 'TDE keystore present but not OPEN — open it (runbook #wallet-mgmt) before accessing encrypted data'
}

$wsAttr = if ($walletStatus) { $walletStatus } else { 'NONE' }
$woAttr = if ($walletOpen)   { $walletOpen }   else { 'NO' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ wallet_status = $wsAttr; wallet_open = $woAttr } -Msg 'encryption posture report complete'

exit $script:EX_OK
