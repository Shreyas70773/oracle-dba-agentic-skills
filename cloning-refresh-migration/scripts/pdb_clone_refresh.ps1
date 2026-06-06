# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# PDB clone / refresh for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to pdb_clone_refresh.sh.
#
# What it does:
#   * create  : create a (hot) clone PDB from a source PDB — local or over a DB link;
#               optionally as a REFRESHABLE clone (MANUAL/EVERY) for repeatable refresh.
#   * refresh : pull the latest source redo into an existing refreshable clone PDB.
#   All in-DB work routes through SQLcl on the wallet connection dba_ai_conn
#   (mechanism sqlcl-mcp): sql/pdb_clone.sql / sql/pdb_refresh.sql.
#
#   Idempotent: create no-ops if the target PDB exists; refresh no-ops if not refreshable.
#   Dry-run is DEFAULT: prints the SQL that WOULD run; changes nothing.
#
# Reversibility: a clone PDB is removed with sql/pdb_drop.sql (TIER-3, human-gated).
#   See references/runbooks.md#pdb-clone.
#
# Credentials: in-DB via wallet-backed dba_ai_conn (Connect-Db). No SYS/SYSTEM, no plaintext.
#
# Usage:
#   .\pdb_clone_refresh.ps1 -Op create  -Source SALES_PROD -Target SALES_TEST [options]
#   .\pdb_clone_refresh.ps1 -Op refresh -Target SALES_TEST -Execute
#
# Pass -Execute (or --execute) to actually act; otherwise preview only.
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [ValidateSet('create','refresh')][string]$Op,
    [string]$Source,
    [string]$Target,
    [string]$DbLink = 'NONE',
    [ValidateSet('none','manual','every')][string]$RefreshMode = 'none',
    [int]$RefreshMins = 60,
    [string]$FileConvert = 'NONE',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'pdb-clone-refresh'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'PDB clone/refresh ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 40 | ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# ---- validate ----
if (-not $Op) {
    [Console]::Error.WriteLine('ERROR: -Op must be create|refresh.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad/missing -Op'
    exit $script:EX_USAGE
}
if (-not $Target) {
    [Console]::Error.WriteLine('ERROR: -Target is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Target'
    exit $script:EX_USAGE
}
if ($Op -eq 'create' -and -not $Source) {
    [Console]::Error.WriteLine('ERROR: -Op create requires -Source.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Source'
    exit $script:EX_USAGE
}

$RefreshTok = switch ($RefreshMode) { 'none' { 'NONE' } 'manual' { 'MANUAL' } 'every' { 'EVERY' } }

# ---- build the SQLcl preamble + @script ----
if ($Op -eq 'create') {
    $SqlPreamble = @"
DEFINE SRC_PDB=$Source
DEFINE TGT_PDB=$Target
DEFINE DB_LINK=$DbLink
DEFINE REFRESH=$RefreshTok
DEFINE REFRESH_MINS=$RefreshMins
DEFINE FILE_CONVERT=$FileConvert
"@
    $SqlScript = Join-Path $SqlDir 'pdb_clone.sql'
    $Expect = if ($RefreshTok -eq 'NONE') { 'OPEN' } else { 'MOUNTED' }
} else {
    $SqlPreamble = "DEFINE TGT_PDB=$Target"
    $SqlScript = Join-Path $SqlDir 'pdb_refresh.sql'
    $Expect = 'REFRESHABLE'
}

# ---- idempotency / state probe (read-only) ----
$targetState = 'UNKNOWN'
try {
    $probe = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT NVL(MAX(open_mode),'ABSENT') FROM v`$pdbs WHERE UPPER(name)=UPPER('$Target');" | Out-String)
    $m = [regex]::Match($probe, 'READ WRITE|READ ONLY|MOUNTED|MIGRATE|ABSENT')
    if ($m.Success) { $targetState = $m.Value }
} catch { $targetState = 'UNKNOWN' }

if ($Op -eq 'create' -and $targetState -ne 'ABSENT' -and $targetState -ne 'UNKNOWN') {
    [Console]::Error.WriteLine("[noop] PDB $Target already exists (state=$targetState); nothing to create.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ pdb = $Target; state = $targetState } -Msg 'clone already exists; idempotent no-op'
    exit $script:EX_OK
}

# ---- DRY-RUN path ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] in-DB action that WOULD run via dba_ai_conn -----')
    [Console]::Error.WriteLine("op=$Op target=$Target source=$(if ($Source) { $Source } else { 'n/a' }) db_link=$DbLink refresh_mode=$RefreshMode")
    [Console]::Error.WriteLine($SqlPreamble)
    [Console]::Error.WriteLine("@$SqlScript")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ op = $Op; pdb = $Target; refresh = $RefreshMode } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# ---- EXECUTE path ----
$preExpect = if ($Op -eq 'create') { 'ABSENT' } else { 'REFRESHABLE' }
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "target $Target in expected pre-state" -ScriptBlock {
    $sql = "DEFINE TGT_PDB=$Target`nDEFINE EXPECT=$preExpect`n@$SqlDir/pdb_clone_status.sql"
    $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
    if ($crc -ne $script:EX_OK) { throw "precheck rc=$crc" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ op = $Op; pdb = $Target } -Msg "starting PDB $Op"

$crc = Connect-Db -Skill $Skill -Task $Task -Sql ("{0}`n@{1}" -f $SqlPreamble, $SqlScript)
if ($crc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; op = $Op; pdb = $Target } -Msg "PDB $Op failed"
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "target $Target reached $Expect" -ScriptBlock {
    $sql = "DEFINE TGT_PDB=$Target`nDEFINE EXPECT=$Expect`n@$SqlDir/pdb_clone_status.sql"
    $prc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
    if ($prc -ne $script:EX_OK) { throw "postcheck rc=$prc" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'pdb_op_rc' -Value '0'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ op = $Op; pdb = $Target; expect = $Expect } -Msg "PDB $Op completed"
exit $script:EX_OK
