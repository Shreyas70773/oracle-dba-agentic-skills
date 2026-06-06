# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to run ZDM EVAL only
#
# Zero Downtime Migration (ZDM) to cloud - EVALUATION / precheck driver for Oracle
# 19c & 23ai, EE, single_instance / Data Guard, on-prem source.
# Behaviour-equivalent to zdm_precheck.sh.
#
# What it does (REVERSIBLE - evaluation only):
#   * Wraps `zdmcli migrate database ... -eval` (ZDM's NON-DESTRUCTIVE evaluation mode):
#     validates prerequisites and the migration plan WITHOUT moving data or cutting over.
#   * -DryRun (DEFAULT): prints the exact zdmcli command it WOULD run; changes nothing.
#   * -Execute: runs the zdmcli EVAL job (still non-destructive).
#
# Launching the REAL migration (no -eval) is the cloud cutover - DESTRUCTIVE/HA - and
# NEVER runs here; see references/runbooks.md#zdm-cutover. This script REFUSES it.
#
# Note: on Windows the ZDM service host is typically a Linux node; this wrapper is for
# operators driving zdmcli from a Windows jump host with zdmcli on PATH or via -ZdmHome.
#
# Credentials: ZDM uses SSH keys + wallet/SEPS. No DB password here; -ZdmArgs is scanned.
#
# Usage:
#   .\zdm_precheck.ps1 -ZdmHome C:\zdm -Rsp C:\zdm\db_phys.rsp `
#       -SourceNode srcdb01 -TargetNode tgtdb01 -ZdmArgs "-sourcedb ORCL" -Execute
#   .\zdm_precheck.ps1 -ZdmHome C:\zdm -QueryJob 42
#
# Exit codes: 0 ok/noop, 1 general, 2 usage, 3 precheck, 5 dryrun-guard, 6 approval
#   (refused non-eval), 7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [string]$ZdmHome,
    [string]$Rsp,
    [string]$SourceNode,
    [string]$TargetNode,
    [string]$ZdmArgs,
    [string]$QueryJob,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'zdm-eval'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ZDM evaluation/precheck ; --dry-run default ; --execute runs -eval ONLY'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 32 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$Zdmcli = if ($ZdmHome) { Join-Path $ZdmHome 'bin/zdmcli' } else { 'zdmcli' }

if ($ZdmArgs -and ($ZdmArgs -match '.+/.+@' -or $ZdmArgs -match '(?i)password=')) {
    [Console]::Error.WriteLine('ERROR: -ZdmArgs appears to contain plaintext credentials; refused. Use wallet/SEPS + SSH keys.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in zdm-args'
    exit $script:EX_SECRET
}
if ($ZdmArgs -and ($ZdmArgs -match '(?i)(^|\s)-?migrate(\s|$)') -and ($ZdmArgs -notmatch '(?i)-eval')) {
    [Console]::Error.WriteLine('ERROR: refusing to launch a real ZDM migration from this T2 driver. Use the cutover runbook.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_APPROVAL } -Msg 'refused non-eval migration; see runbooks.md#zdm-cutover'
    exit $script:EX_APPROVAL
}

function Test-ZdmcliPresent {
    if (Get-Command $Zdmcli -ErrorAction SilentlyContinue) { return $true }
    if (Test-Path -LiteralPath $Zdmcli) { return $true }
    return $false
}

# ---- query-job path -------------------------------------------------------------
if ($QueryJob) {
    $queryCmd = "$Zdmcli query job -jobid $QueryJob"
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('----- [dry-run] WOULD run -----')
        [Console]::Error.WriteLine($queryCmd)
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ job = $QueryJob } -Msg 'dry-run: query job preview'
        exit $script:EX_OK
    }
    if (-not (Test-ZdmcliPresent)) {
        [Console]::Error.WriteLine("ERROR: zdmcli not found at '$Zdmcli'.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'zdmcli not found'
        exit $script:EX_GENERAL
    }
    $out = & $Zdmcli query job -jobid $QueryJob 2>&1
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $QueryJob } -Msg 'queried ZDM job'
    exit $script:EX_OK
}

# ---- eval path ------------------------------------------------------------------
if (-not $Rsp -or -not $SourceNode -or -not $TargetNode) {
    [Console]::Error.WriteLine('ERROR: -Rsp, -SourceNode and -TargetNode are required for eval.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing eval args'
    exit $script:EX_USAGE
}

$evalCmd = "$Zdmcli migrate database -rsp $Rsp -sourcenode $SourceNode -targetnode $TargetNode -eval"
if ($ZdmArgs) { $evalCmd += " $ZdmArgs" }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] ZDM EVALUATION command that WOULD run (non-destructive) -----')
    [Console]::Error.WriteLine($evalCmd)
    [Console]::Error.WriteLine('NOTE: real cutover (no -eval) is TIER-3; see references/runbooks.md#zdm-cutover')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ rsp = $Rsp; src = $SourceNode; tgt = $TargetNode } -Msg 'dry-run: ZDM eval preview'
    exit $script:EX_OK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ZDM response file readable' -ScriptBlock {
    if (-not (Test-Path -LiteralPath $Rsp)) { throw "response file not readable: $Rsp" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

if (-not (Test-ZdmcliPresent)) {
    [Console]::Error.WriteLine("ERROR: zdmcli not found at '$Zdmcli'.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'zdmcli not found'
    exit $script:EX_GENERAL
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ rsp = $Rsp; src = $SourceNode; tgt = $TargetNode } -Msg 'starting ZDM eval'

$argList = @('migrate','database','-rsp',$Rsp,'-sourcenode',$SourceNode,'-targetnode',$TargetNode,'-eval')
if ($ZdmArgs) { $argList += ($ZdmArgs -split '\s+') }
$out = & $Zdmcli @argList 2>&1
$rcRun = $LASTEXITCODE
$outStr = ($out | Out-String)
$outStr | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }

if ($rcRun -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $rcRun } -Msg 'ZDM eval failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ZDM eval reported no FAIL/ERROR' -ScriptBlock {
    if ($outStr -match '(?i)FAIL|ERROR') { throw 'ZDM eval reported FAIL/ERROR' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'zdm_eval_rc' -Value '0'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ rsp = $Rsp } -Msg 'ZDM eval completed cleanly; proceed to cutover runbook with approval'
exit $script:EX_OK
