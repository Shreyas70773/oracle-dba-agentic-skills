# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Standard / Unified Auditing configuration (L2). Enables or disables a named Unified
# Audit policy via sql/unified_audit_manage.sql through the SQLcl saved connection
# dba_ai_conn (wallet-backed). Behaviour-equivalent to configure_unified_audit.sh.
# Reversible (AUDIT POLICY <-> NOAUDIT POLICY); idempotent (no-op if already in state).
# 19c & 23ai EE.
#
#   --dry-run (DEFAULT) prints current status + the AUDIT/NOAUDIT plan; changes nothing.
#   --execute           applies it, then re-checks status as postcheck.
#
# Usage:
#   configure_unified_audit.ps1 -Policy ORA_SECURECONFIG -Action enable [--execute]
#   configure_unified_audit.ps1 -Policy ORA_LOGON_FAILURES -Action disable [--execute]

[CmdletBinding()]
param(
    [string]$Policy,
    [ValidateSet('enable', 'disable')][string]$Action = 'enable',
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'security'
$Task  = 'configure-unified-audit'
$Tier  = 'T2'

$SqlDir    = Join-Path $PSScriptRoot '../sql'
$ManageSql = Join-Path $SqlDir 'unified_audit_manage.sql'
$StatusSql = Join-Path $SqlDir 'unified_audit_status.sql'

foreach ($a in $Rest) { if ($a -in @('-h', '--help')) {
    Write-Output 'Usage: configure_unified_audit.ps1 -Policy NAME -Action enable|disable [--dry-run|--execute]'
    exit $script:EX_OK
} }

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'enable/disable Unified Audit policy ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

if (-not $Policy) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Policy'
    exit $script:EX_USAGE
}
if ($Policy -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid policy name'
    exit $script:EX_USAGE
}
$ActionUc = $Action.ToUpper()

function Get-AuditStatus { Connect-Db -Skill $Skill -Task $Task -Sql "@$StatusSql" }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] CURRENT Unified Audit status:')
    try { Get-AuditStatus | ForEach-Object { Write-Output $_ } } catch {}
    [Console]::Error.WriteLine("[dry-run] WOULD run: $ActionUc for policy '$Policy'")
    [Console]::Error.WriteLine('          (idempotent: if already in target state, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ policy = $Policy; action = $ActionUc } -Msg 'dry-run preview; --execute to apply'
    exit $script:EX_OK
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$out = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE POLICY=$Policy`nDEFINE AU_ACTION=$ActionUc`n@$ManageSql"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
($out | Out-String) | ForEach-Object { Write-Output $_ }
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc; policy = $Policy; action = $ActionUc } -Msg 'AUDIT/NOAUDIT apply failed'
    exit $script:EX_GENERAL
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "policy $Policy ${ActionUc}d" -ScriptBlock {
    $s = (Get-AuditStatus | Out-String)
    if ($ActionUc -eq 'ENABLE') {
        if ($s -notmatch "policy_enabled_$Policy=YES" -and $s -notmatch '=ENABLED') { throw 'not enabled' }
    } else {
        if ($s -match "policy_enabled_$Policy=YES") { throw 'still enabled' }
    }
}
if ($qc -ne 0) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'unified_audit_policy_changed' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ policy = $Policy; action = $ActionUc } -Msg 'Unified Audit policy state ensured (rollback: run the opposite -Action)'
exit $script:EX_OK
