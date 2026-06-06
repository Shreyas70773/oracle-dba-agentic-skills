# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Security baseline / CIS hardening — REMEDIATE half (L2). Applies ONE allow-listed,
# reversible security initialization parameter via sql/baseline_param_apply.sql through
# the SQLcl saved connection dba_ai_conn (wallet-backed). Behaviour-equivalent to
# harden_baseline.sh. Reversible (prior value captured + logged), idempotent (no-op if
# already set). Structural / Vault / TDE controls are T3 (references/runbooks.md). 19c/23ai EE.
#
#   --dry-run (DEFAULT) shows current value + the ALTER SYSTEM plan; changes nothing.
#   --execute           applies it, then verifies the new value (postcheck).
#
# Usage:
#   harden_baseline.ps1 -Param sec_max_failed_login_attempts -Value 3 [-Scope BOTH] [--execute]

[CmdletBinding()]
param(
    [string]$Param,
    [string]$Value,
    [ValidateSet('BOTH', 'SPFILE', 'MEMORY')][string]$Scope = 'BOTH',
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'security'
$Task  = 'harden-baseline'
$Tier  = 'T2'

$SqlDir    = Join-Path $PSScriptRoot '../sql'
$ApplySql  = Join-Path $SqlDir 'baseline_param_apply.sql'
$StatusSql = Join-Path $SqlDir 'baseline_param_status.sql'

$Allowed = @(
    'sec_case_sensitive_logon', 'sec_max_failed_login_attempts',
    'sec_protocol_error_further_action', 'sec_protocol_error_trace_action', 'sql92_security',
    'remote_os_authent', 'os_authent_prefix', 'audit_sys_operations',
    'o7_dictionary_accessibility', 'resource_limit', 'global_names', 'remote_login_passwordfile')

foreach ($a in $Rest) { if ($a -in @('-h', '--help')) {
    Write-Output 'Usage: harden_baseline.ps1 -Param NAME -Value VAL [-Scope BOTH|SPFILE|MEMORY] [--dry-run|--execute]'
    Write-Output ("Allow-listed params: " + ($Allowed -join ', '))
    exit $script:EX_OK
} }

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'apply ONE reversible baseline parameter ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

if (-not $Param -or -not $Value) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Param/-Value'
    exit $script:EX_USAGE
}
$ParamLc = $Param.ToLower()
if ($Allowed -notcontains $ParamLc) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_USAGE; param = $ParamLc } -Msg 'param not allow-listed; T3 runbook required'
    exit $script:EX_USAGE
}
if ($Value -notmatch '^[A-Za-z0-9_.-]+$') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid value characters'
    exit $script:EX_USAGE
}

function Read-Current { Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE PARAM_NAME=$ParamLc`n@$StatusSql" }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] CURRENT value:')
    try { Read-Current | ForEach-Object { Write-Output $_ } } catch {}
    [Console]::Error.WriteLine("[dry-run] WOULD run: ALTER SYSTEM SET $ParamLc=$Value SCOPE=$Scope")
    [Console]::Error.WriteLine('          (idempotent: if already set, no-op; prior value captured for rollback on --execute)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ param = $ParamLc; value = $Value; scope = $Scope } -Msg 'dry-run preview; --execute to apply'
    exit $script:EX_OK
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$out = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE PARAM_NAME=$ParamLc`nDEFINE PARAM_VALUE=$Value`nDEFINE PARAM_SCOPE=$Scope`n@$ApplySql"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc; param = $ParamLc } -Msg 'baseline parameter apply failed'
    exit $script:EX_GENERAL
}

$prior = $null
$pm = [regex]::Match($outText, 'KEYVAL PRIORVALUE=([^\s]+)')
if ($pm.Success) { $prior = $pm.Groups[1].Value
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ param = $ParamLc; prior_value = $prior } -Msg 'prior value captured for rollback'
}

if ($Scope -ne 'SPFILE') {
    $qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$ParamLc = $Value in memory" -ScriptBlock {
        $s = (Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE PARAM_NAME=$ParamLc`n@$StatusSql" | Out-String)
        if ($s -notmatch "CURVALUE_$ParamLc=$([regex]::Escape($Value))(\s|$)") { throw 'value not applied' }
    }
    if ($qc -ne 0) { exit $script:EX_POSTCHECK }
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ param = $ParamLc; scope = 'SPFILE' } -Msg 'SPFILE-only change; takes effect on next instance restart (no in-memory postcheck)'
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'baseline_param_applied' -Value '1'
$priorTxt = if ($prior) { $prior } else { '?' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ param = $ParamLc; value = $Value; scope = $Scope } -Msg "baseline parameter applied (rollback: re-run with prior value '$priorTxt')"
exit $script:EX_OK
