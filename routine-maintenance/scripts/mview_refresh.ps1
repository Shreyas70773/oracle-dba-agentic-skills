# TIER: T2 | REVERSIBLE | refresh a single materialized view (DBMS_MVIEW.REFRESH, atomic)
#
# mview_refresh.ps1 - Refresh one named materialized view on Oracle 19c & 23ai (EE;
# single_instance / Data Guard). Behaviour-equivalent to mview_refresh.sh. Runs
# sql/mview_refresh.sql through the SQLcl saved connection dba_ai_conn (wallet) via
# Connect-Db.
#
# WHY T2: a refresh re-derives MV contents from base tables (atomic_refresh => TRUE) and
# never changes base data; a wrong/partial refresh is corrected by refreshing again.
# Idempotent: FAST refresh of an already-FRESH MV is effectively a no-op. Dry-run default.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY.
#
# Options:
#   -Owner OWNER / -Name NAME (required)
#   -Method ?|F|C|P   ?=force(default) F=fast C=complete P=fast-PCT
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Name,
    [ValidateSet('?','F','C','P','f','c','p')][string]$Method = '?',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'mview-refresh'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 19 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'materialized view refresh (atomic) ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$Method = $Method.ToUpper()
function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Name) {
    [Console]::Error.WriteLine('ERROR: -Owner and -Name are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Name)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Name must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid identifier'
    exit $script:EX_USAGE
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: DBMS_MVIEW.REFRESH('$Owner.$Name', method=>'$Method', atomic_refresh=>TRUE) -----")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $Owner; name = $Name; method = $Method } -Msg 'dry-run preview; --execute to refresh MV'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "materialized view $Owner.$Name exists" -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'FOUND='||COUNT(*) FROM dba_mviews WHERE owner=UPPER('$Owner') AND mview_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'FOUND=[1-9]') { throw 'materialized view not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; name = $Name; method = $Method } -Msg 'refreshing materialized view'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE MV_OWNER=$Owner`nDEFINE MV_NAME=$Name`nDEFINE MV_METHOD=$Method`n@$SqlDir/mview_refresh.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'mview_refresh.sql failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "MV $Owner.$Name is FRESH" -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'STALE='||staleness FROM dba_mviews WHERE owner=UPPER('$Owner') AND mview_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch '(?i)STALE=(FRESH|UNKNOWN|UNUSABLE_IGNORED)') { throw 'MV not FRESH after refresh' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'mview_refreshed' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; name = $Name; method = $Method } -Msg 'materialized view refresh complete'
exit $script:EX_OK
