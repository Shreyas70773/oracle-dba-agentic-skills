# TIER: T1/T2 | OBSERVE+REVERSIBLE | list/show=T1 read-only ; manualbackup=T2 (--dry-run default ; --execute to act)
#
# ocr_backup.ps1 - Oracle Cluster Registry (OCR) backup helper for RAC GI.
# Behaviour-equivalent to ocr_backup.sh. Taking an OCR manual backup is REVERSIBLE
# and low blast-radius: it only WRITES a new backup copy, never modifies the live
# OCR -> T2. RESTORING / REPLACING / repairing OCR or the voting disk is DESTRUCTIVE
# (T3) and lives ONLY in references/runbooks.md#ocr-voting -- never here.
#
# Why a script and not SQLcl MCP: ocrconfig/ocrcheck are HOST-level GI tools
# (SQLcl MCP restrict 4 = no host commands), so mechanism "script".
#
# Subcommands:
#   list           (T1) ocrconfig -showbackup. Read-only.
#   show           (T1) ocrcheck summary. Read-only.
#   manualbackup   (T2) ocrconfig -manualbackup. Idempotent within -WindowHours
#                  (default 24). --dry-run default. Requires Administrator on Windows.
#
# Secrets: none. OS authentication only. NEVER pass DB credentials.
#
# Usage:
#   .\ocr_backup.ps1 list
#   .\ocr_backup.ps1 show
#   .\ocr_backup.ps1 manualbackup [-WindowHours N] [-GridHome PATH] [--execute]

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [int]$WindowHours = 24,
    [string]$GridHome,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$Skill = 'rac'

if (-not $GridHome) {
    if ($env:GRID_HOME)   { $GridHome = $env:GRID_HOME }
    elseif ($env:ORACLE_HOME) { $GridHome = $env:ORACLE_HOME }
}

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 36 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('list','show','manualbackup')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected list|show|manualbackup).")
    exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Find-Bin {
    param([string]$Name)
    if ($GridHome) {
        foreach ($ext in @('.bat','.exe')) {
            $p = Join-Path (Join-Path $GridHome 'bin') "$Name$ext"
            if (Test-Path $p) { return $p }
        }
    }
    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}
$Ocrconfig = Find-Bin 'ocrconfig'
$Ocrcheck  = Find-Bin 'ocrcheck'

if (-not $Ocrconfig) {
    [Console]::Error.WriteLine("ERROR: ocrconfig not found (set -GridHome or ORACLE_HOME). Not a GI host?")
    Write-LogEvent -Skill $Skill -Task "ocr-$Subcommand" -Tier T1 -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg 'ocrconfig not found'
    exit $script:EX_PRECHECK
}

# ============================ LIST / SHOW (T1) =============================
if ($Subcommand -eq 'list') {
    $Tier = 'T1'; $Task = 'ocr-list'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'list OCR backups (read-only)'
    $out = & $Ocrconfig -showbackup 2>&1
    $rc  = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_GENERAL } -Msg "ocrconfig -showbackup exited $rc"
        exit $script:EX_GENERAL
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'OCR backup list reported'
    exit $script:EX_OK
}

if ($Subcommand -eq 'show') {
    $Tier = 'T1'; $Task = 'ocr-show'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'ocrcheck integrity summary (read-only)'
    if (-not $Ocrcheck) {
        [Console]::Error.WriteLine('ERROR: ocrcheck not found.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_PRECHECK } -Msg 'ocrcheck not found'
        exit $script:EX_PRECHECK
    }
    $out = & $Ocrcheck 2>&1
    $rc  = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ ocrcheck_rc = $rc } -Msg 'ocrcheck summary reported'
    exit $script:EX_OK
}

# ============================ MANUALBACKUP (T2) ===========================
$Tier = 'T2'; $Task = 'ocr-manualbackup'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'OCR manual backup (write-only, never alters live OCR) ; --dry-run default ; --execute to act'

# Idempotency: newest manual backup within window -> no-op.
function Test-RecentManualBackup {
    $out = & $Ocrconfig -showbackup manual 2>$null
    $text = ($out | Out-String)
    if (-not $text) { return $false }
    $m = [regex]::Match($text, '\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}')
    if (-not $m.Success) { return $false }
    try {
        $ts = [datetime]::ParseExact($m.Value, 'yyyy/MM/dd HH:mm:ss', $null)
    } catch { return $false }
    $ageH = ((Get-Date) - $ts).TotalHours
    return ($ageH -lt $WindowHours)
}

if (Test-RecentManualBackup) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ window_h = $WindowHours } -Msg 'recent manual OCR backup already exists within window; skipping'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: $Ocrconfig -manualbackup -----")
    [Console]::Error.WriteLine("(writes a NEW OCR backup copy; never touches the live OCR. Idempotent within ${WindowHours}h.)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run preview; --execute to take manual OCR backup'
    exit $script:EX_OK
}

# Execute path needs Administrator (ocrconfig -manualbackup is privileged).
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    [Console]::Error.WriteLine('ERROR: ocrconfig -manualbackup requires Administrator. Re-run from an elevated session.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked `
        -Extra @{ code = $script:EX_PRECHECK } -Msg 'manualbackup blocked: not running as Administrator'
    exit $script:EX_PRECHECK
}

$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ocrcheck reports OCR integrity OK' -ScriptBlock {
    if (-not $Ocrcheck) { throw 'ocrcheck not found' }
    & $Ocrcheck | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "ocrcheck rc=$LASTEXITCODE" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$out = & $Ocrconfig -manualbackup 2>&1
$rc  = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "ocrconfig -manualbackup exited $rc"
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'manual OCR backup present' -ScriptBlock {
    if (-not (Test-RecentManualBackup)) { throw 'no recent manual OCR backup found after run' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'ocr_manual_backup_taken' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'manual OCR backup taken and verified'
exit $script:EX_OK
