# TIER: T2 | REVERSIBLE | materialized-view replication refresh ; --dry-run default ; --execute to act
#
# On-demand refresh of replication materialized views (MVs over DB links / snapshots)
# and refresh groups, for Oracle DB 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to mview_refresh.sh.
#
# Why T2 (reversible): a refresh recomputes the MV from its master(s). It does NOT drop
# the MV, the MV log, or master data; re-running it just re-syncs. It can be a heavy
# workload, so it is gated by the dry-run default + explicit -Execute, with a precheck
# (targets exist) and a postcheck (targets now FRESH).
#
# Idempotency: a read-only staleness check runs first. If every target is already FRESH,
# the refresh is a clean no-op (exit 0) unless -Force is given.
#
# In-DB only: all work goes through SQLcl saved connection dba_ai_conn (wallet). The
# host wrapper just enforces tiering, idempotency, dry-run and logging. No SYSDBA,
# no plaintext credentials.
#
# Usage:
#   .\mview_refresh.ps1 -Mviews HR.MV_SALES,HR.MV_CUST [-Method F|C|?|A] [-NonAtomic] [-Execute]
#   .\mview_refresh.ps1 -Group  HR.RG_SALES [-Execute]
#   .\mview_refresh.ps1 -Mviews HR.MV_SALES -Force [-Execute]     # refresh even if FRESH
#
# Options:
#   -Mviews CSV   comma-separated OWNER.MVIEW list  (mutually exclusive with -Group)
#   -Group  NAME  refresh-group name OWNER.GROUP    (atomic group refresh)
#   -Method CHAR  F=fast C=complete ?=force A=always  (default ?)
#   -NonAtomic    atomic_refresh=FALSE (faster, less consistent; default atomic TRUE)
#   -Force        refresh even if targets already report FRESH (skip the no-op short-circuit)
#   -Execute      actually refresh (otherwise dry-run preview only)
#   -DryRun       force preview (default)
#   -Help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck).

[CmdletBinding()]
param(
    [string]$Mviews = '',
    [string]$Group = '',
    [string]$Method = '?',
    [switch]$NonAtomic,
    [switch]$Force,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Task  = 'mview-refresh'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 36 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

# Enforce T2 contract: dry-run DEFAULT, -Execute required to act.
$argv = @()
if ($Execute) { $argv += '--execute' } elseif ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
$dry = [bool]$global:ODB_DRY_RUN

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'materialized view refresh ; --dry-run default ; --execute to act'

# ---- validate target selection ----
if (-not $Mviews -and -not $Group) {
    [Console]::Error.WriteLine('ERROR: specify -Mviews CSV or -Group NAME.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $dry -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'no target selected'
    exit $script:EX_USAGE
}
if ($Mviews -and $Group) {
    [Console]::Error.WriteLine('ERROR: -Mviews and -Group are mutually exclusive.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $dry -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'conflicting target selection'
    exit $script:EX_USAGE
}
if ('F','C','?','A' -notcontains $Method) {
    [Console]::Error.WriteLine('ERROR: -Method must be one of F|C|?|A.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $dry -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "bad method '$Method'"
    exit $script:EX_USAGE
}

# Names: allow OWNER.OBJECT[,OWNER.OBJECT...] identifiers only — no quotes/spaces/semicolons
# so nothing can be injected into the DEFINE / PL-SQL payload.
$target = if ($Mviews) { $Mviews } else { $Group }
$idRe = '^[A-Za-z][A-Za-z0-9_$#]*(\.[A-Za-z][A-Za-z0-9_$#]*)?(,[A-Za-z][A-Za-z0-9_$#]*(\.[A-Za-z][A-Za-z0-9_$#]*)?)*$'
if ($target -notmatch $idRe) {
    [Console]::Error.WriteLine("ERROR: target list '$target' contains invalid identifier characters.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $dry -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid target identifiers'
    exit $script:EX_USAGE
}

$atomic = if ($NonAtomic) { 'FALSE' } else { 'TRUE' }
$kind   = if ($Group) { 'GROUP' } else { 'MVIEW' }

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $dry -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# ---- idempotency: read current staleness (read-only). Skip if all FRESH (unless -Force). ----
$allFresh = $false
if ($kind -eq 'MVIEW' -and -not $Force) {
    $staleSql = @"
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT COUNT(*) FROM dba_mviews
 WHERE owner||'.'||mview_name IN (
   SELECT UPPER(REGEXP_SUBSTR('$Mviews','[^,]+',1,LEVEL)) FROM dual
   CONNECT BY REGEXP_SUBSTR('$Mviews','[^,]+',1,LEVEL) IS NOT NULL)
   AND staleness NOT IN ('FRESH');
"@
    $sres = @(Connect-Db -Skill $Skill -Task $Task -Sql $staleSql)
    if ($sres.Count -gt 1) {
        $stxt = ($sres[0..($sres.Count - 2)] -join "`n")
        # COUNT of NON-FRESH targets is 0 -> all fresh -> no-op.
        if ($stxt -match '(^|\s)0(\s|$)') { $allFresh = $true }
    }
}

if ($allFresh) {
    [Console]::Error.WriteLine('[noop] all target MVs already FRESH; nothing to refresh (use -Force to override).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $dry -Outcome noop -Extra @{ target = $target } -Msg 'all targets FRESH; idempotent no-op'
    exit $script:EX_OK
}

# ---- DRY-RUN preview ----
if ($dry) {
    [Console]::Error.WriteLine("----- [dry-run] would refresh ($kind) -----")
    [Console]::Error.WriteLine("  targets : $target")
    if ($kind -eq 'MVIEW') {
        [Console]::Error.WriteLine("  method  : $Method   atomic: $atomic")
        [Console]::Error.WriteLine("  via     : DBMS_MVIEW.REFRESH(list=>'$Mviews', method=>'$Method', atomic_refresh=>$atomic)")
    } else {
        [Console]::Error.WriteLine("  via     : DBMS_REFRESH.REFRESH('$Group')  [19c legacy]")
        [Console]::Error.WriteLine("            on 23ai (DBMS_REFRESH desupported) -> falls back to DBMS_MVIEW.REFRESH over the group's member MVs")
    }
    [Console]::Error.WriteLine('  (run sql/mview_status.sql first to confirm staleness)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ target = $target; kind = $kind; method = $Method; atomic = $atomic } -Msg 'dry-run preview; --execute to refresh'
    exit $script:EX_OK
}

# ---- EXECUTE ----
# Precheck: every named target exists as an MV (or the group exists). Routed through Connect-Db.
if ($kind -eq 'MVIEW') {
    $preSql = @"
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT CASE WHEN COUNT(*) =
            (SELECT COUNT(*) FROM dual
             CONNECT BY REGEXP_SUBSTR('$Mviews','[^,]+',1,LEVEL) IS NOT NULL)
       THEN 'PRECHECK_OK' ELSE 'PRECHECK_MISSING' END
  FROM dba_mviews
 WHERE owner||'.'||mview_name IN (
   SELECT UPPER(REGEXP_SUBSTR('$Mviews','[^,]+',1,LEVEL)) FROM dual
   CONNECT BY REGEXP_SUBSTR('$Mviews','[^,]+',1,LEVEL) IS NOT NULL);
"@
} else {
    # Refresh groups are 19c-legacy: DBA_RGROUP may be ABSENT on 23ai. Probe first so the
    # precheck doesn't ORA-00942; on 23ai resolve members via DBA_RCHILD instead.
    $preSql = @"
SET HEADING OFF FEEDBACK OFF SERVEROUTPUT ON PAGESIZE 0
DECLARE
  v_has_rgroup PLS_INTEGER;
  v_n          PLS_INTEGER := 0;
  v_owner      VARCHAR2(128) := UPPER(REGEXP_SUBSTR('$Group','[^.]+',1,1));
  v_name       VARCHAR2(128) := UPPER(REGEXP_SUBSTR('$Group','[^.]+',1,2));
BEGIN
  IF v_name IS NULL THEN v_name := v_owner; v_owner := NULL; END IF;
  SELECT COUNT(*) INTO v_has_rgroup
    FROM all_views WHERE owner='SYS' AND view_name='DBA_RGROUP';
  IF v_has_rgroup > 0 THEN
    EXECUTE IMMEDIATE
      'SELECT COUNT(*) FROM dba_rgroup WHERE owner||''.''||name = :g OR name = :n'
      INTO v_n USING UPPER('$Group'), v_name;
  ELSE
    BEGIN
      EXECUTE IMMEDIATE
        'SELECT COUNT(*) FROM dba_rchild WHERE name = :n AND (:o IS NULL OR owner = :o)'
        INTO v_n USING v_name, v_owner, v_owner;
    EXCEPTION WHEN OTHERS THEN v_n := 0; END;
  END IF;
  IF v_n > 0 THEN DBMS_OUTPUT.PUT_LINE('PRECHECK_OK');
  ELSE DBMS_OUTPUT.PUT_LINE('PRECHECK_MISSING'); END IF;
END;
/
"@
}

$preBlock = {
    $r = @(Connect-Db -Skill $Skill -Task $Task -Sql $preSql)
    if ($r.Count -lt 1) { throw 'precheck: no output' }
    $rc = [int]$r[-1]
    $txt = if ($r.Count -gt 1) { ($r[0..($r.Count - 2)] -join "`n") } else { '' }
    if ($rc -ne 0) { throw 'precheck: connect failed' }
    if ($txt -notmatch 'PRECHECK_OK') { throw 'precheck: target(s) missing' }
}
if ((Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'refresh targets exist' -ScriptBlock $preBlock) -ne $script:EX_OK) {
    exit $script:EX_PRECHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $target; kind = $kind; method = $Method; atomic = $atomic } -Msg 'starting MV refresh'

$refreshSql = @"
DEFINE MV_LIST=$target
DEFINE MV_KIND=$kind
DEFINE MV_METHOD=$Method
DEFINE MV_ATOMIC=$atomic
@$SqlDir/mview_refresh.sql
"@
$rres = @(Connect-Db -Skill $Skill -Task $Task -Sql $refreshSql)
$rrc  = if ($rres.Count -ge 1) { [int]$rres[-1] } else { $script:EX_GENERAL }
if ($rres.Count -gt 1) { Write-Output (($rres[0..($rres.Count - 2)] -join "`n")) }
if ($rrc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; target = $target } -Msg 'MV refresh failed'
    exit $script:EX_GENERAL
}

# ---- Postcheck: MV targets now FRESH (group targets resolve through their members) ----
if ($kind -eq 'MVIEW') {
    $postSql = @"
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT COUNT(*) FROM dba_mviews
 WHERE owner||'.'||mview_name IN (
   SELECT UPPER(REGEXP_SUBSTR('$Mviews','[^,]+',1,LEVEL)) FROM dual
   CONNECT BY REGEXP_SUBSTR('$Mviews','[^,]+',1,LEVEL) IS NOT NULL)
   AND staleness NOT IN ('FRESH');
"@
    $postBlock = {
        $r = @(Connect-Db -Skill $Skill -Task $Task -Sql $postSql)
        if ($r.Count -lt 1) { throw 'postcheck: no output' }
        $rc = [int]$r[-1]
        $txt = if ($r.Count -gt 1) { ($r[0..($r.Count - 2)] -join "`n") } else { '' }
        if ($rc -ne 0) { throw 'postcheck: connect failed' }
        if ($txt -notmatch '(^|\s)0(\s|$)') { throw 'postcheck: targets still stale' }
    }
    if ((Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'all target MVs FRESH after refresh' -ScriptBlock $postBlock) -ne $script:EX_OK) {
        exit $script:EX_POSTCHECK
    }
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'mview_refresh_rc' -Value '0'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = $target; kind = $kind } -Msg 'MV refresh completed'
exit $script:EX_OK
