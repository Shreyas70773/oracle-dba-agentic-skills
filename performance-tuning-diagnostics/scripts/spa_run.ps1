<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | run a SQL Performance Analyzer (SPA) trial+compare ; --dry-run default ; --execute to act

.DESCRIPTION
  SQL Performance Analyzer driver for Oracle 19c & 23ai, EE, single_instance /
  Data Guard. Behaviour-equivalent to spa_run.sh. THIS WRAPPER is the only sanctioned
  entry point — never @ sql/spa_run.sql directly.

  LICENSING: SPA + SQL Tuning Sets require the Real Application Testing / Tuning Pack.
  REFUSES to run without --confirm-licensed (operator attests the site is licensed).

  SAFETY: -Method defaults to EXPLAIN (no SQL execution). The workload-changing
  TEST EXECUTE variant ACTUALLY RUNS the tuning-set SQL and is REFUSED unless BOTH
  -Method 'TEST EXECUTE' AND --allow-test-execute are supplied. Run TEST EXECUTE only
  on a TEST system (see references/runbooks.md). Gated at T2: --dry-run default.

  In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
  no plaintext credentials.

.PARAMETER SpaTask    SPA task name (required).
.PARAMETER Sts        SQL Tuning Set name (required).
.PARAMETER Trial      Trial/execution name (required).
.PARAMETER Method     EXPLAIN (default) or 'TEST EXECUTE'.
.PARAMETER CompareTo  Optional other trial name to COMPARE against.
.PARAMETER Execute    Actually act. Without it, dry-run preview only.

.EXAMPLE
  .\spa_run.ps1 -SpaTask T1 -Sts MY_STS -Trial before --confirm-licensed
  .\spa_run.ps1 -SpaTask T1 -Sts MY_STS -Trial after -Method 'TEST EXECUTE' --confirm-licensed --allow-test-execute --execute
#>
[CmdletBinding()]
param(
    [string]$SpaTask,
    [string]$Sts,
    [string]$Trial,
    [string]$Method = 'EXPLAIN',
    [string]$CompareTo,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'performance-tuning'
$Task  = 'spa-run'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$SqlFile = Join-Path $SqlDir 'spa_run.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' -replace '^\s*<#','' -replace '^\s*#>','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }

$ConfirmLicensed   = ($Rest -contains '--confirm-licensed')
$AllowTestExecute  = ($Rest -contains '--allow-test-execute')
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Method = $Method.ToUpper()
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "SPA task=$SpaTask sts=$Sts trial=$Trial method=$Method ; --dry-run default ; --execute to act"

function Test-Name([string]$v) { return ($v -match '^[A-Za-z0-9_$#]{1,128}$') }
foreach ($p in @(@{k='SpaTask';v=$SpaTask}, @{k='Sts';v=$Sts}, @{k='Trial';v=$Trial})) {
    if (-not $p.v -or -not (Test-Name $p.v)) {
        [Console]::Error.WriteLine("ERROR: -$($p.k) is required and must be a valid object name.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "invalid -$($p.k)"
        exit $script:EX_USAGE
    }
}
if ($CompareTo -and -not (Test-Name $CompareTo)) {
    [Console]::Error.WriteLine('ERROR: -CompareTo must be a valid trial name.')
    exit $script:EX_USAGE
}

# Licensing gate.
if (-not $ConfirmLicensed) {
    [Console]::Error.WriteLine('ERROR: SPA requires the Real Application Testing / Tuning Pack license.')
    [Console]::Error.WriteLine('       Re-run with --confirm-licensed to attest your site is licensed.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome blocked -Extra @{ code = $script:EX_USAGE } -Msg 'refused: --confirm-licensed not supplied'
    exit $script:EX_USAGE
}

# Method gate.
switch ($Method) {
    'EXPLAIN' { }
    'TEST EXECUTE' {
        if (-not $AllowTestExecute) {
            [Console]::Error.WriteLine("ERROR: -Method 'TEST EXECUTE' ACTUALLY RUNS the tuning-set SQL against the")
            [Console]::Error.WriteLine('       connected database. It is REFUSED unless you also pass --allow-test-execute')
            [Console]::Error.WriteLine('       AND --execute, and should only run against a TEST system (see runbook).')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome blocked -Extra @{ code = $script:EX_USAGE } -Msg 'refused TEST EXECUTE without --allow-test-execute'
            exit $script:EX_USAGE
        }
    }
    default {
        [Console]::Error.WriteLine("ERROR: -Method must be EXPLAIN or 'TEST EXECUTE'.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid method'
        exit $script:EX_USAGE
    }
}

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome ok -Extra @{ licensed = 'attested'; method = $Method } -Msg 'operator attested RAT/Tuning Pack license'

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
    [Console]::Error.WriteLine("[dry-run] WOULD create/reuse SPA task '$SpaTask' over STS '$Sts' and run trial '$Trial' (method=$Method).")
    if ($CompareTo) { [Console]::Error.WriteLine("[dry-run] WOULD also COMPARE '$CompareTo' vs '$Trial' on elapsed_time.") }
    if ($Method -eq 'TEST EXECUTE') { [Console]::Error.WriteLine('[dry-run] WARNING: TEST EXECUTE runs the SQL workload — only do this on a TEST system.') }
    [Console]::Error.WriteLine('[dry-run] re-run with --execute to act.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ spa_task = $SpaTask; method = $Method } -Msg 'dry-run preview; --execute to run SPA'
    exit $script:EX_OK
}

# ----------------------------- EXECUTE -------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'probe failed' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ spa_task = $SpaTask; sts = $Sts; trial = $Trial; method = $Method } -Msg 'running SPA trial'

$cmpDef = if ($CompareTo) { $CompareTo } else { '~NONE~' }
$sql = "DEFINE SPA_TASK=$SpaTask`nDEFINE SPA_STS=$Sts`nDEFINE SPA_TRIAL=$Trial`nDEFINE SPA_METHOD=$Method`nDEFINE SPA_COMPARE_TO=$cmpDef`n@$SqlFile"
$report = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
Write-Output $report
if ($report -match '(?i)ORA-\d{5}' -and $report -notmatch '(?i)spa_run\.sql complete') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; spa_task = $SpaTask } -Msg 'spa_run.sql failed'
    exit $script:EX_GENERAL
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "SPA trial $Trial recorded in DBA_ADVISOR_EXECUTIONS" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF`nSET FEEDBACK OFF`nSET PAGESIZE 0`nSELECT CASE WHEN COUNT(*) > 0 THEN 'PRESENT' ELSE 'ABSENT' END FROM dba_advisor_executions WHERE task_name='$SpaTask' AND execution_name='$Trial';" | Out-String)
    if ($out -notmatch 'PRESENT') { throw 'trial not recorded' }
}
if ($post -ne $script:EX_OK) { exit $post }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ spa_task = $SpaTask; trial = $Trial; method = $Method } -Msg 'SPA trial complete; report produced'
exit $script:EX_OK
