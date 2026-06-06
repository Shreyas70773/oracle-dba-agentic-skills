<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Service restart per runbook (L1). Behaviour-equivalent to service_restart.sh.
  Restarts a RESTARTABLE, reversible component:
    listener  - the local TNS listener (lsnrctl / srvctl)   [T2, reversible]

  Restarting the DATABASE INSTANCE / clusterware is TIER 3 (outage, not trivially
  reversible) and is NOT self-executed: -Target instance|database|clusterware is
  REFUSED with a pointer to references/runbooks.md#service-restart.

  Idempotent: with -OnlyIfDown, a healthy listener -> no-op. Host operation
  (lsnrctl/srvctl); cannot route through SQLcl MCP. OS/wallet auth only; no creds.

.PARAMETER Target
  Component to restart. Only 'listener' is T2-safe here.
.PARAMETER Name
  Listener name (default LISTENER).
.PARAMETER OnlyIfDown
  No-op if the service is already up.
.PARAMETER Execute
  Perform the restart. Without it: dry-run preview only (DEFAULT).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$Target,
    [string]$Name = 'LISTENER',
    [switch]$OnlyIfDown,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'service-restart'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$RunbookRel = '.claude/skills/oracle-dba/incident-problem-management/references/runbooks.md#service-restart'

if ($Help) {
    Write-Host "Usage: service_restart.ps1 -Target listener [-Name LISTENER] [-OnlyIfDown] [--execute]"
    Write-Host "  listener is T2-safe; instance/database/clusterware are T3 -> runbook (refused)."
    Write-Host "  Host operation (lsnrctl/srvctl); OS/wallet auth only; no credentials on argv."
    exit $script:EX_OK
}

if (-not $Target) {
    Write-Error 'ERROR: -Target is required (listener).'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Target'
    exit $script:EX_USAGE
}
if ($Name -notmatch '^[A-Za-z0-9_]{1,30}$') {
    Write-Error "ERROR: -Name '$Name' is not a valid listener name."
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid listener name'
    exit $script:EX_USAGE
}

switch -Regex ($Target) {
    '^(instance|database|db|clusterware|crs|asm)$' {
        [Console]::Error.WriteLine("REFUSED: restarting '$Target' is a TIER-3 outage action and is NOT self-executed.")
        [Console]::Error.WriteLine("         Follow the runbook: $RunbookRel")
        Write-LogEvent -Skill $Skill -Task $Task -Tier T3 -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_APPROVAL; target = $Target } -Msg "T3 restart refused; see runbook $RunbookRel"
        exit $script:EX_APPROVAL
    }
    '^listener$' { }
    default {
        Write-Error "ERROR: unsupported -Target '$Target'."
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE; target = $Target } -Msg 'unsupported target'
        exit $script:EX_USAGE
    }
}

$argv = @($args) + @(if ($Execute) { '--execute' }) + @(if ($DryRun) { '--dry-run' })
[void](Require-DryRun -Argv $argv)
Write-Banner -Tier $Tier -Class REVERSIBLE -Note "restart listener $Name ; --dry-run default ; --execute to act"

$useSrvctl = [bool](Get-Command srvctl -ErrorAction SilentlyContinue)

function Get-ListenerStatus {
    if ($useSrvctl) { & srvctl status listener -l $Name 2>$null }
    else            { & lsnrctl status $Name 2>$null }
}
function Test-ListenerUp {
    $s = (Get-ListenerStatus | Out-String)
    return ($s -match '(?i)is running|The command completed successfully')
}

if ($OnlyIfDown -and (Test-ListenerUp)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ target = 'listener'; name = $Name } -Msg 'listener already up and -OnlyIfDown set; no-op'
    exit $script:EX_OK
}

if ($useSrvctl) {
    $stopCmd  = "srvctl stop listener -l $Name"
    $startCmd = "srvctl start listener -l $Name"
} else {
    $stopCmd  = "lsnrctl stop $Name"
    $startCmd = "lsnrctl start $Name"
}

if ($script:ODB_DRY_RUN) {
    $tool = if ($useSrvctl) { 'srvctl' } else { 'lsnrctl' }
    [Console]::Error.WriteLine("----- [dry-run] would restart listener '$Name' via ${tool}:")
    [Console]::Error.WriteLine("    $stopCmd")
    [Console]::Error.WriteLine("    $startCmd")
    [Console]::Error.WriteLine('(reversible: a restart returns the listener to the running state; re-run to repeat)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ target = 'listener'; name = $Name } -Msg 'dry-run preview; --execute to restart'
    exit $script:EX_OK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = 'listener'; name = $Name } -Msg 'restarting listener (stop+start)'
if ($useSrvctl) {
    & srvctl stop listener -l $Name  2>$null | Out-Null
    & srvctl start listener -l $Name 2>$null | Out-Null
} else {
    & lsnrctl stop $Name  2>$null | Out-Null
    & lsnrctl start $Name 2>$null | Out-Null
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "listener $Name running after restart" -ScriptBlock {
    if (-not (Test-ListenerUp)) { throw 'listener not up' }
}
if ($post -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; name = $Name } -Msg 'listener not running after restart'
    exit $script:EX_POSTCHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ target = 'listener'; name = $Name } -Msg 'listener restarted and confirmed running'
exit $script:EX_OK
