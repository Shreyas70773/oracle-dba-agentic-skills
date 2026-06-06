<#
.SYNOPSIS
  TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; configure=T2 (--dry-run default ; --execute to act)

.DESCRIPTION
  Job chain configuration (L2). Builds a canonical 2-step linear DBMS_SCHEDULER
  chain (STEP1 -> on SUCCEEDED -> STEP2 -> END, fail on any ERROR) via the SQLcl
  saved connection dba_ai_conn (wallet). In-DB SQL routes through
  sql/configure_chain.sql (create) and sql/chain_status.sql (inspect).
  Behaviour-equivalent to configure_chain.sh. Arbitrary DAGs are an operator task
  documented in references/runbooks.md#chain-build.

  Subcommands:
    status    [-Owner O -Name C]                         (T1) inventory. Read-only.
    configure -Owner O -Name C -Step1 S1 -Step1Prog P1
              -Step2 S2 -Step2Prog P2                     (T2) create. --dry-run default.

  Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
  IDEMPOTENT: existing chain -> no-op; never drops a chain (T3 #chain-drop).
  Step PROGRAMS must already exist.

.PARAMETER Owner      Chain owner schema.
.PARAMETER Name       Chain name.
.PARAMETER Step1      Step 1 name.
.PARAMETER Step1Prog  Step 1 program (PROGRAM or SCHEMA.PROGRAM).
.PARAMETER Step2      Step 2 name.
.PARAMETER Step2Prog  Step 2 program (PROGRAM or SCHEMA.PROGRAM).
.PARAMETER Comments   Free-text comment.
#>
# TIER: T1/T2 | OBSERVE+REVERSIBLE | job chain status / configure
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Name,
    [string]$Step1,
    [string]$Step1Prog,
    [string]$Step2,
    [string]$Step2Prog,
    [string]$Comments = 'chain created by oracle-dba-job-scheduling-automation',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'jobs'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('status','configure')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected status|configure).")
    Show-Usage
    exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident([string]$v) { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }
function Test-Prog([string]$v)  { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}(\.[A-Za-z][A-Za-z0-9_$#]{0,127})?$') }

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'; $Task = 'chain-status-l1'
    Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only job chain inventory'
    $pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
        if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
    }
    if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }
    $own = if ($Owner) { $Owner } else { '%' }
    $nam = if ($Name)  { $Name }  else { '%' }
    $sql = "DEFINE CHAIN_OWNER=$own`nDEFINE CHAIN_NAME=$nam`n@$SqlDir/chain_status.sql"
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'chain status reported'
    exit $script:EX_OK
}

# ============================ CONFIGURE (T2) ===============================
$Tier = 'T2'; $Task = 'configure-chain'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'create 2-step job chain ; --dry-run default ; --execute to act'

if (-not $Owner -or -not $Name -or -not $Step1 -or -not $Step1Prog -or -not $Step2 -or -not $Step2Prog) {
    [Console]::Error.WriteLine('ERROR: configure requires -Owner -Name -Step1 -Step1Prog -Step2 -Step2Prog.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Name) -or -not (Test-Ident $Step1) -or -not (Test-Ident $Step2)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Name/-Step1/-Step2 must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid identifier'
    exit $script:EX_USAGE
}
if (-not (Test-Prog $Step1Prog) -or -not (Test-Prog $Step2Prog)) {
    [Console]::Error.WriteLine('ERROR: -Step1Prog/-Step2Prog must be PROGRAM or SCHEMA.PROGRAM identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid program reference'
    exit $script:EX_USAGE
}
if ($Comments -match "`n") { [Console]::Error.WriteLine('ERROR: -Comments must be single-line.'); exit $script:EX_USAGE }

$Full = ("{0}.{1}" -f $Owner, $Name).ToUpper()

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would CREATE_CHAIN $Full -----")
    [Console]::Error.WriteLine("  step1: $Step1 -> program $Step1Prog")
    [Console]::Error.WriteLine("  step2: $Step2 -> program $Step2Prog")
    [Console]::Error.WriteLine('  rules: START step1 ; step1 SUCCEEDED -> step2 ; step2 SUCCEEDED -> END ; any ERROR -> END 1')
    [Console]::Error.WriteLine("(idempotent: if $Full already exists, the action is a no-op; step programs must already exist)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ chain = $Full } -Msg 'dry-run preview; --execute to create chain'
    exit $script:EX_OK
}

# Precheck: both step programs already exist.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'step programs exist' -ScriptBlock {
    $q = "SELECT COUNT(*) c FROM dba_scheduler_programs WHERE owner||'.'||program_name=UPPER('$Step1Prog') OR program_name=UPPER('$Step1Prog');`nSELECT COUNT(*) c FROM dba_scheduler_programs WHERE owner||'.'||program_name=UPPER('$Step2Prog') OR program_name=UPPER('$Step2Prog');"
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'step program(s) not found' }
}
if ($pc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('ERROR: one or both step programs not found. Create the programs first.')
    exit $script:EX_PRECHECK
}

function Invoke-Create {
    $sql = "DEFINE CHAIN_OWNER=$Owner`nDEFINE CHAIN_NAME=$Name`nDEFINE STEP1_NAME=$Step1`nDEFINE STEP1_PROG=$Step1Prog`nDEFINE STEP2_NAME=$Step2`nDEFINE STEP2_PROG=$Step2Prog`nDEFINE COMMENTS=$Comments`n@$SqlDir/configure_chain.sql"
    return (Connect-Db -Skill $Skill -Task $Task -Sql $sql)
}

$out = Invoke-Create
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; chain = $Full } -Msg 'create chain failed'
    exit $script:EX_GENERAL
}

$po = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "chain $Full present" -ScriptBlock {
    $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_scheduler_chains WHERE owner=UPPER('$Owner') AND chain_name=UPPER('$Name');" | Out-String)
    if ($o -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'chain not present after create' }
}
if ($po -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

if ($outText -match 'chain_state=exists') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ chain = $Full } -Msg 'chain already existed; no change (idempotent)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ chain = $Full } -Msg 'job chain created+enabled. Rollback: DISABLE then DROP_CHAIN (see runbooks #chain-drop)'
}
exit $script:EX_OK
