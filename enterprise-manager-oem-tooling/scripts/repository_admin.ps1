# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# repository_admin.ps1 - OEM (Cloud Control) Management Repository administration.
# Behaviour-equivalent to repository_admin.sh. Dot-sources oracle-dba-common helpers.
#
# Actions: status | gather-stats | resume | pause   (see repository_admin.sh header)
# Covers the REVERSIBLE / read-heavy repository admin operations:
#   status       - read-only OMS (emctl) + repository-health probe (dba_ai_conn)
#   gather-stats - SYSMAN schema optimizer stats (supported repo path; restorable)
#   pause/resume - disable/enable SYSMAN DBMS_SCHEDULER collection jobs (reversible)
#
# Routing: emctl/emcli are HOST-boundary tools (no SQLcl MCP path). In-DB work goes
# through dba_ai_conn. DESTRUCTIVE repository work (re-create, AQ/loader reset, purge
# redesign, DROP SYSMAN, OMS/repository upgrade) is TIER-3 -> references/runbooks.md.
#
# Secrets: wallet-backed sessions only. NEVER a password on argv/env.
#
# Usage:
#   repository_admin.ps1 status                  (read-only; safe)
#   repository_admin.ps1 gather-stats --execute
#   repository_admin.ps1 resume       --execute
#   repository_admin.ps1 pause        --execute
#
# 19c & 23ai: emctl verbs and the SYSMAN stats path are EM-version-driven.

param(
    [Parameter(Position = 0)][ValidateSet('status', 'gather-stats', 'resume', 'pause',
        'drop', 'recreate', 'create', 'aq-reset', 'purge', 'move', 'relocate', '-h', '--help')]
    [string]$Action = '',
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'oem'
$Tier  = 'T2'
$EmctlBin = if ($env:ODB_EMCTL_BIN) { $env:ODB_EMCTL_BIN } else { 'emctl' }
$SqlDir   = Join-Path $PSScriptRoot '../sql'
# Destructive repository ops (DROP SYSMAN, AQ/loader reset, purge redesign, repo
# move) are refused by this T2 wrapper and routed to this T3 runbook anchor.
$Runbook  = '.claude/skills/oracle-dba/enterprise-manager-oem-tooling/references/runbooks.md#repo-destructive'

function Show-Usage {
    @"
Usage:
  repository_admin.ps1 status                  (read-only OMS + repository health; safe)
  repository_admin.ps1 gather-stats --execute   (gather SYSMAN schema optimizer stats)
  repository_admin.ps1 resume       --execute   (resume SYSMAN repository collection jobs)
  repository_admin.ps1 pause        --execute   (pause SYSMAN repository collection jobs)
T2: --dry-run is DEFAULT (prints the plan, changes nothing). --execute to act.
emctl/emcli must already be logged in out-of-band (wallet). SQLcl uses dba_ai_conn.
DESTRUCTIVE repository work (re-create, AQ reset, purge redesign, OMS/repo upgrade)
is TIER-3: see references/runbooks.md (Require-ApprovalToken), never run here.
"@ | ForEach-Object { [Console]::Error.WriteLine($_) }
}

if ($Action -in @('', '-h', '--help')) {
    Show-Usage
    if ($Action -eq '') { exit $script:EX_USAGE } else { exit $script:EX_OK }
}

# Destructive / structural verbs are refused by this T2 wrapper and routed to T3.
if ($Action -in @('drop', 'recreate', 'create', 'aq-reset', 'purge', 'move', 'relocate')) {
    [Console]::Error.WriteLine("ERROR: '$Action' is a DESTRUCTIVE/structural repository operation - refused by this T2 wrapper.")
    [Console]::Error.WriteLine("       It is TIER-3 and human-driven only. See: $Runbook")
    Show-Usage
    exit $script:EX_USAGE
}

# Reject unknown leftover args (only the dry-run flags are allowed in $Rest).
foreach ($a in $Rest) {
    if ($a -notin @('--dry-run', '--execute', '-h', '--help')) {
        [Console]::Error.WriteLine("ERROR: unknown argument '$a'"); Show-Usage; exit $script:EX_USAGE
    }
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OEM repository administration ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

$Task = "repo-$Action"

function Test-EmctlPresent { [bool](Get-Command $EmctlBin -ErrorAction SilentlyContinue) }

# Count enabled/disabled SYSMAN scheduler jobs via dba_ai_conn (digits only).
function Get-RepoJobCount {
    param([string]$EnabledFlag)   # 'TRUE' or 'FALSE'
    $out = Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='$EnabledFlag';"
    $digits = ((($out | Out-String) -replace '[^0-9]', ''))
    if ([string]::IsNullOrEmpty($digits)) { return 0 }
    # COUNT(*) returns a single integer; take the last contiguous run as the value.
    return [int]([regex]::Matches($digits, '\d+') | Select-Object -Last 1).Value
}

switch ($Action) {
    'status' {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'OMS + repository status (read-only)'
        if (Test-EmctlPresent) {
            [Console]::Error.WriteLine('=== emctl status oms -details (OMS middle tier) ===')
            $out = & $EmctlBin status oms -details 2>&1
            ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        } else {
            [Console]::Error.WriteLine("NOTE: emctl '$EmctlBin' not on PATH (run on the OMS host for OMS status).")
        }
        [Console]::Error.WriteLine('=== repository_health.sql (via dba_ai_conn, read-only) ===')
        $rc = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/repository_health.sql"
        if ($rc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome fail `
                -Extra @{ code = $script:EX_CONNECT } -Msg 'repository_health.sql via dba_ai_conn failed (non-fatal for status)'
        }
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'repository status complete'
        exit $script:EX_OK
    }

    'gather-stats' {
        $pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'SYSMAN repository schema visible' -ScriptBlock {
            $o = Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM all_users WHERE username='SYSMAN';"
            if ((($o | Out-String)) -notmatch '[1-9]') { throw 'SYSMAN not visible' }
        }
        if ($pc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
                -Extra @{ code = $script:EX_PRECHECK } -Msg 'SYSMAN not visible via dba_ai_conn; run on the repository DB with repo-admin grants'
            exit $script:EX_PRECHECK
        }
        $statsSql = @"
BEGIN
  BEGIN
    SYSMAN.gather_stats;
  EXCEPTION WHEN OTHERS THEN
    DBMS_STATS.GATHER_SCHEMA_STATS(ownname=>'SYSMAN', options=>'GATHER AUTO', cascade=>TRUE, no_invalidate=>FALSE);
  END;
END;
/
"@
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine('[dry-run] would run (via dba_ai_conn) the supported SYSMAN repository stats gather:')
            [Console]::Error.WriteLine("          SYSMAN.gather_stats;  -- (fallback: DBMS_STATS.GATHER_SCHEMA_STATS('SYSMAN'))")
            [Console]::Error.WriteLine('[dry-run] (reversible: optimizer stats are restorable via DBMS_STATS.RESTORE_SCHEMA_STATS)')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: printed SYSMAN stats-gather plan; changed nothing'
            exit $script:EX_OK
        }
        $rc = Connect-Db -Skill $Skill -Task $Task -Sql $statsSql
        if ($rc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'SYSMAN repository stats gather failed'
            exit $script:EX_GENERAL
        }
        $pc2 = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'fresh SYSMAN stats present (<1d)' -ScriptBlock {
            $o = Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM dba_tab_statistics WHERE owner='SYSMAN' AND last_analyzed > SYSDATE - 1;"
            if ((($o | Out-String)) -notmatch '[1-9]') { throw 'no fresh SYSMAN stats' }
        }
        if ($pc2 -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'repo_stats_gathered' -Value '1'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'SYSMAN repository optimizer stats gathered (restorable from history)'
        exit $script:EX_OK
    }

    'pause' {
        $pauseSql = @"
BEGIN
  FOR j IN (SELECT job_name FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='TRUE') LOOP
    BEGIN DBMS_SCHEDULER.DISABLE('SYSMAN.'||j.job_name, force=>TRUE); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END;
/
"@
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine('[dry-run] would DISABLE all enabled SYSMAN DBMS_SCHEDULER jobs (repository collection pause).')
            [Console]::Error.WriteLine("[dry-run] (reversible: 'repository_admin.ps1 resume --execute' re-enables them)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: printed repository-pause plan; changed nothing'
            exit $script:EX_OK
        }
        $before = Get-RepoJobCount -EnabledFlag 'TRUE'
        if ($before -eq 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'no enabled SYSMAN jobs; nothing to pause (idempotent noop)'
            exit $script:EX_OK
        }
        $rc = Connect-Db -Skill $Skill -Task $Task -Sql $pauseSql
        if ($rc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'repository pause (disable SYSMAN jobs) failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'all SYSMAN jobs disabled' -ScriptBlock {
            if ((Get-RepoJobCount -EnabledFlag 'TRUE') -ne 0) { throw 'SYSMAN jobs still enabled' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'repo_jobs_paused' -Value "$before"
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ paused = $before } -Msg 'repository collection paused (resume to reverse)'
        exit $script:EX_OK
    }

    'resume' {
        $resumeSql = @"
BEGIN
  FOR j IN (SELECT job_name FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='FALSE') LOOP
    BEGIN DBMS_SCHEDULER.ENABLE('SYSMAN.'||j.job_name); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END;
/
"@
        if ($script:ODB_DRY_RUN) {
            [Console]::Error.WriteLine('[dry-run] would ENABLE all disabled SYSMAN DBMS_SCHEDULER jobs (repository collection resume).')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: printed repository-resume plan; changed nothing'
            exit $script:EX_OK
        }
        $disabled = Get-RepoJobCount -EnabledFlag 'FALSE'
        if ($disabled -eq 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'no disabled SYSMAN jobs; nothing to resume (idempotent noop)'
            exit $script:EX_OK
        }
        $rc = Connect-Db -Skill $Skill -Task $Task -Sql $resumeSql
        if ($rc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'repository resume (enable SYSMAN jobs) failed'
            exit $script:EX_GENERAL
        }
        $pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'no SYSMAN jobs left disabled' -ScriptBlock {
            if ((Get-RepoJobCount -EnabledFlag 'FALSE') -ne 0) { throw 'SYSMAN jobs still disabled' } }
        if ($pc -ne 0) { exit $script:EX_POSTCHECK }
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'repo_jobs_resumed' -Value "$disabled"
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ resumed = $disabled } -Msg 'repository collection resumed'
        exit $script:EX_OK
    }
}
