# TIER: T1 | OBSERVE | read-only XTTS / endian readiness driver (no changes)
#
# Cross-platform Transportable Tablespace (XTTS) + endian conversion READINESS driver
# for Oracle 19c & 23ai, EE, single_instance / Data Guard, on-prem.
# Behaviour-equivalent to xtts_precheck.sh.
#
# What it does (READ-ONLY):
#   * Runs sql/xtts_transport_check.sql for the requested tablespace set
#     (endianness, DBMS_TTS.TRANSPORT_SET_CHECK self-containment, tablespace state).
#   * Runs sql/endian_platform_check.sql for the explicit convert-or-not decision.
#   * Emits a PASS/FAIL summary used BEFORE the TIER-3 XTTS transport runbook
#     (references/runbooks.md#xtts and #endian-convert).
#
# Read-only (T1): no --execute / dry-run gate.
#
# Credentials: in-DB checks run through the SQLcl saved wallet connection dba_ai_conn.
#
# Usage:
#   .\xtts_precheck.ps1 -Tablespaces USERS,SALES_DATA -TargetPlatform "Linux x86 64-bit"
#   .\xtts_precheck.ps1 -Tablespaces USERS
#
# Exit codes: 0 ok, 2 usage, 3 precheck (NOT transportable), 4 connect.

[CmdletBinding()]
param(
    [string]$Tablespaces,
    [string]$TargetPlatform,
    [switch]$NoConstraints,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'xtts-precheck'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'XTTS / endian readiness ; read-only'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if (-not $Tablespaces) {
    [Console]::Error.WriteLine('ERROR: -Tablespaces CSV is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Tablespaces'
    exit $script:EX_USAGE
}

$inclConstraints = if ($NoConstraints) { 'FALSE' } else { 'TRUE' }
$targetTag = if ($TargetPlatform) { $TargetPlatform } else { 'unspecified' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ts = $Tablespaces; target = $targetTag } -Msg 'starting XTTS/endian readiness'

# 1. Transport-set self-containment + endianness (hard gate inside the SQL: exit 3).
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "transport set $Tablespaces self-contained" -ScriptBlock {
    $sql = "DEFINE XTTS_TS=$Tablespaces`nDEFINE XTTS_INCL_CONSTRAINTS=$inclConstraints`n@$SqlDir/xtts_transport_check.sql"
    $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
    if ($crc -ne $script:EX_OK) { throw "xtts check rc=$crc" }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('RESULT: FAIL - transport set not ready (see violations above).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_PRECHECK; ts = $Tablespaces } -Msg 'XTTS readiness FAILED'
    exit $rc
}

# 2. Endian / convert decision (informational).
if ($TargetPlatform) {
    $crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE TGT_PLATFORM=$TargetPlatform`n@$SqlDir/endian_platform_check.sql"
    if ($crc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'endian check connect failed'
        exit $script:EX_CONNECT
    }
}

[Console]::Error.WriteLine('RESULT: PASS - transport set is self-contained. Review the endian decision above,')
[Console]::Error.WriteLine('        then follow references/runbooks.md#xtts (and #endian-convert if endians differ).')
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'xtts_ready' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ts = $Tablespaces } -Msg 'XTTS readiness PASSED'
exit $script:EX_OK
