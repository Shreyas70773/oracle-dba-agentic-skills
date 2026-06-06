<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Diagnostic data collection via AHF / TFA (L2). Behaviour-equivalent to
  collect_diagnostics.sh. Runs Oracle Autonomous Health Framework's tfactl diagcollect
  (or ahf) to gather alert logs, traces, incident packages and OS data into one zip
  for an SR / RCA.

  T2 (reversible): a collection only READS logs and WRITES an output zip; it changes
  nothing in the database. Gated at T2 (dry-run default) because it is resource-heavy
  and produces artifacts that must be handled per data governance. Reversible: delete
  the output zip.

  Host operation: AHF/TFA is a host CLI and CANNOT route through SQLcl MCP. No DB
  credentials used. Idempotent: a collection already tagged for this incident today
  -> no-op. Runs on 19c and 23ai; prefers 'ahf', falls back to 'tfactl'.

.PARAMETER Incident
  Incident/ticket id; tags the collection zip (e.g. INC0012345).
.PARAMETER Since
  Look-back window for logs/traces (default 4h). e.g. 4h, 1d.
.PARAMETER Components
  Optional AHF/TFA components (e.g. DB,ASM,CRS,OS). Default: all.
.PARAMETER OutDir
  Output repository for the zip.
.PARAMETER Execute
  Run the collection. Without it: dry-run preview only (DEFAULT).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$Incident,
    [string]$Since = '4h',
    [string]$Components,
    [string]$OutDir,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'collect-diagnostics-ahf'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

if (-not $OutDir) {
    $OutDir = if ($env:ODB_AHF_REPO) { $env:ODB_AHF_REPO } else { Join-Path (Join-Path $script:ODB_LOG_ROOT $Skill) 'diag' }
}

if ($Help) {
    Write-Host "Usage: collect_diagnostics.ps1 -Incident <ID> [-Since <Nh|Nd>] [-Components <CSV>] [-OutDir <dir>] [--execute]"
    Write-Host "  Host op (ahf/tfactl); no DB credentials. Reversible (delete the output zip)."
    exit $script:EX_OK
}

if (-not $Incident) {
    Write-Error 'ERROR: -Incident <ID> is required (tags the collection).'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Incident'
    exit $script:EX_USAGE
}
if ($Incident -notmatch '^[A-Za-z0-9._-]{3,64}$') { Write-Error "ERROR: -Incident '$Incident' is not a valid ticket id."; exit $script:EX_USAGE }
if ($Since -notmatch '^[0-9]{1,4}[hHdD]$')        { Write-Error "ERROR: -Since '$Since' must look like 4h or 1d."; exit $script:EX_USAGE }
if ($Components -and $Components -notmatch '^[A-Za-z]+(,[A-Za-z]+)*$') { Write-Error 'ERROR: -Components must be a comma-separated list of names.'; exit $script:EX_USAGE }

$argv = @($args) + @(if ($Execute) { '--execute' }) + @(if ($DryRun) { '--dry-run' })
[void](Require-DryRun -Argv $argv)
Write-Banner -Tier $Tier -Class REVERSIBLE -Note "AHF/TFA diagcollect for $Incident (since $Since) ; --dry-run default"

$tfaBin = $null
if (Get-Command ahf -ErrorAction SilentlyContinue)         { $tfaBin = 'ahf' }
elseif (Get-Command tfactl -ErrorAction SilentlyContinue)  { $tfaBin = 'tfactl' }
if (-not $tfaBin) {
    Write-Error "ERROR: neither 'ahf' nor 'tfactl' found on PATH. Install/locate Autonomous Health Framework."
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'AHF/TFA CLI not found'
    exit $script:EX_GENERAL
}

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
$today = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')
$tag   = "${Incident}_${today}"

$existing = Get-ChildItem -LiteralPath $OutDir -Filter "*$tag*" -ErrorAction SilentlyContinue
if ($existing) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ incident = $Incident; tag = $tag } -Msg 'diagnostics for this incident already collected today; no-op'
    [Console]::Error.WriteLine("(existing collection found in $OutDir matching $tag - no-op)")
    exit $script:EX_OK
}

$dcArgs = @('diagcollect', '-last', $Since, '-tag', $tag, '-z', "$tag.zip", '-repository', $OutDir)
if ($Components) { $dcArgs += @('-components', $Components) }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would collect diagnostics via ${tfaBin}:")
    [Console]::Error.WriteLine("    $tfaBin $($dcArgs -join ' ')")
    [Console]::Error.WriteLine("(reversible: delete the resulting zip in $OutDir; idempotent: re-running today no-ops)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ incident = $Incident; tag = $tag; tool = $tfaBin } -Msg 'dry-run preview; --execute to collect'
    exit $script:EX_OK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $Incident; tag = $tag; tool = $tfaBin } -Msg 'starting AHF/TFA diagcollect'
& $tfaBin @dcArgs
$crc = $LASTEXITCODE
if ($null -ne $crc -and $crc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $crc; incident = $Incident } -Msg "diagcollect failed (rc=$crc)"
    exit $script:EX_GENERAL
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'collection zip present in repo' -ScriptBlock {
    if (-not (Get-ChildItem -LiteralPath $OutDir -Filter "*$tag*" -ErrorAction SilentlyContinue)) { throw 'no collection zip found' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

$zip = Get-ChildItem -LiteralPath $OutDir -Filter "*$tag*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
$zipName = if ($zip) { $zip.Name } else { 'unknown' }
$zipPath = if ($zip) { $zip.FullName } else { "see $OutDir" }
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'diag_collected' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $Incident; tag = $tag; zip = $zipName } -Msg 'diagnostics collected; attach to SR / RCA'
[Console]::Error.WriteLine("Collection complete: $zipName  ($zipPath)")
exit $script:EX_OK
