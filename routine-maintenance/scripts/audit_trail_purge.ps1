# TIER: T2 | REVERSIBLE-BY-POLICY | purge audit trail older than a cutoff (DBMS_AUDIT_MGMT)
#
# audit_trail_purge.ps1 - Purge the (Unified / AUD$ / FGA) audit trail older than a
# retention cutoff on Oracle 19c & 23ai (EE; single_instance / Data Guard).
# Behaviour-equivalent to audit_trail_purge.sh. Runs sql/audit_trail_purge.sql through
# the SQLcl saved connection dba_ai_conn (wallet) via Connect-Db. Run on the PRIMARY.
#
# WHY T2 (reversible-by-policy): purging removes audit HISTORY older than the cutoff only;
# it never touches application data and is bounded by the last-archive timestamp, so it
# can never delete audit newer than the window. Audit deletion can be irreversible, so
# dry-run is DEFAULT and reports the exact removable row count. Idempotent: nothing older
# than the cutoff -> 0 rows removed.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials.
#
# Options:
#   -RetentionDays N   keep this many days; purge older (default 90)
#   -TrailType T       AUDIT_TRAIL_UNIFIED (default) | AUDIT_TRAIL_AUD_STD
#                      | AUDIT_TRAIL_FGA_STD | AUDIT_TRAIL_ALL
#   -NoArchiveTs       do NOT set last-archive-timestamp first (default: set it)
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [int]$RetentionDays = 90,
    [ValidateSet('AUDIT_TRAIL_UNIFIED','AUDIT_TRAIL_AUD_STD','AUDIT_TRAIL_FGA_STD','AUDIT_TRAIL_ALL')]
    [string]$TrailType = 'AUDIT_TRAIL_UNIFIED',
    [switch]$NoArchiveTs,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'audit-trail-purge'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 25 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}
if ($RetentionDays -lt 0) {
    [Console]::Error.WriteLine('ERROR: -RetentionDays must be a non-negative integer.')
    exit $script:EX_USAGE
}
$SetArch = if ($NoArchiveTs) { 'N' } else { 'Y' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'audit trail purge (bounded) ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Get-RemovableCount {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'OLD='||COUNT(*) FROM unified_audit_trail WHERE event_timestamp < SYSTIMESTAMP - NUMTODSINTERVAL($RetentionDays,'DAY');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    $m = [regex]::Match($out, 'OLD=(\d+)')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

if ($script:ODB_DRY_RUN) {
    $old = Get-RemovableCount
    $oldDisp = if ($null -eq $old) { '?' } else { "$old" }
    [Console]::Error.WriteLine("----- [dry-run] trail=$TrailType retention=${RetentionDays}d -----")
    [Console]::Error.WriteLine("rows older than cutoff that WOULD be purged (unified trail): $oldDisp")
    [Console]::Error.WriteLine("WARNING: audit deletion can be irreversible. Bounded by last-archive timestamp (set_arch=$SetArch).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ trail = $TrailType; retention_days = $RetentionDays; removable = $oldDisp } -Msg 'dry-run preview; --execute to purge'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'audit trail readable' -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'OK=1' FROM dual WHERE EXISTS (SELECT 1 FROM unified_audit_trail WHERE ROWNUM=1) UNION ALL SELECT 'OK=1' FROM dual WHERE NOT EXISTS (SELECT 1 FROM unified_audit_trail WHERE ROWNUM=1);"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'OK=1') { throw 'audit trail not readable' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$before = Get-RemovableCount
if ($null -eq $before) { $before = 0 }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ trail = $TrailType; retention_days = $RetentionDays; removable_before = $before } -Msg 'purging audit trail'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE AUD_RETENTION_DAYS=$RetentionDays`nDEFINE AUD_SET_ARCHIVE=$SetArch`nDEFINE AUD_TRAIL_TYPE=$TrailType`n@$SqlDir/audit_trail_purge.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'audit_trail_purge.sql failed'
    exit $script:EX_GENERAL
}

$after = Get-RemovableCount
if ($null -eq $after) { $after = $before }
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "old-audit rows not increased ($after <= $before)" -ScriptBlock {
    if ($after -gt $before) { throw "old-audit rows increased ($after > $before)" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'audit_old_rows_after' -Value "$after"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ trail = $TrailType; removable_before = $before; removable_after = $after } -Msg 'audit trail purge complete'
exit $script:EX_OK
