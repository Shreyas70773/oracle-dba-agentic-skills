<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | add a datafile to a smallfile permanent tablespace ; -DryRun preview (default) ; -Execute to act

.DESCRIPTION
  Add datafile to tablespace (L1, T2). Wraps sql/add_datafile.sql, run in-DB through
  the SQLcl MCP saved connection dba_ai_conn (wallet-backed). Behaviour-equivalent to
  add_datafile.sh. Reversible/low-blast: a freshly added EMPTY datafile can be dropped
  (DROP DATAFILE is T3 — see runbook). Idempotent: a datafile matching -Tag already
  present => NOOP (exit 0). -DryRun is DEFAULT; -Execute to act.

.PARAMETER Tablespace  Existing SMALLFILE permanent tablespace.
.PARAMETER Spec        Datafile clause WITHOUT the leading DATAFILE keyword.
.PARAMETER Tag         Unique substring of the new file path/alias for idempotency.
.PARAMETER Execute     Perform the ADD DATAFILE (default preview only).
.PARAMETER DryRun      Force preview (default).
#>
# TIER: T2 | REVERSIBLE | add datafile to smallfile permanent tablespace
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Tablespace,
    [Parameter(Mandatory)][string]$Spec,
    [string]$Tag,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill  = 'storage'
$Task   = 'add-datafile-l1'
$Tier   = 'T2'
$SqlDir = (Resolve-Path "$PSScriptRoot/../sql").Path

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host 'Usage: add_datafile.ps1 -Tablespace NAME -Spec "<datafile clause>" [-Tag TAG] [-Execute] [-DryRun]'
    exit $script:EX_OK
}

# Validate tablespace identifier (defence-in-depth vs injection).
if ($Tablespace -notmatch '^[A-Za-z0-9_$#]+$') {
    Write-Host "ERROR: invalid tablespace name '$Tablespace'"; exit $script:EX_USAGE
}
try { Assert-NoPlaintextSecret -Args @($Spec) } catch { Write-Host "ERROR: $($_.Exception.Message)"; exit $script:EX_SECRET }

# Derive a tag if none supplied: last path segment of the first quoted token.
if (-not $Tag) {
    $m = [regex]::Match($Spec, "'([^']+)'")
    if ($m.Success) { $Tag = ($m.Groups[1].Value -split '[\\/]')[-1] } else { $Tag = $Tablespace }
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note "add datafile to $Tablespace"

$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Build-Payload {
@"
DEFINE TS_NAME = "$Tablespace"
DEFINE DF_SPEC = $Spec
DEFINE DF_TAG  = "$Tag"
@$SqlDir/add_datafile.sql
"@
}

# Precheck: connection reachable + tablespace is smallfile permanent.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "dba_ai_conn reachable + $Tablespace smallfile permanent" -ScriptBlock {
    $q = "SELECT 1 FROM dba_tablespaces WHERE tablespace_name=UPPER('$Tablespace') AND contents='PERMANENT' AND bigfile='NO';"
    $out = @(Connect-Db -Skill $Skill -Task $Task -Sql $q)
    $rc = $out[-1]
    if ($rc -ne $script:EX_OK) { throw "connect failed rc=$rc" }
    if (-not (($out -join "`n") -match '\b1\b')) { throw 'tablespace not found / not smallfile permanent' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Would add a datafile to tablespace $Tablespace via SQLcl (dba_ai_conn):")
    [Console]::Error.WriteLine("  ALTER TABLESPACE `"$Tablespace`" ADD DATAFILE $Spec ;")
    [Console]::Error.WriteLine("  (idempotency tag: $Tag)")
    [Console]::Error.WriteLine('Pass -Execute to perform the change.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ tablespace = $Tablespace; tag = $Tag } -Msg 'preview only; -Execute to add datafile'
    exit $script:EX_OK
}

# -Execute: run the DDL in-DB.
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ tablespace = $Tablespace; tag = $Tag } -Msg 'adding datafile'
$out = @(Connect-Db -Skill $Skill -Task $Task -Sql (Build-Payload))
$rc  = $out[-1]
$text = ($out[0..($out.Count-2)] -join "`n")
Write-Output $text
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'add datafile failed'
    exit $rc
}

if ($text -match '(?im)^NOOP:') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
        -Extra @{ tablespace = $Tablespace; tag = $Tag } -Msg 'datafile already present; idempotent no-op'
    exit $script:EX_OK
}

# Postcheck: the new file (by tag) must now be present.
$qpc = "SELECT COUNT(*) FROM dba_data_files WHERE tablespace_name=UPPER('$Tablespace') AND INSTR(UPPER(file_name),UPPER('$Tag'))>0;"
$pcOut = @(Connect-Db -Skill $Skill -Task $Task -Sql $qpc)
if (-not (($pcOut -join "`n") -match '[1-9]')) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK } -Msg 'datafile not present after add'
    exit $script:EX_POSTCHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ tablespace = $Tablespace; tag = $Tag } -Msg 'datafile added'
exit $script:EX_OK
