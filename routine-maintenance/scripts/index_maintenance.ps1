# TIER: T2 | REVERSIBLE | COALESCE or ONLINE REBUILD a single non-partitioned index
#
# index_maintenance.ps1 - COALESCE or ONLINE REBUILD one named, non-partitioned index on
# Oracle 19c & 23ai (EE; single_instance / Data Guard). Behaviour-equivalent to
# index_maintenance.sh. Runs sql/index_maintenance.sql through the SQLcl saved
# connection dba_ai_conn (wallet) via Connect-Db.
#
# WHY T2: COALESCE is in-place online; REBUILD is ALWAYS ONLINE (old index stays usable
# until atomic swap; definition unchanged). DROP / make-unusable / partition-level
# rebuild are STRUCTURAL (T3) -> the SQL refuses partitioned indexes and points to
# references/runbooks.md#index-structural. Idempotent; dry-run default; --execute acts.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   -Owner OWNER / -Name NAME (required)
#   -Action coalesce|rebuild   default coalesce
#   -Parallel N                default 1
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Name,
    [ValidateSet('coalesce','rebuild')][string]$Action = 'coalesce',
    [int]$Parallel = 1,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'index-maintenance'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'index coalesce / ONLINE rebuild ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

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
if ($Parallel -lt 1) {
    [Console]::Error.WriteLine('ERROR: -Parallel must be a positive integer.')
    exit $script:EX_USAGE
}

if ($script:ODB_DRY_RUN) {
    if ($Action -eq 'coalesce') {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER INDEX `"$Owner`".`"$Name`" COALESCE -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER INDEX `"$Owner`".`"$Name`" REBUILD ONLINE PARALLEL $Parallel (then NOPARALLEL) -----")
    }
    [Console]::Error.WriteLine('(refuses partitioned indexes -> references/runbooks.md#index-structural; idempotent)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $Owner; name = $Name; action = $Action; parallel = $Parallel } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "index $Owner.$Name exists" -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'FOUND='||COUNT(*) FROM dba_indexes WHERE owner=UPPER('$Owner') AND index_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'FOUND=[1-9]') { throw 'index not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; name = $Name; action = $Action; parallel = $Parallel } -Msg "starting index $Action"

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE IDX_OWNER=$Owner`nDEFINE IDX_NAME=$Name`nDEFINE IDX_ACTION=$Action`nDEFINE IDX_PARALLEL=$Parallel`n@$SqlDir/index_maintenance.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'index_maintenance.sql failed (partitioned? -> #index-structural)'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "index $Owner.$Name is VALID/USABLE" -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'STATUS='||status FROM dba_indexes WHERE owner=UPPER('$Owner') AND index_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch '(?i)STATUS=(VALID|USABLE|N/A)') { throw 'index not VALID/USABLE' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'index_action_done' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; name = $Name; action = $Action } -Msg 'index maintenance complete'
exit $script:EX_OK
