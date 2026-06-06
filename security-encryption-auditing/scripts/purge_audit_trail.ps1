# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Audit-trail housekeeping (supports L2 auditing config). Purges audit records OLDER
# than a retention window via DBMS_AUDIT_MGMT (sql/audit_purge.sql) through the SQLcl
# saved connection dba_ai_conn (wallet-backed). Behaviour-equivalent to
# purge_audit_trail.sh. Bounded + retention-guarded (floor 7 days); uses the supported
# API, never TRUNCATE AUD$. Idempotent (0 old rows -> removes nothing). 19c & 23ai EE.
#
#   --dry-run (DEFAULT) shows old-row count + cutoff; changes nothing.
#   --execute           performs the bounded purge, then verifies (postcheck).
#
# Usage:
#   purge_audit_trail.ps1 [-BeforeDays N] [-Trail UNIFIED|STANDARD|OS|ALL] [--execute]

[CmdletBinding()]
param(
    [int]$BeforeDays = 90,
    [ValidateSet('UNIFIED', 'STANDARD', 'OS', 'ALL')][string]$Trail = 'UNIFIED',
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'security'
$Task  = 'purge-audit-trail'
$Tier  = 'T2'

$SqlDir   = Join-Path $PSScriptRoot '../sql'
$PurgeSql = Join-Path $SqlDir 'audit_purge.sql'

foreach ($a in $Rest) { if ($a -in @('-h', '--help')) {
    Write-Output 'Usage: purge_audit_trail.ps1 [-BeforeDays N] [-Trail UNIFIED|STANDARD|OS|ALL] [--dry-run|--execute]'
    exit $script:EX_OK
} }

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'bounded audit-trail purge (retention-guarded) ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

if ($BeforeDays -lt 7) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_USAGE } -Msg 'retention floor: -BeforeDays < 7 refused'
    exit $script:EX_USAGE
}
$TrailUc = $Trail.ToUpper()

function Count-Old {
    Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 'KEYVAL old_unified_rows='||COUNT(*) FROM unified_audit_trail WHERE event_timestamp < SYSTIMESTAMP - NUMTODSINTERVAL($BeforeDays,'DAY');"
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Records older than $BeforeDays days that WOULD be purged from trail '$TrailUc':")
    try { Count-Old | ForEach-Object { Write-Output $_ } } catch {}
    [Console]::Error.WriteLine('[dry-run] (idempotent: if 0 old rows, the purge removes nothing)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ before_days = $BeforeDays; trail = $TrailUc } -Msg 'dry-run preview; --execute to purge'
    exit $script:EX_OK
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$out = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE BEFORE_DAYS=$BeforeDays`nDEFINE TRAIL=$TrailUc`n@$PurgeSql"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc; trail = $TrailUc } -Msg 'audit purge failed'
    exit $script:EX_GENERAL
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'audit purge completed' -ScriptBlock {
    if ($outText -notmatch 'KEYVAL AUDIT_PURGE=DONE') { throw 'purge not confirmed' }
}
if ($qc -ne 0) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'audit_trail_purged' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ before_days = $BeforeDays; trail = $TrailUc } -Msg 'bounded audit purge complete (records older than retention only)'
exit $script:EX_OK
