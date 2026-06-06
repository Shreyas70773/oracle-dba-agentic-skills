# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# dst_prepare.ps1 - REVERSIBLE Time Zone (DST) PREPARE/analysis phase. Behaviour-
# equivalent to dst_prepare.sh. Reports current vs available DST version
# (sql/dst_status.sql) and, on --execute, runs the DBMS_DST PREPARE analysis
# (sql/dst_prepare.sql) to find TSTZ data that WOULD change and any error rows,
# WITHOUT modifying application data. The destructive UPGRADE phase is TIER 3 and
# lives in references/runbooks.md#dst-apply.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials.
#
#   --dry-run (DEFAULT) report DST version only (read-only); PREPARE described, not run.
#   --execute           run the PREPARE analysis -> READY/HAS_ERRORS verdict; no data change.
#
# Idempotent: the SQL ENDs any stale PREPARE window and refuses an open UPGRADE window.
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_TARGET_DST   target DST version (integer); if unset, uses the home-latest version.
# 19c & 23ai: DBMS_DST PREPARE/FIND_AFFECTED_TABLES identical. See version-notes.md.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill  = 'patching'
$Task   = 'dst-prepare'
$Tier   = 'T2'
$SqlDir = Join-Path $PSScriptRoot '../sql'

$TargetDst = if ($env:ODB_TARGET_DST) { $env:ODB_TARGET_DST } else { '' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'DBMS_DST PREPARE/analysis (no TSTZ data change) ; --dry-run default, --execute to analyze'

foreach ($a in $Args) {
    if ($a -eq '-h' -or $a -eq '--help') {
        Write-Output 'Usage: dst_prepare.ps1 [--dry-run|--execute]  (ODB_TARGET_DST optional; see header)'
        exit $script:EX_OK
    }
}

Require-DryRun -Argv $Args | Out-Null

if ($TargetDst -and ($TargetDst -notmatch '^[0-9]{1,3}$')) {
    [Console]::Error.WriteLine("ERROR: ODB_TARGET_DST='$TargetDst' must be a small integer (DST version).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid target DST version'
    exit $script:EX_USAGE
}

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "sqlcl '$($script:ODB_SQLCL_BIN)' not found"
    exit $script:EX_CONNECT
}

# ---- DRY-RUN ---------------------------------------------------------------
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] Reporting current vs available DST version (read-only):')
    $rc = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/dst_status.sql"
    if ($rc -eq $script:EX_CONNECT) { exit $script:EX_CONNECT }
    [Console]::Error.WriteLine('[dry-run] On --execute this script would run DBMS_DST PREPARE analysis')
    [Console]::Error.WriteLine('[dry-run]   (find affected TSTZ tables + error rows; NO data is modified).')
    [Console]::Error.WriteLine('[dry-run] The destructive UPGRADE phase is TIER 3: references/runbooks.md#dst-apply')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ target = $(if($TargetDst){$TargetDst}else{'home_latest'}) } -Msg 'dry-run: DST status reported; PREPARE not run'
    exit $script:EX_OK
}

# ---- EXECUTE ---------------------------------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'no DST UPGRADE window already open' -ScriptBlock {
    $o = Connect-Db -Skill $Skill -Task $Task -Sql "SELECT property_value FROM database_properties WHERE property_name='DST_UPGRADE_STATE';"
    if (($o | Out-String) -match '(?i)UPGRADE') { throw 'upgrade window open' }
}
if ($pc -ne 0) {
    [Console]::Error.WriteLine('ERROR: a DST UPGRADE window appears open. PREPARE refuses to touch it.')
    [Console]::Error.WriteLine('       See references/runbooks.md#dst-apply to complete/abort the upgrade.')
    exit $script:EX_PRECHECK
}

$Defn = ''
if ($TargetDst) {
    $Defn = "DEFINE TARGET_DST=$TargetDst`n"
} else {
    $o = Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF`nSET FEEDBACK OFF`nSELECT 'LATEST=' || DBMS_DST.GET_LATEST_TIMEZONE_VERSION FROM dual;"
    $m = [regex]::Match(($o | Out-String), 'LATEST=([0-9]+)')
    if (-not $m.Success) {
        [Console]::Error.WriteLine('ERROR: could not resolve latest DST version from the home; set ODB_TARGET_DST.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'could not resolve home-latest DST version'
        exit $script:EX_PRECHECK
    }
    $TargetDst = $m.Groups[1].Value
    $Defn = "DEFINE TARGET_DST=$TargetDst`n"
}

[Console]::Error.WriteLine("----- DBMS_DST PREPARE analysis to DST version $TargetDst (no data change) -----")
$prep = Connect-Db -Skill $Skill -Task $Task -Sql "$Defn@$SqlDir/dst_prepare.sql"
$prepStr = $prep | Out-String
$prepStr | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
if ($prep -eq $script:EX_CONNECT) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; target = $TargetDst } -Msg 'DST PREPARE analysis failed (connect)'
    exit $script:EX_GENERAL
}

$affected = ([regex]::Match($prepStr, 'KEYVAL dst_affected_tables=([0-9]+)')).Groups[1].Value
$errors   = ([regex]::Match($prepStr, 'KEYVAL dst_error_rows=([0-9]+)')).Groups[1].Value
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'dst_affected_tables' -Value "$(if($affected){$affected}else{'unknown'})"
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'dst_error_rows' -Value "$(if($errors){$errors}else{'unknown'})"

if ($prepStr -match 'KEYVAL dst_prepare_verdict=READY') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $TargetDst; affected = $(if($affected){$affected}else{'?'}); errors = $(if($errors){$errors}else{'0'}) } -Msg 'DST PREPARE READY; proceed to T3 upgrade window when scheduled'
    [Console]::Error.WriteLine("DST PREPARE verdict: READY (affected_tables=$(if($affected){$affected}else{'?'}), error_rows=$(if($errors){$errors}else{'0'})).")
    [Console]::Error.WriteLine('Next: schedule the TIER-3 upgrade window -> references/runbooks.md#dst-apply')
    exit $script:EX_OK
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_PRECHECK; target = $TargetDst; errors = $(if($errors){$errors}else{'?'}) } -Msg 'DST PREPARE found error rows; resolve before upgrade'
    [Console]::Error.WriteLine("DST PREPARE verdict: HAS_ERRORS (error_rows=$(if($errors){$errors}else{'?'})).")
    [Console]::Error.WriteLine('Inspect sys.dst$error_table and fix offending TSTZ data BEFORE the upgrade.')
    exit $script:EX_PRECHECK
}
