# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; add/drop=T2 (--dry-run default ; --execute to act)
#
# Partitioning maintenance (L3 family) -- the SAFE, REVERSIBLE part on an ALREADY
# partitioned table. Behaviour-equivalent to partition_maint.sh. Pre-create the next
# RANGE/LIST partition (add) or drop a (normally empty) partition (drop).
#
# CONVERTING a heap table to partitioned is structural/high-blast and TIER 3 ->
# references/runbooks.md#partition-convert. Partition STRATEGY DESIGN is an L3 design
# task -> references/runbooks.md#partition-strategy.
#
# Subcommands:
#   report                                          (T1) read-only partitioning inventory
#   add  -Owner O -Table T -Name P -Type RANGE|LIST -HighValue V  (T2) ADD PARTITION
#   drop -Owner O -Table T -Name P [-UpdateIndexes yes|no]        (T2) DROP PARTITION
#        Drop requires -ConfirmDrop with --execute. A partition that CONTAINS ROWS is
#        refused unless -AllowDataLoss is ALSO given.
#
# Idempotent: add of an existing/auto-interval partition -> no-op; drop of a missing one -> no-op.
#
# Usage:
#   .\partition_maint.ps1 report
#   .\partition_maint.ps1 add  -Owner SALES -Table FACT_SALES -Name P_2026_08 -Type RANGE `
#                              -HighValue "TO_DATE('2026-09-01','YYYY-MM-DD')" [--execute]
#   .\partition_maint.ps1 drop -Owner SALES -Table FACT_SALES -Name P_2026_01 `
#                              -UpdateIndexes yes -ConfirmDrop [-AllowDataLoss] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Table,
    [string]$Name,
    [string]$Type,
    [string]$HighValue,
    [string]$UpdateIndexes = 'yes',
    [switch]$ConfirmDrop,
    [switch]$AllowDataLoss,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'advanced-features'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 37 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('report', 'add', 'drop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected report|add|drop).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--confirm-drop')   { $ConfirmDrop = $true }
if ($Rest -contains '--allow-data-loss') { $AllowDataLoss = $true }

# ============================ REPORT (T1) =================================
if ($Subcommand -eq 'report') {
    $Tier = 'T1'; $Task = 'partition-report-l1'
    $SqlFile = Join-Path $SqlDir 'partition_report.sql'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only partitioning inventory'
    if (-not (Test-Path -LiteralPath $SqlFile)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
        exit $script:EX_GENERAL
    }
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    $report = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile" | Out-String)
    $rc = $LASTEXITCODE
    if ($rc -and $rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'partition report query failed'
        exit $rc
    }
    Write-Output $report
    $pt  = ([regex]::Match($report, 'KEYVAL partitioned_tables=(\S+)')).Groups[1].Value
    $unu = ([regex]::Match($report, 'KEYVAL unusable_part_indexes=(\S+)')).Groups[1].Value
    if ($pt)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'partitioned_tables'    -Value $pt }
    if ($unu) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'unusable_part_indexes' -Value $unu }
    if ($unu -and ([int]($unu -replace '\..*$', '')) -gt 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'unusable_part_indexes'; count = $unu } -Msg 'UNUSABLE partition indexes present (rebuild needed)'
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'partition report complete'
    exit $script:EX_OK
}

# ============================ ADD / DROP (T2) =============================
$Tier = 'T2'; $Task = "partition-$Subcommand"

function Test-Ident {
    param([string]$Label, [string]$Value)
    if (-not $Value) {
        [Console]::Error.WriteLine("ERROR: -$Label is required.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "missing -$Label"
        exit $script:EX_USAGE
    }
    if ($Value -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: -$Label '$Value' is not a valid Oracle identifier.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "invalid identifier -$Label"
        exit $script:EX_USAGE
    }
}

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-Ident -Label 'Owner' -Value $Owner
Test-Ident -Label 'Table' -Value $Table
Test-Ident -Label 'Name'  -Value $Name
$OwnerUc = $Owner.ToUpper()
$TableUc = $Table.ToUpper()
$NameUc  = $Name.ToUpper()
$UpdUc   = $UpdateIndexes.ToUpper()
if ($UpdUc -notin @('YES', 'NO')) { [Console]::Error.WriteLine('ERROR: -UpdateIndexes must be yes|no.'); exit $script:EX_USAGE }

$TypeUc = ''
if ($Subcommand -eq 'add') {
    if ($Type) { $TypeUc = $Type.ToUpper() }
    if ($TypeUc -notin @('RANGE', 'LIST')) { [Console]::Error.WriteLine('ERROR: -Type must be RANGE|LIST.'); exit $script:EX_USAGE }
    if (-not $HighValue) { [Console]::Error.WriteLine('ERROR: -HighValue is required for add.'); exit $script:EX_USAGE }
    if ($HighValue -match '/[^ @]+@') {
        [Console]::Error.WriteLine('ERROR: -HighValue looks like it contains credentials; refusing.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'credential-like high-value'
        exit $script:EX_SECRET
    }
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ADD partition (empty; droppable) ; --dry-run default ; --execute to act'
    $SqlFile = Join-Path $SqlDir 'partition_add.sql'
} else {
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'DROP partition (rollback companion; data loss if non-empty) ; --dry-run default ; --execute to act'
    $SqlFile = Join-Path $SqlDir 'partition_drop.sql'
    [Console]::Error.WriteLine('********************************************************************************')
    [Console]::Error.WriteLine('WARNING: dropping a partition that CONTAINS ROWS permanently DELETES that data.')
    [Console]::Error.WriteLine('         Recover only via backup/Flashback. -AllowDataLoss is required to drop')
    [Console]::Error.WriteLine('         a non-empty partition. An empty partition drop is a clean rollback of add.')
    [Console]::Error.WriteLine('********************************************************************************')
}

if ($script:ODB_DRY_RUN) {
    if ($Subcommand -eq 'add') {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER TABLE `"$OwnerUc`".`"$TableUc`" ADD PARTITION `"$NameUc`" ($TypeUc -> $HighValue) -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run: ALTER TABLE `"$OwnerUc`".`"$TableUc`" DROP PARTITION `"$NameUc`" (update_indexes=$UpdUc) -----")
    }
    [Console]::Error.WriteLine('(idempotent: add of an existing/auto-interval partition or drop of a missing one -> no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $OwnerUc; table = $TableUc; partition = $NameUc } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# Precheck: table exists and is partitioned.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "$OwnerUc.$TableUc is a partitioned table" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM dba_part_tables WHERE owner='$OwnerUc' AND table_name='$TableUc';" | Out-String)
    if ($out -notmatch '(^|\s)1(\s|$)') { throw 'not a partitioned table' }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine("PRECHECK FAILED: $OwnerUc.$TableUc is not a partitioned table.")
    [Console]::Error.WriteLine('  To convert a heap table to partitioned (structural, TIER 3): references/runbooks.md#partition-convert')
    exit $rc
}

if ($Subcommand -eq 'drop') {
    if (-not $ConfirmDrop) {
        [Console]::Error.WriteLine('ERROR: dropping a partition requires -ConfirmDrop in addition to --execute.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked -Extra @{ code = $script:EX_USAGE; partition = $NameUc } -Msg 'drop blocked: -ConfirmDrop missing'
        exit $script:EX_USAGE
    }
    $rowsOut = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT NVL(num_rows,0) FROM dba_tab_partitions WHERE table_owner='$OwnerUc' AND table_name='$TableUc' AND partition_name='$NameUc';" | Out-String)
    $rowsMatch = [regex]::Matches($rowsOut, '\d+')
    $rows = 0
    if ($rowsMatch.Count -gt 0) { $rows = [int]$rowsMatch[$rowsMatch.Count - 1].Value }
    if ($rows -gt 0 -and -not $AllowDataLoss) {
        [Console]::Error.WriteLine("ERROR: partition $NameUc reports ~$rows rows (stale stats may differ). Dropping deletes that data.")
        [Console]::Error.WriteLine('       Re-run with -AllowDataLoss to proceed, or detach/export the data first.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked -Extra @{ code = $script:EX_USAGE; partition = $NameUc; rows = $rows } -Msg 'drop blocked: non-empty partition without -AllowDataLoss'
        exit $script:EX_USAGE
    }
}

if ($Subcommand -eq 'add') {
    $defs = "DEFINE TGT_OWNER=$OwnerUc`nDEFINE TGT_TABLE=$TableUc`nDEFINE PART_NAME=$NameUc`nDEFINE PART_TYPE=$TypeUc`nDEFINE HIGH_VALUE=$HighValue"
} else {
    $defs = "DEFINE TGT_OWNER=$OwnerUc`nDEFINE TGT_TABLE=$TableUc`nDEFINE PART_NAME=$NameUc`nDEFINE UPDATE_INDEXES=$UpdUc"
}

$rc = Connect-Db -Skill $Skill -Task $Task -Sql "$defs`n@$SqlFile"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; owner = $OwnerUc; table = $TableUc; partition = $NameUc } -Msg "partition $Subcommand failed"
    exit $script:EX_GENERAL
}

if ($Subcommand -eq 'add') { $expectCnt = '(^|\s)1(\s|$)'; $desc = "partition $NameUc present" }
else                       { $expectCnt = '(^|\s)0(\s|$)'; $desc = "partition $NameUc removed" }
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description $desc -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM dba_tab_partitions WHERE table_owner='$OwnerUc' AND table_name='$TableUc' AND partition_name='$NameUc';" | Out-String)
    if ($out -notmatch $expectCnt) { throw "partition presence/absence not as expected after $Subcommand" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $OwnerUc; table = $TableUc; partition = $NameUc } -Msg "partition $Subcommand ensured"
exit $script:EX_OK
