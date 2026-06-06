# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# datapatch_apply.ps1 - Run Oracle `datapatch -verbose` to reconcile the SQL registry
# with the patched binaries (the in-database "SQL half" of an RU / one-off / OJVM
# patch). Behaviour-equivalent to datapatch_apply.sh. Datapatch is a host BINARY and
# CANNOT go through SQLcl MCP, so it runs here as a script; the read-only verification
# half (sql/datapatch_verify.sql) DOES go through SQLcl MCP on dba_ai_conn.
#
#   --dry-run (DEFAULT) run `datapatch -prereq` (analysis) + registry report; change nothing.
#   --execute           run `datapatch -verbose`, then verify via SQLcl.
#
# Idempotent: datapatch reports "Nothing to apply/rollback" when already reconciled => noop.
#
# ROLLBACK: documented backout is `"$DatapatchBin" -rollback <patch_id> -verbose` then
# sql/post_change_verify.sql; if the registry cannot be recovered, FLASHBACK DATABASE to
# the guaranteed restore point taken before the window. Full steps + token gate:
# references/runbooks.md#patch-rollback. On --execute this script logs a WARNING if no
# guaranteed restore point exists (surfaced as a backout risk; it does not create one).
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_ORACLE_HOME (default $ORACLE_HOME), ODB_ORACLE_SID (default $ORACLE_SID),
#   ODB_DATAPATCH_BIN (default $OH\OPatch\datapatch.bat), ODB_EXPECT_PATCH (assert present).
# 19c & 23ai: datapatch flags identical. See references/version-notes.md.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill  = 'patching'
$Task   = 'datapatch'
$Tier   = 'T2'
$SqlDir = Join-Path $PSScriptRoot '../sql'

$OracleHome = if ($env:ODB_ORACLE_HOME) { $env:ODB_ORACLE_HOME } elseif ($env:ORACLE_HOME) { $env:ORACLE_HOME } else { '' }
$OracleSid  = if ($env:ODB_ORACLE_SID) { $env:ODB_ORACLE_SID } elseif ($env:ORACLE_SID) { $env:ORACLE_SID } else { '' }
$DatapatchBin = if ($env:ODB_DATAPATCH_BIN) { $env:ODB_DATAPATCH_BIN } else { '' }
$ExpectPatch  = if ($env:ODB_EXPECT_PATCH) { $env:ODB_EXPECT_PATCH } else { '' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'datapatch reconcile SQL registry ; --dry-run default (=-prereq), --execute to apply'

foreach ($a in $Args) {
    if ($a -eq '-h' -or $a -eq '--help') {
        Write-Output 'Usage: datapatch_apply.ps1 [--dry-run|--execute]  (inputs via ODB_* env vars; see header)'
        exit $script:EX_OK
    }
}

Require-DryRun -Argv $Args | Out-Null

if (-not $OracleHome) {
    [Console]::Error.WriteLine('ERROR: ORACLE_HOME not set (set ORACLE_HOME or ODB_ORACLE_HOME).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'ORACLE_HOME unset'
    exit $script:EX_USAGE
}
if (-not $DatapatchBin) { $DatapatchBin = Join-Path $OracleHome 'OPatch/datapatch.bat' }
if ($OracleSid) { $env:ORACLE_SID = $OracleSid }
$env:ORACLE_HOME = $OracleHome

if ("$OracleHome$OracleSid$ExpectPatch" -match '.+/.+@' -or "$OracleHome$OracleSid$ExpectPatch" -match '(?i)password=') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in args'
    exit $script:EX_SECRET
}

# ---- DRY-RUN ---------------------------------------------------------------
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] ORACLE_HOME=$OracleHome  ORACLE_SID=$(if($OracleSid){$OracleSid}else{'<inherited>'})")
    [Console]::Error.WriteLine("[dry-run] WOULD run on --execute:  `"$DatapatchBin`" -verbose")
    [Console]::Error.WriteLine("[dry-run] Running ANALYSIS only now:  `"$DatapatchBin`" -prereq")
    if (Test-Path $DatapatchBin) {
        $pr = & $DatapatchBin -prereq 2>&1
        ($pr | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    } else {
        [Console]::Error.WriteLine("[dry-run] datapatch not executable at '$DatapatchBin' (still a safe preview).")
    }
    [Console]::Error.WriteLine('[dry-run] Current SQL registry (via SQLcl dba_ai_conn, read-only):')
    Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/registry_patch_status.sql" | Out-Null
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ home = $OracleHome } -Msg 'dry-run: datapatch -prereq + registry report; applied nothing'
    exit $script:EX_OK
}

# ---- EXECUTE ---------------------------------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'datapatch binary present' -ScriptBlock {
    if (-not (Test-Path $DatapatchBin)) { throw 'datapatch missing' }
}
if ($pc -ne 0) {
    [Console]::Error.WriteLine("ERROR: datapatch not executable at '$DatapatchBin'.")
    exit $script:EX_PRECHECK
}

$dbpc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'database OPEN READ WRITE' -ScriptBlock {
    $o = Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT open_mode FROM v$database;'
    if (($o | Out-String) -notmatch '(?i)READ WRITE') { throw 'db not open' }
}
if ($dbpc -ne 0) {
    [Console]::Error.WriteLine('ERROR: database is not OPEN READ WRITE; datapatch needs an open DB (open PDBs too).')
    exit $script:EX_PRECHECK
}

# Advisory backout-anchor check (non-fatal): warn if no guaranteed restore point exists.
$grpOut = ''
try { $grpOut = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 'KEYVAL grp_count=' || TO_CHAR(COUNT(*)) FROM v`$restore_point WHERE guarantee_flashback_database='YES';" | Out-String) } catch { $grpOut = '' }
if ($grpOut -match 'KEYVAL grp_count=0') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ grp_count = 0 } -Msg "WARNING: no guaranteed restore point exists; a failed datapatch can only be backed out via 'datapatch -rollback' (no FLASHBACK anchor). See references/runbooks.md#patch-rollback"
    [Console]::Error.WriteLine('WARNING: no guaranteed restore point found. Recommended backout anchor is missing.')
    [Console]::Error.WriteLine("         If datapatch fails mid-PDB, backout is 'datapatch -rollback' only (no FLASHBACK).")
    [Console]::Error.WriteLine('         Consider creating one first (backup-and-recovery/scripts/restore_point.ps1 create).')
}

[Console]::Error.WriteLine('----- datapatch -verbose -----')
$dpOut = & $DatapatchBin -verbose 2>&1
$dpRc  = $LASTEXITCODE
$dpStr = $dpOut | Out-String
$dpStr | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

if ($dpRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "datapatch -verbose exited $dpRc"
    exit $script:EX_GENERAL
}

if ($dpStr -match '(?i)Nothing to (apply|roll ?back)|No patches') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ home = $OracleHome } -Msg 'datapatch: registry already reconciled (nothing to do)'
    [Console]::Error.WriteLine('datapatch: nothing to apply/rollback — SQL registry already matches binaries.')
    exit $script:EX_OK
}

$verify = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'datapatch_verify verdict=PASS' -ScriptBlock {
    $defn = ''
    if ($ExpectPatch) { $defn = "DEFINE PATCH_ID=$ExpectPatch`n" }
    $o = Connect-Db -Skill $Skill -Task $Task -Sql "$defn@$SqlDir/datapatch_verify.sql"
    $s = $o | Out-String
    $s | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    if ($s -notmatch 'KEYVAL datapatch_verdict=PASS') { throw 'verify FAIL' }
}
if ($verify -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'datapatch ran but registry verification failed'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'datapatch_applied' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ home = $OracleHome; expect = $(if($ExpectPatch){$ExpectPatch}else{'none'}) } -Msg 'datapatch applied and SQL registry verified'
exit $script:EX_OK
