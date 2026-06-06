<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Known Error DB (KEDB) documentation (L2). Behaviour-equivalent to kedb_document.sh.
  Appends (or, with -Update, replaces) a Known Error entry for an ORA code in the
  local KEDB markdown file. scripts/ora_error_diagnose.{sh,ps1} reads this same file
  and prints the matching entry. Pure documentation - no DB or host change.

  T2 (reversible): editing the KEDB is reversible (file/git revert) but durable and
  shared, so it carries a --dry-run default. Idempotent: an entry for the same code
  already present -> no-op (unless -Update). The file is created if missing.
  19c/23ai-agnostic (a doc file). No Oracle connection, no credentials.

.PARAMETER Code
  Numeric ORA code without ORA- prefix (e.g. 01555, 00600).
.PARAMETER Title
  Short error title.
.PARAMETER Cause
  Known cause(s).
.PARAMETER Action
  Recommended first action / workaround.
.PARAMETER Sr
  Optional related Oracle SR / MOS note id.
.PARAMETER Update
  Replace the existing entry for this code instead of no-op.
.PARAMETER Execute
  Write the entry. Without it: dry-run preview only (DEFAULT).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$Code,
    [string]$Title,
    [string]$Cause,
    [string]$Action,
    [string]$Sr,
    [switch]$Update,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'kedb-document'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$RefDir   = Join-Path $PSScriptRoot '../references'
$KedbFile = if ($env:ODB_KEDB_FILE) { $env:ODB_KEDB_FILE } else { Join-Path (Resolve-Path $RefDir).Path 'kedb.md' }

if ($Help) {
    Write-Host 'Usage: kedb_document.ps1 -Code <NNNNN> -Title "<t>" -Cause "<c>" -Action "<a>" [-Sr <id>] [-Update] [--execute]'
    Write-Host '  Pure documentation (markdown). No DB connection or credentials.'
    exit $script:EX_OK
}

if (-not $Code -or -not $Title -or -not $Cause -or -not $Action) {
    Write-Error 'ERROR: -Code, -Title, -Cause and -Action are required.'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if ($Code -notmatch '^[0-9]{3,5}$') { Write-Error "ERROR: -Code '$Code' must be 3-5 digits (no ORA- prefix)."; exit $script:EX_USAGE }
$Title  = ($Title  -replace "[`t`r`n]", '')
$Cause  = ($Cause  -replace "[`r`n]", '')
$Action = ($Action -replace "[`r`n]", '')
$Sr     = ($Sr     -replace "[`t`r`n]", '')

$argv = @($args) + @(if ($Execute) { '--execute' }) + @(if ($DryRun) { '--dry-run' })
[void](Require-DryRun -Argv $argv)
Write-Banner -Tier $Tier -Class REVERSIBLE -Note "document KEDB entry ORA-$Code ; --dry-run default"

$anchor = "ora-$Code"
$ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$srLabel = if ($Sr) { $Sr } else { 'none' }
$entry = @"
<a id="$anchor"></a>
### ORA-$Code - $Title
- **Cause:** $Cause
- **Recommended action:** $Action
- **Related SR / MOS note:** $srLabel
- **Last updated (UTC):** $ts
"@

$entryExists = $false
if ((Test-Path -LiteralPath $KedbFile) -and (Select-String -LiteralPath $KedbFile -SimpleMatch "<a id=`"$anchor`">" -Quiet)) {
    $entryExists = $true
}

if ($entryExists -and -not $Update) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ ora_code = $Code } -Msg 'KEDB entry already exists; use -Update to replace; no-op'
    [Console]::Error.WriteLine("(KEDB already has ORA-$Code; pass -Update to replace it)")
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    $verb = if ($entryExists) { 'REPLACE' } else { 'APPEND' }
    [Console]::Error.WriteLine("----- [dry-run] would $verb KEDB entry in ${KedbFile}:")
    [Console]::Error.WriteLine($entry)
    [Console]::Error.WriteLine('(reversible: revert the file / git checkout; idempotent: re-run without -Update no-ops)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ ora_code = $Code } -Msg 'dry-run preview; --execute to write KEDB entry'
    exit $script:EX_OK
}

$kedbDir = Split-Path -Parent $KedbFile
if (-not (Test-Path $kedbDir)) { New-Item -ItemType Directory -Force -Path $kedbDir | Out-Null }
if (-not (Test-Path -LiteralPath $KedbFile)) {
    $header = @"
# Known Error DB (KEDB) - Oracle DBA Incident & Problem Management

Read by scripts/ora_error_diagnose.{sh,ps1}. One entry per ORA code, anchored
``<a id="ora-<code>">``. Maintained with scripts/kedb_document.{sh,ps1} (T2).

"@
    Set-Content -LiteralPath $KedbFile -Value $header -Encoding utf8
}

if ($entryExists) {
    $lines = Get-Content -LiteralPath $KedbFile
    $out = New-Object System.Collections.Generic.List[string]
    $skipping = $false
    foreach ($ln in $lines) {
        if ($ln -match "<a id=`"$anchor`">") {
            foreach ($el in ($entry -split "`r?`n")) { $out.Add($el) }
            $skipping = $true
            continue
        }
        if ($skipping -and $ln -match '^<a id="') { $skipping = $false }
        if (-not $skipping) { $out.Add($ln) }
    }
    Set-Content -LiteralPath $KedbFile -Value ($out -join "`n") -Encoding utf8
} else {
    Add-Content -LiteralPath $KedbFile -Value "`n$entry" -Encoding utf8
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'KEDB entry present' -ScriptBlock {
    if (-not (Select-String -LiteralPath $KedbFile -SimpleMatch "<a id=`"$anchor`">" -Quiet)) { throw 'KEDB entry not found' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

$verb = if ($entryExists) { 'replaced' } else { 'appended' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ora_code = $Code; action = $verb; file = $KedbFile } -Msg 'KEDB entry written'
exit $script:EX_OK
