<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Alert acknowledgment & ticket creation (L1). Takes a finding (alert key + summary) and
  creates/acknowledges a ticket via the configured ITSM hook ($env:ODB_ITSM_HOOK). Reversible
  & low blast-radius, so T2: DRY-RUN BY DEFAULT — with no flags it only PREVIEWS and changes
  nothing; pass -Execute to actually call out. Idempotent: dedupes on a STABLE alert key via a
  small ledger under the canonical log dir; a re-run within the window ACKs instead of opening
  a duplicate. The hook resolves its OWN secrets; this script refuses plaintext-cred arguments.
  Behaviour-equivalent to raise_ticket.sh.

.PARAMETER Key         Stable alert key (REQUIRED), used for idempotent dedupe.
.PARAMETER Summary     Ticket summary (REQUIRED).
.PARAMETER Severity    info|warning|critical (default warning).
.PARAMETER Source      Originating check id.
.PARAMETER DedupeMins  Dedupe window in minutes (default 240).
.PARAMETER Execute     Call the ITSM hook (default: dry-run preview).
#>
# TIER: T2 | REVERSIBLE | ITSM ticket create/ack (dry-run default; -Execute to act)
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Key,
    [Parameter(Mandatory)][string]$Summary,
    [ValidateSet('info', 'warning', 'critical')][string]$Severity = 'warning',
    [string]$Source = '',
    [int]$DedupeMins = 240,
    [switch]$Execute,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'alert-ticket-l1'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$LedgerDir  = Join-Path $script:ODB_LOG_ROOT $Skill
$LedgerFile = Join-Path $LedgerDir 'ticket-dedupe.ledger'

if ($Help) {
    Write-Host "Usage: raise_ticket.ps1 -Key KEY -Summary TEXT [-Severity SEV] [-Source CHECK] [-DedupeMins N] [-Execute]"
    Write-Host "  T2: dry-run is the DEFAULT. No plaintext creds; the hook resolves its own secrets."
    exit $script:EX_OK
}

# Refuse plaintext secrets anywhere in args (the hook handles its own auth).
try {
    Assert-NoPlaintextSecret -Args @($Key, $Summary, $Severity, $Source)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'refused: plaintext secret in arguments'
    exit $script:EX_SECRET
}

# Dry-run is default; -Execute flips it. Mirror require_dry_run semantics.
$argv = @(); if ($Execute) { $argv += '--execute' } else { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'ITSM ticket create/ack (dry-run default; -Execute to act)'

if (-not (Test-Path $LedgerDir)) { New-Item -ItemType Directory -Force -Path $LedgerDir | Out-Null }

$nowEpoch   = [int][double]::Parse((Get-Date -UFormat %s))
$windowSecs = $DedupeMins * 60

# Idempotency: was this key ticketed within the dedupe window?
$lastEpoch = $null
if (Test-Path -LiteralPath $LedgerFile) {
    $hit = Get-Content -LiteralPath $LedgerFile |
        Where-Object { $_ -split "`t" | Select-Object -First 1 | ForEach-Object { $_ -eq $Key } } |
        Select-Object -Last 1
    if ($hit) { $lastEpoch = [int]($hit -split "`t")[1] }
}
$isDup = $false
if ($lastEpoch -and (($nowEpoch - $lastEpoch) -lt $windowSecs)) { $isDup = $true }

$hook = $env:ODB_ITSM_HOOK

if ($isDup) {
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("[dry-run] would ACK/update existing ticket for key='$Key' (within dedupe window); no new ticket.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
            -Extra @{ key = $Key; action = 'ack' } -Msg 'dry-run: existing ticket within dedupe window; would acknowledge, not duplicate'
        exit $script:EX_OK
    }
    if ($hook -and (Get-Command $hook -ErrorAction SilentlyContinue)) {
        & $hook ack --key $Key --severity $Severity --summary $Summary --source $Source 2>&1 | Out-Null
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
        -Extra @{ key = $Key; action = 'ack' } -Msg 'ticket already open within dedupe window; acknowledged (idempotent, no duplicate)'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] would OPEN ticket: key='$Key' severity='$Severity' source='$Source'")
    [Console]::Error.WriteLine("[dry-run]   summary: $Summary")
    $hookShown = if ($hook) { $hook } else { '<unset ODB_ITSM_HOOK>' }
    [Console]::Error.WriteLine("[dry-run]   hook: $hookShown open --key ... --severity ... --summary ...")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ key = $Key; severity = $Severity; source = $Source; action = 'open_preview' } `
        -Msg 'dry-run: previewed ticket open; pass -Execute to act'
    exit $script:EX_OK
}

# -Execute path: require a configured hook.
if (-not $hook -or -not (Get-Command $hook -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; key = $Key } -Msg 'ODB_ITSM_HOOK not set or not executable; cannot open ticket'
    exit $script:EX_GENERAL
}

& $hook open --key $Key --severity $Severity --summary $Summary --source $Source 2>&1 | Out-Null
$hookRc = $LASTEXITCODE
if ($null -eq $hookRc) { $hookRc = 0 }
if ($hookRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; key = $Key; rc = $hookRc } -Msg 'ITSM hook failed to open ticket'
    exit $script:EX_GENERAL
}

Add-Content -LiteralPath $LedgerFile -Value ("{0}`t{1}`t{2}" -f $Key, $nowEpoch, $Severity) -Encoding utf8

# Postcheck: the key is now present in the ledger.
$present = Get-Content -LiteralPath $LedgerFile | Where-Object { ($_ -split "`t")[0] -eq $Key }
if (-not $present) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK; key = $Key } -Msg 'postcheck: dedupe ledger not updated after open'
    exit $script:EX_POSTCHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ key = $Key; severity = $Severity; source = $Source; action = 'open' } -Msg 'ITSM ticket opened (idempotent dedupe recorded)'
exit $script:EX_OK
