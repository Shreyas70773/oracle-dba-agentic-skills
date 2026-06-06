<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only ORA-error diagnosis (self-executes freely)

.DESCRIPTION
  ORA-error diagnosis (L2). Behaviour-equivalent to ora_error_diagnose.sh. Surfaces
  every occurrence of a given ORA-NNNNN code in the alert log / ADR through the SQLcl
  saved connection dba_ai_conn (wallet), looks it up in the local Known Error DB
  (KEDB), and prints the recommended first action. Read-only: no DML/DDL, no kill, no
  host action. ORA-00600/07445 (internal error) is flagged and routed to the deep
  runbook references/runbooks.md#ora-600-7445 — this script never works the SR.

  Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent (read).

.PARAMETER Code
  Numeric ORA code WITHOUT the ORA- prefix (e.g. 01555, 00600). Omit / ALL for a broad scan.
.PARAMETER Kedb
  Known Error DB markdown file (default references/kedb.md).
#>
# TIER: T1 | OBSERVE | read-only ORA-error diagnosis (self-executes freely)
[CmdletBinding()]
param(
    [string]$Code = 'ALL',
    [string]$Kedb,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'ora-error-diagnose-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlFile    = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'ora_error_diagnose.sql'
$RefDir     = Join-Path $PSScriptRoot '../references'
$KedbFile   = if ($Kedb) { $Kedb } elseif ($env:ODB_KEDB_FILE) { $env:ODB_KEDB_FILE } else { Join-Path (Resolve-Path $RefDir).Path 'kedb.md' }
$Runbook600 = 'references/runbooks.md#ora-600-7445'

if ($Help) {
    Write-Host "Usage: ora_error_diagnose.ps1 [-Code <NNNNN>] [-Kedb <file>]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

if ($Code -ne 'ALL' -and $Code -notmatch '^[0-9]{3,5}$') {
    Write-Error "ERROR: -Code '$Code' must be 3-5 digits (no ORA- prefix) or omitted."
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid ORA code'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only ORA-error diagnosis + KEDB lookup'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ora_code = $Code } -Msg "diagnosing ORA-$Code (read-only)"

$report = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE ORA_CODE=$Code`n@$SqlFile"
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc; ora_code = $Code } -Msg 'ORA-error diagnosis query failed'
    exit $rc
}
Write-Output $reportText

function Get-Keyval([string]$text, [string]$key) {
    $m = [regex]::Matches($text, "KEYVAL $key=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
$occur    = Get-Keyval $reportText 'occurrences_30d'
$internal = Get-Keyval $reportText 'is_internal_error'
$lastSeen = Get-Keyval $reportText 'last_seen'

if ($occur) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'ora_occurrences_30d' -Value $occur }

# --- KEDB lookup (Known Error DB documentation task L2) ---
[Console]::Error.WriteLine("----- KEDB lookup for ORA-$Code -----")
if ($Code -ne 'ALL' -and (Test-Path -LiteralPath $KedbFile)) {
    $lines = Get-Content -LiteralPath $KedbFile
    $anchorRe = "ora-0*$Code`""
    if (($lines -join "`n") -match "(?i)ora-0*$Code\b|ORA-0*$Code\b") {
        $inblk = $false
        foreach ($ln in $lines) {
            if ($ln -match "(?i)$anchorRe") { $inblk = $true }
            elseif ($inblk -and $ln -match '^<a id=' -and $ln -notmatch "(?i)$anchorRe") { $inblk = $false }
            if ($inblk) { [Console]::Error.WriteLine($ln) }
        }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ora_code = $Code; finding = 'kedb_hit' } -Msg "KEDB entry found for ORA-$Code"
    } else {
        [Console]::Error.WriteLine("(no KEDB entry for ORA-$Code yet - add one with scripts/kedb_document.ps1)")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ora_code = $Code; finding = 'kedb_miss' } -Msg "no KEDB entry for ORA-$Code"
    }
}

# --- Internal-error routing (ORA-00600 / ORA-07445) ---
if ($internal -eq 'true' -or $Code -match '^0*(600|7445)$') {
    $lastSeenOut = if ($lastSeen) { $lastSeen } else { 'unknown' }
    $occOut      = if ($occur) { $occur } else { '0' }
    $banner = @"
================================================================================
  INTERNAL ERROR (ORA-00600 / ORA-07445) DIAGNOSIS PATH
  This is a deep RCA / Oracle-Support task (L3). Do NOT attempt a fix from this
  report. Collect diagnostics (scripts/collect_diagnostics.ps1) and follow:
      $Runbook600
  last_seen=$lastSeenOut occurrences_30d=$occOut
================================================================================
"@
    [Console]::Error.WriteLine($banner)
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ora_code = $Code; finding = 'internal_error' } -Msg "internal error; route to runbook $Runbook600"
}

$occurOut = if ($occur) { $occur } else { '0' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ora_code = $Code; occurrences_30d = $occurOut } -Msg 'ORA-error diagnosis complete'
exit $script:EX_OK
