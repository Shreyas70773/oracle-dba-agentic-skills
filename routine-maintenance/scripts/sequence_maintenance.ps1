# TIER: T2 | REVERSIBLE | ALTER SEQUENCE cache size / order (tune contention)
#
# sequence_maintenance.ps1 - Tune a single named sequence's CACHE / ORDER on Oracle 19c
# & 23ai (EE; single_instance / Data Guard). Behaviour-equivalent to
# sequence_maintenance.sh. Runs sql/sequence_maintenance.sql through the SQLcl saved
# connection dba_ai_conn (wallet) via Connect-Db. NOORDER + large CACHE is the standard
# fix for row-cache / SQ enqueue / "sequence" waits.
#
# WHY T2: ALTER SEQUENCE ... CACHE only changes pre-allocation; it does NOT reset
# NEXTVAL and loses no data. Reverse by ALTERing back. Dry-run is DEFAULT; --execute
# applies. Idempotent: already-at-target CACHE/ORDER -> no-op. Never CREATE/DROP here.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   -Owner OWNER   schema owning the sequence (required)
#   -Name NAME     sequence name (required)
#   -Cache N       desired cache size (required; >=2, or 0 for NOCACHE)
#   -Order NOORDER|ORDER   default NOORDER
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Name,
    [int]$Cache = -1,
    [ValidateSet('ORDER','NOORDER')][string]$Order = 'NOORDER',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'sequence-maintenance'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ALTER SEQUENCE cache/order ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Name -or $Cache -lt 0) {
    [Console]::Error.WriteLine('ERROR: -Owner, -Name and -Cache are all required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Name)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Name must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid identifier'
    exit $script:EX_USAGE
}

if ($script:ODB_DRY_RUN) {
    $clause = if ($Cache -le 0) { 'NOCACHE' } else { "CACHE $Cache" }
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER SEQUENCE `"$Owner`".`"$Name`" $clause $Order -----")
    [Console]::Error.WriteLine('(idempotent: if already at this CACHE/ORDER, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $Owner; name = $Name; cache = $Cache; order = $Order } -Msg 'dry-run preview; --execute to alter sequence'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "sequence $Owner.$Name exists" -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'FOUND='||COUNT(*) FROM dba_sequences WHERE sequence_owner=UPPER('$Owner') AND sequence_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'FOUND=[1-9]') { throw 'sequence not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; name = $Name; cache = $Cache; order = $Order } -Msg 'altering sequence'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE SEQ_OWNER=$Owner`nDEFINE SEQ_NAME=$Name`nDEFINE SEQ_CACHE=$Cache`nDEFINE SEQ_ORDER=$Order`n@$SqlDir/sequence_maintenance.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'sequence_maintenance.sql failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'sequence cache applied' -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'CACHE='||cache_size FROM dba_sequences WHERE sequence_owner=UPPER('$Owner') AND sequence_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch "CACHE=$Cache(\s|$)" -and $out -notmatch 'CACHE=0') { throw 'cache not applied' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'seq_cache' -Value "$Cache"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; name = $Name; cache = $Cache; order = $Order } -Msg 'sequence cache/order ensured'
exit $script:EX_OK
