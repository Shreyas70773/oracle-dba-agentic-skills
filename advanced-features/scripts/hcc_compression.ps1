# TIER: T1/T2 | OBSERVE+REVERSIBLE | eligibility=T1 read-only ; set-attribute=T2 (--dry-run default ; --execute to act)
#
# Hybrid Columnar Compression (HCC) implementation (L3). Behaviour-equivalent to
# hcc_compression.sh. HCC physically compresses only on Oracle-qualified storage
# (Exadata, ExaCC, ZFS Storage Appliance, qualified arrays).
#
# This wrapper handles the SAFE, REVERSIBLE part: setting the segment COMPRESS FOR
# attribute (affects FUTURE direct-path loads only). The high-blast BULK SEGMENT MOVE
# / online redefinition that rewrites EXISTING rows is structural and TIER 3 ->
# references/runbooks.md#hcc-bulk-move (never self-executes).
#
# Subcommands:
#   eligibility                                   (T1) read-only storage qualification + candidates
#   set-attribute -Owner O -Table T -Level L      (T2) ALTER TABLE ... COLUMN STORE COMPRESS FOR <level>
#                                                      level: QUERY_LOW|QUERY_HIGH|ARCHIVE_LOW|ARCHIVE_HIGH
#
# Idempotent: attribute already at requested level -> no-op.
#
# Usage:
#   .\hcc_compression.ps1 eligibility
#   .\hcc_compression.ps1 set-attribute -Owner SALES -Table FACT_ARCHIVE -Level QUERY_HIGH [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Table,
    [string]$Level,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 35 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('eligibility', 'set-attribute')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected eligibility|set-attribute).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# ============================ ELIGIBILITY (T1) ============================
if ($Subcommand -eq 'eligibility') {
    $Tier = 'T1'; $Task = 'hcc-eligibility-l1'
    $SqlFile = Join-Path $SqlDir 'hcc_eligibility_report.sql'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only HCC eligibility + storage qualification probe'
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
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'HCC eligibility query failed'
        exit $rc
    }
    Write-Output $report
    $cells = ([regex]::Match($report, 'KEYVAL exadata_cells=(\S+)')).Groups[1].Value
    if ($cells) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'exadata_cells' -Value $cells }
    if (-not $cells -or $cells -eq '0') {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'no_hcc_qualified_storage' } -Msg 'no Exadata cells detected: HCC attribute will set but loads fall back to no HCC'
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'HCC eligibility report complete'
    exit $script:EX_OK
}

# ============================ SET-ATTRIBUTE (T2) ==========================
$Tier = 'T2'; $Task = 'hcc-set-attribute'
$SqlFile = Join-Path $SqlDir 'hcc_set_attribute.sql'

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

$LevelUc = ''
if ($Level) { $LevelUc = $Level.ToUpper() }
if ($LevelUc -notin @('QUERY_LOW', 'QUERY_HIGH', 'ARCHIVE_LOW', 'ARCHIVE_HIGH')) {
    [Console]::Error.WriteLine('ERROR: -Level must be QUERY_LOW|QUERY_HIGH|ARCHIVE_LOW|ARCHIVE_HIGH.')
    exit $script:EX_USAGE
}

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-Ident -Label 'Owner' -Value $Owner
Test-Ident -Label 'Table' -Value $Table
$OwnerUc = $Owner.ToUpper()
$TableUc = $Table.ToUpper()

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'set HCC attribute (FUTURE direct-path loads only) ; --dry-run default ; --execute to act'
[Console]::Error.WriteLine('NOTE: this sets the HCC ATTRIBUTE only. EXISTING rows are NOT rewritten until a')
[Console]::Error.WriteLine('      bulk MOVE/redefinition -- that is TIER 3 (references/runbooks.md#hcc-bulk-move).')
[Console]::Error.WriteLine('      HCC physically compresses ONLY on Oracle-qualified storage (Exadata/ZFSSA/ExaCC).')

$expect = $LevelUc -replace '_', ' '

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run on `"$OwnerUc`".`"$TableUc`": ALTER TABLE ... COLUMN STORE COMPRESS FOR $expect -----")
    [Console]::Error.WriteLine('(idempotent: if the attribute is already at this level, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $OwnerUc; table = $TableUc; level = $LevelUc } -Msg 'dry-run preview; --execute to set HCC attribute'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "table $OwnerUc.$TableUc exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM dba_tables WHERE owner='$OwnerUc' AND table_name='$TableUc';" | Out-String)
    if ($out -notmatch '(^|\s)1(\s|$)') { throw 'table not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$sql = "DEFINE TGT_OWNER=$OwnerUc`nDEFINE TGT_TABLE=$TableUc`nDEFINE HCC_LEVEL=$LevelUc`n@$SqlFile"
$rc  = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; owner = $OwnerUc; table = $TableUc } -Msg 'HCC set-attribute failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$OwnerUc.$TableUc compress_for=$expect" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT NVL(compress_for,'NONE') FROM dba_tables WHERE owner='$OwnerUc' AND table_name='$TableUc';" | Out-String)
    if ($out -notmatch [regex]::Escape($expect)) { throw "compress_for not $expect after set-attribute" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $OwnerUc; table = $TableUc; level = $LevelUc } -Msg 'HCC attribute set (existing rows unchanged; see runbook for bulk move)'
exit $script:EX_OK
