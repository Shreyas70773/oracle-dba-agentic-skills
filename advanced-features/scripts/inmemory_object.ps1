# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; enable/disable=T2 (--dry-run default ; --execute to act)
#
# Database In-Memory configuration (L3) -- the SAFE, REVERSIBLE per-object part.
# Behaviour-equivalent to inmemory_object.sh. Sets/clears the per-table INMEMORY
# attribute (+ compression level + population priority). Reversible (NO INMEMORY).
# Requires the Database In-Memory option license.
#
# The IM column-store SIZING (INMEMORY_SIZE / SGA growth, needs an instance restart)
# is structural/HA-impacting and TIER 3 -> references/runbooks.md#inmemory-pool.
#
# Subcommands:
#   report                                          (T1) read-only IM pool + population status
#   enable  -Owner O -Table T [-Level L] [-Priority P]  (T2) ALTER TABLE ... INMEMORY ...
#   disable -Owner O -Table T                           (T2) ALTER TABLE ... NO INMEMORY
#     -Level   : MEMCOMPRESS_DML|MEMCOMPRESS_QUERY|MEMCOMPRESS_QUERY_HIGH|
#                MEMCOMPRESS_CAPACITY_LOW|MEMCOMPRESS_CAPACITY_HIGH (default MEMCOMPRESS_QUERY)
#     -Priority: NONE|LOW|MEDIUM|HIGH|CRITICAL (default NONE)
#
# Idempotent: enable on already-INMEMORY -> no-op; disable on non-INMEMORY -> no-op.
#
# Usage:
#   .\inmemory_object.ps1 report
#   .\inmemory_object.ps1 enable  -Owner SALES -Table FACT_SALES -Level MEMCOMPRESS_QUERY -Priority HIGH [--execute]
#   .\inmemory_object.ps1 disable -Owner SALES -Table FACT_SALES [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Table,
    [string]$Level = 'MEMCOMPRESS_QUERY',
    [string]$Priority = 'NONE',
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 36 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('report', 'enable', 'disable')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected report|enable|disable).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# ============================ REPORT (T1) =================================
if ($Subcommand -eq 'report') {
    $Tier = 'T1'; $Task = 'inmemory-report-l1'
    $SqlFile = Join-Path $SqlDir 'inmemory_report.sql'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only In-Memory pool + population status'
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
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'inmemory report query failed'
        exit $rc
    }
    Write-Output $report
    $pop     = ([regex]::Match($report, 'KEYVAL im_segments_populated=(\S+)')).Groups[1].Value
    $flagged = ([regex]::Match($report, 'KEYVAL tables_flagged_inmemory=(\S+)')).Groups[1].Value
    if ($pop)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'im_segments_populated'    -Value $pop }
    if ($flagged) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tables_flagged_inmemory' -Value $flagged }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'inmemory report complete'
    exit $script:EX_OK
}

# ============================ ENABLE / DISABLE (T2) =======================
$Tier = 'T2'; $Task = "inmemory-$Subcommand"
$SqlFile = Join-Path $SqlDir 'inmemory_object.sql'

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

$LevelUc    = $Level.ToUpper()
$PriorityUc = $Priority.ToUpper()
$ImAction   = $Subcommand.ToUpper()   # ENABLE | DISABLE

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-Ident -Label 'Owner' -Value $Owner
Test-Ident -Label 'Table' -Value $Table
$OwnerUc = $Owner.ToUpper()
$TableUc = $Table.ToUpper()

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "$Subcommand per-object INMEMORY attribute ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    if ($Subcommand -eq 'enable') {
        [Console]::Error.WriteLine("----- [dry-run] would run on `"$OwnerUc`".`"$TableUc`": ALTER TABLE ... INMEMORY ($LevelUc, PRIORITY $PriorityUc) -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run on `"$OwnerUc`".`"$TableUc`": ALTER TABLE ... NO INMEMORY -----")
    }
    [Console]::Error.WriteLine('(idempotent: if the table is already in the requested state, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $OwnerUc; table = $TableUc; action = $ImAction } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# Precheck: table exists AND (for enable) IM pool configured.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'table exists + (enable) IM pool > 0' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) tbl_cnt FROM dba_tables WHERE owner='$OwnerUc' AND table_name='$TableUc';`nSELECT value im_size FROM v`$parameter WHERE name='inmemory_size';" | Out-String)
    if ($out -notmatch '(^|\s)1(\s|$)') { throw 'table not found' }
    if ($ImAction -eq 'ENABLE' -and ($out -match '(^|\s)0(\s|$)')) { throw 'INMEMORY_SIZE=0; no IM column store' }
}
if ($rc -ne $script:EX_OK) {
    if ($ImAction -eq 'ENABLE') {
        [Console]::Error.WriteLine('PRECHECK FAILED: table missing OR INMEMORY_SIZE=0 (no IM column store).')
        [Console]::Error.WriteLine('  Size the IM pool first -- that needs an instance restart and is TIER 3:')
        [Console]::Error.WriteLine('  references/runbooks.md#inmemory-pool')
    }
    exit $rc
}

$sql = "DEFINE TGT_OWNER=$OwnerUc`nDEFINE TGT_TABLE=$TableUc`nDEFINE IM_ACTION=$ImAction`nDEFINE IM_LEVEL=$LevelUc`nDEFINE IM_PRIORITY=$PriorityUc`n@$SqlFile"
$rc  = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; owner = $OwnerUc; table = $TableUc } -Msg "inmemory $Subcommand failed"
    exit $script:EX_GENERAL
}

if ($Subcommand -eq 'enable') { $expect = 'ENABLED' } else { $expect = 'DISABLED' }
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$OwnerUc.$TableUc inmemory=$expect" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT NVL(inmemory,'DISABLED') FROM dba_tables WHERE owner='$OwnerUc' AND table_name='$TableUc';" | Out-String)
    if ($out -notmatch $expect) { throw "inmemory not $expect after $Subcommand" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $OwnerUc; table = $TableUc; action = $ImAction } -Msg 'inmemory attribute ensured'
exit $script:EX_OK
