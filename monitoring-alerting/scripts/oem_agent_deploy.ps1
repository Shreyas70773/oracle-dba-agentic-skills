<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  OEM agent deployment & configuration (L2, automation=Yes). Pushes / configures a Cloud
  Control Management Agent on a target host via emcli. Reversible & gated, so T2: DRY-RUN BY
  DEFAULT — no -Execute means it only PREVIEWS the emcli calls and changes nothing.

  NOTE: enterprise OEM/Cloud Control work is primarily owned by the
  enterprise-manager-oem-tooling skill. This wrapper exists so the monitoring skill can push
  an agent to a NEW monitored host as part of standing up monitoring. For broad OEM lifecycle
  operations, prefer that skill. (The scope table in SKILL.md points there too.)

  Idempotent: if the agent is already deployed and UP on the target (emcli get_targets), it
  logs outcome=noop and does nothing. Secrets: emcli authenticates via its own
  `emcli login` / stored credentials / wallet — this script NEVER takes a password on argv
  and refuses plaintext-credential arguments. Behaviour-equivalent to oem_agent_deploy.sh.

.PARAMETER OemHost   Target host to deploy the agent to. REQUIRED.
.PARAMETER AgentPort Agent port (default 3872).
.PARAMETER Platform  Platform string for the agent image (optional; emcli auto-detects).
.PARAMETER CredName  OEM NAMED CREDENTIAL to use for the push (no inline creds).
.PARAMETER Execute   Actually run the emcli deploy (default: dry-run preview).
#>
# TIER: T2 | REVERSIBLE | OEM agent deploy (dry-run default; -Execute to act)
[CmdletBinding()]
param(
    [string]$OemHost = '',
    [int]$AgentPort = 3872,
    [string]$Platform = '',
    [string]$CredName = '',
    [switch]$Execute,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'oem-agent-deploy-l2'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: oem_agent_deploy.ps1 -OemHost HOST [-AgentPort PORT] [-Platform NAME] [-CredName NAMED_CRED] [-Execute]"
    Write-Host "  T2: dry-run is the DEFAULT. emcli authenticates via its own login/wallet; no creds on argv."
    Write-Host "  Enterprise OEM lifecycle is primarily owned by enterprise-manager-oem-tooling."
    exit $script:EX_OK
}

if (-not $OemHost) { Write-Error 'ERROR: -OemHost is required'; exit $script:EX_USAGE }
if ($AgentPort -le 0 -or $AgentPort -gt 65535) { Write-Error 'ERROR: -AgentPort must be 1..65535'; exit $script:EX_USAGE }

try {
    Assert-NoPlaintextSecret -Args @($OemHost, $Platform, $CredName)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'refused: plaintext secret in arguments (use an OEM named credential)'
    exit $script:EX_SECRET
}

$argv = @(); if ($Execute) { $argv += '--execute' } else { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'OEM agent deploy (dry-run default; -Execute to act)'

if (-not (Get-Command emcli -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg 'emcli not found on PATH; cannot deploy agent (see enterprise-manager-oem-tooling)'
    exit $script:EX_PRECHECK
}

# Idempotency: is the agent already a known, UP target on this host?
$existing = ''
try { $existing = (& emcli get_targets -targets="$OemHost`:oracle_emd" 2>&1 | Out-String) } catch { $existing = '' }
if ($existing -match '(?i)oracle_emd' -and $existing -match '(?i)(Up|Status=1)') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ host = $OemHost } -Msg 'agent already deployed and UP on host (noop)'
    exit $script:EX_OK
}

# The exact emcli command we would run (named cred only; no password on argv).
$platShown = if ($Platform) { $Platform } else { '<auto>' }
$deployArgs = @("submit_add_host", "-host_names=$OemHost", "-platform=$platShown", "-port=$AgentPort")
if ($CredName) { $deployArgs += "-credential_name=$CredName" }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] would deploy OEM agent to $OemHost (port $AgentPort):")
    [Console]::Error.WriteLine("[dry-run]   emcli $($deployArgs -join ' ')")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ host = $OemHost; port = $AgentPort; action = 'deploy_preview' } `
        -Msg 'dry-run: previewed agent deploy; pass -Execute to act'
    exit $script:EX_OK
}

# Precheck: emcli must be logged in (read-only verification).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'emcli authenticated' -ScriptBlock {
    & emcli get_targets -limit=1 | Out-Null
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw "emcli not logged in" }
}
if ($pc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg "emcli not logged in (run 'emcli login -username=...'); aborting"
    exit $script:EX_PRECHECK
}

& emcli @deployArgs 2>&1 | ForEach-Object { [Console]::Error.WriteLine($_) }
$rc = $LASTEXITCODE
if ($rc -and $rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; host = $OemHost; rc = $rc } -Msg 'emcli agent deploy failed'
    exit $script:EX_GENERAL
}

# Postcheck: target now present.
$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'agent target present' -ScriptBlock {
    $t = (& emcli get_targets -targets="$OemHost`:oracle_emd" 2>&1 | Out-String)
    if ($t -notmatch '(?i)oracle_emd') { throw 'agent target not present' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ host = $OemHost; port = $AgentPort; action = 'deploy' } `
    -Msg 'OEM agent deploy submitted (reversible: emcli delete_target to back out)'
exit $script:EX_OK
