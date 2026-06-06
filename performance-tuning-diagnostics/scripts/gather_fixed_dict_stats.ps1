<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | gather FIXED-OBJECT and/or DATA-DICTIONARY statistics ; --dry-run default ; --execute to act

.DESCRIPTION
  Gather fixed-object (X$) and/or data-dictionary (SYS) statistics for Oracle 19c &
  23ai, EE, single_instance / Data Guard. Behaviour-equivalent to
  gather_fixed_dict_stats.sh. THIS WRAPPER is the only sanctioned entry point — never
  @ sql/gather_fixed_dict_stats.sql directly.

  Mutates dictionary / fixed-object stats only. REVERSIBLE via the stats history:
  DBMS_STATS.RESTORE_DICTIONARY_STATS / RESTORE_FIXED_OBJECTS_STATS (see
  references/runbooks.md#optimizer-param-tuning). Gated at T2: --dry-run is the DEFAULT
  (previews the calls and exits noop); --execute is required to gather.

  In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
  no plaintext credentials.

.PARAMETER Kind     FIXED (X$ behind V$ views) | DICT (SYS dictionary) | BOTH (default).
.PARAMETER Execute  Actually gather. Without it, dry-run preview only.

.EXAMPLE
  .\gather_fixed_dict_stats.ps1
  .\gather_fixed_dict_stats.ps1 -Kind DICT --execute
#>
[CmdletBinding()]
param(
    [ValidateSet('FIXED','DICT','BOTH')][string]$Kind = 'BOTH',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'performance-tuning'
$Task  = 'gather-fixed-dict-stats'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$SqlFile = Join-Path $SqlDir 'gather_fixed_dict_stats.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 |
        ForEach-Object { $_ -replace '^#\s?','' -replace '^\s*<#','' -replace '^\s*#>','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "gather fixed/dict stats kind=$Kind ; --dry-run default ; --execute to act"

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
    if ($Kind -ne 'DICT')  { [Console]::Error.WriteLine('[dry-run] WOULD run DBMS_STATS.GATHER_FIXED_OBJECTS_STATS') }
    if ($Kind -ne 'FIXED') { [Console]::Error.WriteLine('[dry-run] WOULD run DBMS_STATS.GATHER_DICTIONARY_STATS (GATHER AUTO)') }
    [Console]::Error.WriteLine('[dry-run] rollback after execute: DBMS_STATS.RESTORE_DICTIONARY_STATS / RESTORE_FIXED_OBJECTS_STATS (see runbook).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ kind = $Kind } -Msg 'dry-run preview; --execute to gather'
    exit $script:EX_OK
}

# ----------------------------- EXECUTE -------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'probe failed' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ kind = $Kind } -Msg 'gathering fixed/dictionary statistics'

$report = (Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE STAT_KIND=$Kind`n@$SqlFile" | Out-String)
Write-Output $report
if ($report -match '(?i)ORA-\d{5}' -and $report -notmatch '(?i)gather_fixed_dict_stats\.sql complete') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; kind = $Kind } -Msg 'gather_fixed_dict_stats.sql failed'
    exit $script:EX_GENERAL
}

switch ($Kind) {
    'FIXED' { $q = "SELECT CASE WHEN MAX(last_analyzed) > SYSDATE-1 THEN 'FRESH' ELSE 'STALE' END FROM dba_tab_statistics WHERE object_type='FIXED TABLE';" }
    'DICT'  { $q = "SELECT CASE WHEN MAX(last_analyzed) > SYSDATE-1 THEN 'FRESH' ELSE 'STALE' END FROM dba_tab_statistics WHERE owner='SYS' AND object_type='TABLE';" }
    default { $q = "SELECT CASE WHEN MAX(last_analyzed) > SYSDATE-1 THEN 'FRESH' ELSE 'STALE' END FROM dba_tab_statistics WHERE object_type='FIXED TABLE' OR (owner='SYS' AND object_type='TABLE');" }
}
$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "fixed/dict stats freshness advanced (kind=$Kind)" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF`nSET FEEDBACK OFF`nSET PAGESIZE 0`n$q" | Out-String)
    if ($out -notmatch 'FRESH') { throw 'stats not fresh' }
}
if ($post -ne $script:EX_OK) { exit $post }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ kind = $Kind } -Msg 'fixed/dictionary statistics gathered; freshness verified'
exit $script:EX_OK
