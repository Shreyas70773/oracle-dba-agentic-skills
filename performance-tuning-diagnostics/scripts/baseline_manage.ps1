<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | SQL Plan Baseline toggles/loads (DROP is T3 runbook) ; --dry-run default ; --execute to act

.DESCRIPTION
  Manage SQL Plan Baselines (DBMS_SPM) for Oracle 19c & 23ai, EE, single_instance /
  Data Guard. Behaviour-equivalent to baseline_manage.sh. THIS WRAPPER is the only
  sanctioned entry point — never @ sql/baseline_manage.sql directly.

  REVERSIBLE actions ONLY: LOAD_CACHE | LOAD_AWR | ENABLE | DISABLE | FIX | UNFIX.
  Gated at T2: --dry-run is the DEFAULT (previews and exits noop); --execute to act.

  DROP IS NOT SUPPORTED HERE. Dropping a baseline can permanently lose the accepted
  plan = TIER 3 / DESTRUCTIVE -> references/runbooks.md#baseline-drop (approval-token
  gated). Passing -Action DROP is refused with a pointer to that runbook.

  In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
  no plaintext credentials.

.PARAMETER Action   LOAD_CACHE | LOAD_AWR | ENABLE | DISABLE | FIX | UNFIX (DROP refused).
.PARAMETER Handle   SQL_HANDLE (required for ENABLE/DISABLE/FIX/UNFIX).
.PARAMETER Plan     plan_name or ALL (default ALL).
.PARAMETER SqlId    sql_id (required for LOAD_CACHE / LOAD_AWR).
.PARAMETER BeginSnap / EndSnap   AWR snap range (required for LOAD_AWR).
.PARAMETER Execute  Actually act. Without it, dry-run preview only.

.EXAMPLE
  .\baseline_manage.ps1 -Action ENABLE -Handle SQL_abc123
  .\baseline_manage.ps1 -Action LOAD_CACHE -SqlId 7x9abcd1234ef --execute
#>
[CmdletBinding()]
param(
    [ValidateSet('LOAD_CACHE','LOAD_AWR','ENABLE','DISABLE','FIX','UNFIX','DROP')][string]$Action,
    [string]$Handle,
    [string]$Plan = 'ALL',
    [string]$SqlId,
    [int]$BeginSnap = 0,
    [int]$EndSnap = 0,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill       = 'performance-tuning'
$Task        = 'baseline-manage'
$Tier        = 'T2'
$DropRunbook = 'references/runbooks.md#baseline-drop'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$SqlFile = Join-Path $SqlDir 'baseline_manage.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' -replace '^\s*<#','' -replace '^\s*#>','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "baseline action=$Action handle=$Handle ; --dry-run default ; --execute to act"

# Hard refuse DROP: it is T3.
if ($Action -eq 'DROP') {
    [Console]::Error.WriteLine('ERROR: -Action DROP is TIER 3 / DESTRUCTIVE and is NOT performed by this T2 wrapper.')
    [Console]::Error.WriteLine('       Dropping a baseline can permanently lose the accepted plan.')
    [Console]::Error.WriteLine("       Follow the approval-token-gated runbook: $DropRunbook")
    Write-LogEvent -Skill $Skill -Task $Task -Tier T3 -DryRun $true -Outcome blocked -Extra @{ code = $script:EX_APPROVAL } -Msg "DROP refused at T2; use runbook $DropRunbook"
    exit $script:EX_APPROVAL
}
if (-not $Action) {
    [Console]::Error.WriteLine('ERROR: -Action must be LOAD_CACHE|LOAD_AWR|ENABLE|DISABLE|FIX|UNFIX.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing action'
    exit $script:EX_USAGE
}

function Test-SqlId([string]$v) { return ($v -match '^[0-9a-z]{13}$') }
switch -Regex ($Action) {
    'ENABLE|DISABLE|FIX|UNFIX' {
        if (-not $Handle -or $Handle -notmatch '^[A-Za-z0-9_]{1,64}$') {
            [Console]::Error.WriteLine("ERROR: -Handle <SQL_HANDLE> required for $Action.")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid handle'
            exit $script:EX_USAGE
        }
        if ($Plan -ne 'ALL' -and $Plan -notmatch '^[A-Za-z0-9_$#]{1,128}$') {
            [Console]::Error.WriteLine('ERROR: -Plan must be ALL or a valid plan_name.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid plan'
            exit $script:EX_USAGE
        }
    }
    'LOAD_CACHE' {
        if (-not (Test-SqlId $SqlId)) {
            [Console]::Error.WriteLine('ERROR: -SqlId <13-char sql_id> required for LOAD_CACHE.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid sqlid'
            exit $script:EX_USAGE
        }
    }
    'LOAD_AWR' {
        if (-not (Test-SqlId $SqlId)) {
            [Console]::Error.WriteLine('ERROR: -SqlId <13-char sql_id> required for LOAD_AWR.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid sqlid'
            exit $script:EX_USAGE
        }
        if ($BeginSnap -le 0 -or $EndSnap -le 0) {
            [Console]::Error.WriteLine('ERROR: -BeginSnap and -EndSnap (positive) required for LOAD_AWR.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid snap range'
            exit $script:EX_USAGE
        }
    }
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
    switch ($Action) {
        'LOAD_CACHE' { [Console]::Error.WriteLine("[dry-run] WOULD DBMS_SPM.LOAD_PLANS_FROM_CURSOR_CACHE(sql_id=>'$SqlId')") }
        'LOAD_AWR'   { [Console]::Error.WriteLine("[dry-run] WOULD DBMS_SPM.LOAD_PLANS_FROM_AWR(begin=>$BeginSnap,end=>$EndSnap,filter=>sql_id='$SqlId')") }
        default      { [Console]::Error.WriteLine("[dry-run] WOULD DBMS_SPM.ALTER_SQL_PLAN_BASELINE($Action) handle=$Handle plan=$Plan") }
    }
    [Console]::Error.WriteLine('[dry-run] reversible toggle/load. Re-run with --execute to apply.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ action = $Action; handle = $(if ($Handle) { $Handle } else { 'NA' }) } -Msg 'dry-run preview; --execute to apply'
    exit $script:EX_OK
}

# ----------------------------- EXECUTE -------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'probe failed' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ action = $Action; handle = $(if ($Handle) { $Handle } else { 'NA' }) } -Msg 'applying baseline action'

$handleDef = if ($Handle) { $Handle } else { '~NONE~' }
$sqlidDef  = if ($SqlId)  { $SqlId }  else { '~NONE~' }
$sql = "DEFINE SPB_ACTION=$Action`nDEFINE SPB_SQLHANDLE=$handleDef`nDEFINE SPB_PLANNAME=$Plan`nDEFINE SPB_SQLID=$sqlidDef`nDEFINE SPB_BEGIN_SNAP=$BeginSnap`nDEFINE SPB_END_SNAP=$EndSnap`n@$SqlFile"
$report = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
Write-Output $report
if ($report -match '(?i)ORA-\d{5}' -and $report -notmatch '(?i)baseline_manage\.sql complete') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; action = $Action } -Msg 'baseline_manage.sql failed'
    exit $script:EX_GENERAL
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "baseline action $Action applied" -ScriptBlock {
    if ($report -notmatch '(?i)(OK:|NOOP:|baseline_manage\.sql complete)') { throw 'no confirmation line' }
}
if ($post -ne $script:EX_OK) { exit $post }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ action = $Action; handle = $(if ($Handle) { $Handle } else { 'NA' }) } -Msg 'baseline action applied; reversible toggle/load'
exit $script:EX_OK
