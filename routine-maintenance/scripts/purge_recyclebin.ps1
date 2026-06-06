# TIER: T2 | REVERSIBLE-BY-POLICY | PURGE the recyclebin (reclaim dropped-object space)
#
# purge_recyclebin.ps1 - PURGE the recyclebin on Oracle 19c & 23ai (EE; single_instance /
# Data Guard). Behaviour-equivalent to purge_recyclebin.sh. Runs sql/purge_recyclebin.sql
# through the SQLcl saved connection dba_ai_conn (wallet) via Connect-Db.
#
# WHY T2 (reversible-by-policy): objects in the recyclebin are ALREADY DROPPED; purging
# only frees their space. The only loss is FLASHBACK ... TO BEFORE DROP of those objects,
# so dry-run is DEFAULT and reports the exact count that would be purged. Idempotent:
# empty recyclebin -> no-op.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY.
#
# Options:
#   -Scope user|dba   user = current schema only (default); dba = ALL schemas
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [ValidateSet('user','dba')][string]$Scope = 'user',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'purge-recyclebin'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 18 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'PURGE recyclebin (frees dropped-object space) ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Get-RbCount {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'CNT='||COUNT(*) FROM dba_recyclebin;"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    $m = [regex]::Match($out, 'CNT=(\d+)')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

$cnt = Get-RbCount
if ($null -eq $cnt) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'could not read recyclebin count over dba_ai_conn'
    exit $script:EX_CONNECT
}

if ($cnt -eq 0) {
    [Console]::Error.WriteLine('[noop] recyclebin is empty; nothing to purge.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ recyclebin_objects = $cnt; scope = $Scope } -Msg 'recyclebin empty; idempotent no-op'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    $stmt = if ($Scope -eq 'dba') { 'PURGE DBA_RECYCLEBIN' } else { 'PURGE RECYCLEBIN' }
    [Console]::Error.WriteLine("----- [dry-run] $cnt recyclebin object(s) (scope=$Scope) WOULD be purged -----")
    [Console]::Error.WriteLine('WARNING: purge is irreversible for the FLASHBACK ... TO BEFORE DROP of these objects.')
    [Console]::Error.WriteLine("would run: $stmt  (via @$SqlDir/purge_recyclebin.sql)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ recyclebin_objects = $cnt; scope = $Scope } -Msg 'dry-run preview; --execute to purge'
    exit $script:EX_OK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ recyclebin_objects_before = $cnt; scope = $Scope } -Msg 'purging recyclebin'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE RB_SCOPE=$Scope`n@$SqlDir/purge_recyclebin.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; scope = $Scope } -Msg 'purge_recyclebin.sql failed'
    exit $script:EX_GENERAL
}

$after = Get-RbCount
if ($null -eq $after) { $after = $cnt }
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "recyclebin count not increased ($after <= $cnt)" -ScriptBlock {
    if ($after -gt $cnt) { throw "recyclebin count increased ($after > $cnt)" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'recyclebin_objects_after' -Value "$after"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ recyclebin_objects_before = $cnt; recyclebin_objects_after = $after; scope = $Scope } -Msg 'recyclebin purge complete'
exit $script:EX_OK
