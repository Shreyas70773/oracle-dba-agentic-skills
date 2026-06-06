# TIER: T2 | REVERSIBLE | ADD a range partition (additive only)
#
# partition_maintenance.ps1 - ADD a new RANGE partition (additive, reversible) to a
# named table on Oracle 19c & 23ai (EE; single_instance / Data Guard).
# Behaviour-equivalent to partition_maintenance.sh. Runs sql/partition_maintenance.sql
# through the SQLcl saved connection dba_ai_conn (wallet) via Connect-Db.
#
# SCOPE = ADD ONLY. A new partition is an empty segment; reverse by DROPping the
# still-empty partition. DROP / SPLIT / MERGE / EXCHANGE of populated partitions are
# TIER 3 -> references/runbooks.md#partition-structural. The SQL refuses non-ADD,
# refuses non-RANGE tables, and no-ops INTERVAL tables. Idempotent; dry-run default.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   -Owner OWNER / -Table TABLE / -Name NAME (required)
#   -HighValue "EXPR"   VALUES LESS THAN (EXPR), unquoted SQL (required)
#   -Execute / -DryRun / -Help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Table,
    [string]$Name,
    [string]$HighValue,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'partition-maintenance'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ADD range partition (additive) ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Table -or -not $Name -or -not $HighValue) {
    [Console]::Error.WriteLine('ERROR: -Owner, -Table, -Name and -HighValue are all required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Table) -or -not (Test-Ident $Name)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Table/-Name must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid identifier'
    exit $script:EX_USAGE
}
if ($HighValue -match '(?i)(SPLIT|MERGE|DROP|EXCHANGE)' -or $HighValue -match ';') {
    [Console]::Error.WriteLine('ERROR: -HighValue must be a VALUES-LESS-THAN expression only.')
    [Console]::Error.WriteLine('       SPLIT/MERGE/DROP/EXCHANGE are structural -> references/runbooks.md#partition-structural')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'structural keyword in -HighValue rejected'
    exit $script:EX_USAGE
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER TABLE `"$Owner`".`"$Table`" ADD PARTITION `"$Name`" VALUES LESS THAN ($HighValue) -----")
    [Console]::Error.WriteLine('(no-op if the partition already exists or the table is INTERVAL-partitioned)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $Owner; table = $Table; name = $Name } -Msg 'dry-run preview; --execute to add partition'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "table $Owner.$Table is partitioned" -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'FOUND='||COUNT(*) FROM dba_part_tables WHERE owner=UPPER('$Owner') AND table_name=UPPER('$Table');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'FOUND=[1-9]') { throw 'table not partitioned' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; table = $Table; name = $Name } -Msg 'adding range partition'

$crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE PT_OWNER=$Owner`nDEFINE PT_TABLE=$Table`nDEFINE PT_NAME=$Name`nDEFINE PT_HIGHVALUE=$HighValue`n@$SqlDir/partition_maintenance.sql"
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'partition_maintenance.sql failed (non-RANGE/structural? -> #partition-structural)'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "partition $Name present" -ScriptBlock {
    $sql = "SET HEADING OFF FEEDBACK OFF`nSELECT 'FOUND='||COUNT(*) FROM dba_tab_partitions WHERE table_owner=UPPER('$Owner') AND table_name=UPPER('$Table') AND partition_name=UPPER('$Name');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
    if ($out -notmatch 'FOUND=[1-9]') { throw 'partition not present after add' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'partition_added' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; table = $Table; name = $Name } -Msg 'partition add complete'
exit $script:EX_OK
