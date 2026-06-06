<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | manual optimizer statistics gather ; --dry-run default ; --execute to act

.DESCRIPTION
  Manual DBMS_STATS gather (SCHEMA or TABLE) for Oracle 19c & 23ai, EE,
  single_instance / Data Guard. Behaviour-equivalent to gather_stats.sh. THIS WRAPPER
  is the only sanctioned entry point — never @ sql/gather_stats.sql directly.

  Mutates optimizer statistics only (no application data). REVERSIBLE via the stats
  history: DBMS_STATS.RESTORE_SCHEMA_STATS / RESTORE_TABLE_STATS (see
  references/runbooks.md#optimizer-param-tuning). Re-gathering can change plans across
  a whole schema, so this is gated at T2: --dry-run is the DEFAULT (previews scope and
  exits noop); --execute is required to actually gather.

  In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
  no plaintext credentials.

.PARAMETER Scope    SCHEMA or TABLE (required).
.PARAMETER Owner    Schema owner (required, identifier).
.PARAMETER Table    Table name (required when -Scope TABLE).
.PARAMETER Est      AUTO_SAMPLE_SIZE (default) or an integer percent.
.PARAMETER Cascade  TRUE (default) or FALSE.
.PARAMETER Degree   AUTO_DEGREE (default) or an integer.
.PARAMETER Execute  Actually gather. Without it, dry-run preview only.

.EXAMPLE
  .\gather_stats.ps1 -Scope SCHEMA -Owner SALES
  .\gather_stats.ps1 -Scope TABLE -Owner SALES -Table ORDERS --execute
#>
[CmdletBinding()]
param(
    [ValidateSet('SCHEMA','TABLE')][string]$Scope,
    [string]$Owner,
    [string]$Table,
    [string]$Est = 'AUTO_SAMPLE_SIZE',
    [ValidateSet('TRUE','FALSE')][string]$Cascade = 'TRUE',
    [string]$Degree = 'AUTO_DEGREE',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'performance-tuning'
$Task  = 'gather-stats'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$SqlFile = Join-Path $SqlDir 'gather_stats.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' -replace '^\s*<#','' -replace '^\s*#>','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "gather stats scope=$Scope owner=$Owner table=$Table ; --dry-run default ; --execute to act"

function Test-Ident([string]$v) { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Scope) {
    [Console]::Error.WriteLine('ERROR: -Scope must be SCHEMA or TABLE.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing scope'
    exit $script:EX_USAGE
}
if (-not $Owner -or -not (Test-Ident $Owner)) {
    [Console]::Error.WriteLine('ERROR: -Owner <SCHEMA> required and must be a valid identifier.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner'
    exit $script:EX_USAGE
}
if ($Scope -eq 'TABLE' -and (-not $Table -or -not (Test-Ident $Table))) {
    [Console]::Error.WriteLine('ERROR: -Table <TABLE> required (valid identifier) when -Scope TABLE.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid table'
    exit $script:EX_USAGE
}
if ($Est -ne 'AUTO_SAMPLE_SIZE' -and $Est -notmatch '^[0-9]+$') {
    [Console]::Error.WriteLine('ERROR: -Est must be AUTO_SAMPLE_SIZE or an integer.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid est'
    exit $script:EX_USAGE
}
if ($Degree -ne 'AUTO_DEGREE' -and $Degree -notmatch '^[0-9]+$') {
    [Console]::Error.WriteLine('ERROR: -Degree must be AUTO_DEGREE or an integer.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid degree'
    exit $script:EX_USAGE
}
if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# ----------------------------- DRY-RUN (default) ---------------------------
if ($script:ODB_DRY_RUN) {
    if ($Scope -eq 'SCHEMA') {
        [Console]::Error.WriteLine("[dry-run] WOULD gather SCHEMA stats: DBMS_STATS.GATHER_SCHEMA_STATS(ownname=>'$Owner', estimate_percent=>$Est, degree=>$Degree, cascade=>$Cascade, options=>'GATHER AUTO')")
    } else {
        [Console]::Error.WriteLine("[dry-run] WOULD gather TABLE stats: DBMS_STATS.GATHER_TABLE_STATS(ownname=>'$Owner', tabname=>'$Table', estimate_percent=>$Est, degree=>$Degree, cascade=>$Cascade)")
    }
    [Console]::Error.WriteLine('[dry-run] this can change execution plans for the scope. Re-run with --execute to gather.')
    [Console]::Error.WriteLine('[dry-run] rollback after execute: DBMS_STATS.RESTORE_*_STATS (see runbook).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ scope = $Scope; owner = $Owner; table = $(if ($Table) { $Table } else { 'NA' }) } -Msg 'dry-run preview; --execute to gather'
    exit $script:EX_OK
}

# ----------------------------- EXECUTE -------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'probe failed' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ scope = $Scope; owner = $Owner; table = $(if ($Table) { $Table } else { 'NA' }) } -Msg 'gathering optimizer statistics'

$tblDef = if ($Table) { $Table } else { '~NONE~' }
$sql = "DEFINE STAT_SCOPE=$Scope`nDEFINE STAT_OWNER=$Owner`nDEFINE STAT_TABLE=$tblDef`nDEFINE STAT_ESTPCT=$Est`nDEFINE STAT_CASCADE=$Cascade`nDEFINE STAT_DEGREE=$Degree`n@$SqlFile"
$report = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
Write-Output $report
if ($report -match '(?i)ORA-\d{5}' -and $report -notmatch '(?i)gather_stats\.sql complete') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; scope = $Scope; owner = $Owner } -Msg 'gather_stats.sql failed'
    exit $script:EX_GENERAL
}

$pred = if ($Scope -eq 'TABLE') { "table_name = UPPER('$Table')" } else { '1=1' }
$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "LAST_ANALYZED advanced for $Owner $Table" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF`nSET FEEDBACK OFF`nSET PAGESIZE 0`nSELECT CASE WHEN MAX(last_analyzed) > SYSDATE - 1 THEN 'FRESH' ELSE 'STALE' END FROM dba_tab_statistics WHERE owner = UPPER('$Owner') AND object_type='TABLE' AND $pred;" | Out-String)
    if ($out -notmatch 'FRESH') { throw 'stats not fresh' }
}
if ($post -ne $script:EX_OK) { exit $post }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ scope = $Scope; owner = $Owner; table = $(if ($Table) { $Table } else { 'NA' }) } -Msg 'statistics gathered; freshness verified'
exit $script:EX_OK
