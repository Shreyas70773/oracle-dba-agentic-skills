# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set=T2 (--dry-run default ; --execute to act)
#
# lb_config.ps1 - Tune a service's connection / runtime load-balancing attributes
# (CLB_GOAL / GOAL[RLB] / FAN) on an EXISTING database service. Behaviour-equivalent
# to lb_config.sh: the GATED T2 wrapper that fronts sql/service_set_lb_attrs.sql.
# It validates the requested attributes against an allow-list FIRST, previews by
# DEFAULT (--dry-run), and only invokes Connect-Db on the explicit --execute path.
# Dot-sources oracle-dba-common helpers; never reinvents the dry-run/log/connect guards.
#
# Why a wrapper and not a bare SQL invocation: changing CLB_GOAL/GOAL/FAN MUTATES the
# service (DBMS_SERVICE.MODIFY_SERVICE) -> T2 action -> MUST be --dry-run by default
# with an explicit --execute gate (conventions section 7). This wrapper supplies that
# gate and validates the substitution DEFINEs before they flow into the PL/SQL.
#
# NOTE: for CLUSTER-MANAGED (srvctl-created) services on RAC the cluster (OCR) is the
# source of truth -> prefer 'srvctl modify service -clbgoal/-rlbgoal/-notification'
# (runbook #app-continuity / scripts/rac_service.ps1). This SQL path is the
# single-instance / non-CRS fallback and the verification helper.
#
# Subcommands:
#   show   -Service SVC                                  (T1) read-only LB posture (load_balancing_check.sql)
#   set    -Service SVC -Clb LONG|SHORT \
#          -Rlb NONE|SERVICE_TIME|THROUGHPUT \
#          -Fan TRUE|FALSE                                (T2) set CLB/RLB/FAN ; idempotent
#
# Allow-lists (validated BEFORE any DB call):
#   SERVICE : valid Oracle identifier AND confirmed present in DBA_SERVICES (set path)
#   CLB     : LONG | SHORT ; RLB : NONE | SERVICE_TIME | THROUGHPUT ; FAN : TRUE | FALSE
#
# Usage:
#   .\lb_config.ps1 show -Service OLTP_SVC
#   .\lb_config.ps1 set  -Service OLTP_SVC -Clb LONG -Rlb SERVICE_TIME -Fan TRUE            # preview (default)
#   .\lb_config.ps1 set  -Service OLTP_SVC -Clb LONG -Rlb SERVICE_TIME -Fan TRUE --execute  # apply
#
# Secrets: none on argv. SQLcl connects via the wallet alias dba_ai_conn only.
# 19c & 23ai EE: DBMS_SERVICE attribute surface identical.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Service,
    [string]$Clb,
    [string]$Rlb,
    [string]$Fan,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'rac'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$LbSql    = Join-Path $PSScriptRoot '../sql/service_set_lb_attrs.sql'
$CheckSql = Join-Path $PSScriptRoot '../sql/load_balancing_check.sql'

function Show-Usage {
    [Console]::Error.WriteLine(@"
Usage: lb_config.ps1 <show|set> -Service <svc> [-Clb LONG|SHORT] [-Rlb NONE|SERVICE_TIME|THROUGHPUT] [-Fan TRUE|FALSE] [--dry-run|--execute]
  show   -Service <svc>                              read-only LB posture (T1)
  set    -Service <svc> -Clb .. -Rlb .. -Fan ..      tune CLB_GOAL/GOAL/FAN (T2; --dry-run default, --execute to act)
Allow-list: Clb in {LONG,SHORT}; Rlb in {NONE,SERVICE_TIME,THROUGHPUT}; Fan in {TRUE,FALSE};
            Service a valid identifier that must already exist in DBA_SERVICES.
NOTE: on CLUSTER-MANAGED services prefer 'srvctl modify service -clbgoal/-rlbgoal/-notification'
      (runbook #app-continuity); this SQL path is the single-instance / non-CRS fallback.
"@)
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('show', 'set')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected show|set).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}$') }

if (-not $Service -or -not (Test-Ident $Service)) {
    [Console]::Error.WriteLine('ERROR: -Service <svc> required and must be a valid identifier.')
    Write-LogEvent -Skill $Skill -Task "lb-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Service'
    exit $script:EX_USAGE
}

# ============================ SHOW (T1) ====================================
if ($Subcommand -eq 'show') {
    $Tier = 'T1'; $Task = 'lb-show'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note "load-balancing posture for $Service (read-only)"
    $rc = Connect-Db -Skill $Skill -Task $Task -Sql "@$CheckSql"
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT; svc = $Service } -Msg 'load_balancing_check.sql connect failed'
        exit $script:EX_CONNECT
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ svc = $Service } -Msg 'LB posture reported'
    exit $script:EX_OK
}

# ============================ SET (T2) =====================================
$Tier = 'T2'; $Task = 'lb-set'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# Allow-list every mutating attribute BEFORE it can reach the PL/SQL bind.
$Clb = $Clb.ToUpper(); $Rlb = $Rlb.ToUpper(); $Fan = $Fan.ToUpper()
if ($Clb -notin @('LONG', 'SHORT')) { [Console]::Error.WriteLine("ERROR: -Clb must be LONG|SHORT (got '$Clb')."); Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE; svc = $Service } -Msg 'invalid -Clb'; exit $script:EX_USAGE }
if ($Rlb -notin @('NONE', 'SERVICE_TIME', 'THROUGHPUT')) { [Console]::Error.WriteLine("ERROR: -Rlb must be NONE|SERVICE_TIME|THROUGHPUT (got '$Rlb')."); Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE; svc = $Service } -Msg 'invalid -Rlb'; exit $script:EX_USAGE }
if ($Fan -notin @('TRUE', 'FALSE')) { [Console]::Error.WriteLine("ERROR: -Fan must be TRUE|FALSE (got '$Fan')."); Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE; svc = $Service } -Msg 'invalid -Fan'; exit $script:EX_USAGE }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "set $Service CLB=$Clb RLB=$Rlb FAN=$Fan ; --dry-run default, --execute (undo: re-run with prior values)"

# Precheck: the service must already exist in DBA_SERVICES (we tune, we do not create).
# Connect-Db only surfaces SQLcl's exit code, so the SQL must EXIT non-zero when the
# service is absent (a SELECT returning 0 rows still exits 0). Force an error - this
# is behaviour-equivalent to lb_config.sh svc_exists().
$pre = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "service $Service exists in DBA_SERVICES" -ScriptBlock {
    $sql = @"
WHENEVER SQLERROR EXIT 3
BEGIN
  FOR r IN (SELECT 1 FROM dba_services WHERE UPPER(name)=UPPER('$Service')) LOOP RETURN; END LOOP;
  RAISE_APPLICATION_ERROR(-20002, 'service not found');
END;
/
"@
    $r = Connect-Db -Skill $Skill -Task "$Task-precheck" -Sql $sql
    if ($r -ne $script:EX_OK) { throw 'service not found in DBA_SERVICES' }
}
if ($pre -ne $script:EX_OK) {
    [Console]::Error.WriteLine('HINT: create/relocate the cluster-managed service via srvctl first (scripts/rac_service.ps1); this tunes an existing service only.')
    exit $script:EX_PRECHECK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would set service $Service -> CLB_GOAL=$Clb GOAL=$Rlb FAN=$Fan -----")
    [Console]::Error.WriteLine("(would run: DEFINE SVC=$Service DEFINE CLB=$Clb DEFINE RLB=$Rlb DEFINE FAN=$Fan @sql/service_set_lb_attrs.sql via dba_ai_conn)")
    [Console]::Error.WriteLine('(reversible: re-run with the prior CLB/RLB/FAN values; the SQL no-ops if already matching)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ svc = $Service; clb = $Clb; rlb = $Rlb; fan = $Fan } -Msg 'dry-run preview; --execute to apply LB attrs'
    exit $script:EX_OK
}

# ---- execute path: only here do we run the mutating SQL ----
$defines = "DEFINE SVC=$Service`nDEFINE CLB=$Clb`nDEFINE RLB=$Rlb`nDEFINE FAN=$Fan`n@$LbSql"
$rc = Connect-Db -Skill $Skill -Task $Task -Sql $defines
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; svc = $Service } -Msg 'service_set_lb_attrs.sql failed'
    exit $script:EX_GENERAL
}

# Postcheck: confirm the service now reports the requested attributes. Must EXIT
# non-zero when the attributes did NOT take (0 rows otherwise exits 0 from SQLcl) -
# behaviour-equivalent to lb_config.sh verify_lb().
$pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "service $Service has CLB=$Clb RLB=$Rlb FAN=$Fan" -ScriptBlock {
    $sql = @"
WHENEVER SQLERROR EXIT 7
BEGIN
  FOR r IN (SELECT 1 FROM dba_services WHERE UPPER(name)=UPPER('$Service')
            AND clb_goal='$Clb' AND goal='$Rlb' AND aq_ha_notifications='$Fan') LOOP RETURN; END LOOP;
  RAISE_APPLICATION_ERROR(-20003, 'LB attributes not applied');
END;
/
"@
    $r = Connect-Db -Skill $Skill -Task "$Task-postcheck" -Sql $sql
    if ($r -ne $script:EX_OK) { throw 'attributes not applied' }
}
if ($pc -ne $script:EX_OK) { exit $pc }
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'service_lb_configured' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ svc = $Service; clb = $Clb; rlb = $Rlb; fan = $Fan } -Msg 'LB attrs applied; undo by re-running with prior values'
exit $script:EX_OK
