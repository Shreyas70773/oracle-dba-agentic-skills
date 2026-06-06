# TIER: T1 | OBSERVE | read-only standard DBA health check report
#
# health_check.ps1 - Run the standard routine-maintenance health check for Oracle 19c
# & 23ai (EE; single_instance / Data Guard). Behaviour-equivalent to health_check.sh.
# Read-only: it runs sql/health_check.sql through the SQLcl saved connection
# dba_ai_conn (wallet) via Connect-Db and surfaces instance/DB status, tablespace
# pressure, invalid objects, recyclebin space, outstanding alerts and Data Guard lag.
# Safe on a standby (read-only). No SYSDBA, no plaintext credentials.
#
# Usage:
#   .\health_check.ps1 [-Help]
#
# Exit codes: 0 ok, 4 connect (dba_ai_conn/SQLcl unreachable). (see _common conventions)

[CmdletBinding()]
param(
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'health-check'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 16 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only standard health-check report (no changes)'

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg "sqlcl binary '$($script:ODB_SQLCL_BIN)' not found"
    exit $script:EX_CONNECT
}

# Read-only report routed through Connect-Db (sanctioned, redacting, secret-guarded).
$rc = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/health_check.sql"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg 'health check could not run over dba_ai_conn'
    exit $script:EX_CONNECT
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'health-check report produced'
exit $script:EX_OK
