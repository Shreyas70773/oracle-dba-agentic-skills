# TIER: T2 | REVERSIBLE | create/configure a listener in listener.ora ; --dry-run default ; --execute to act
#
# Listener creation & configuration for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to listener_create_config.sh. Host operation (edits
# $TNS_ADMIN\listener.ora and reloads) -> mechanism "script".
#
# Why T2 (reversible): writing a NAMED listener block plus (optionally) a STATIC
# SID_LIST is additive and reversible - every edit takes a timestamped backup of
# listener.ora first, and a reload (not a restart) re-reads config without dropping
# existing endpoints. Rollback = restore the printed backup and reload.
#
# What it does (idempotent):
#   * ensures TNS_ADMIN\listener.ora exists (create-if-missing)
#   * if a listener block named -Listener already matches the requested host/port,
#     it NO-OPs (outcome=noop)
#   * otherwise rewrites the block atomically (write temp, swap)
#   * optionally adds a STATIC SID_LIST_<listener> entry (-StaticSid / -StaticService)
#     for the "static registration" half of that task
#   * `lsnrctl reload` (least-disruptive) to apply, then verifies with `lsnrctl status`
#
# Static vs dynamic: this script owns the STATIC side (listener.ora SID_LIST). The
# DYNAMIC side (PMON/LREG registering service_names) is an in-DB action - see
# sql\force_service_registration.sql and sql\service_registration_status.sql.
#
# Secrets: none (listener.ora + lsnrctl use OS auth). NEVER place credentials here.
#
# Usage:
#   .\listener_create_config.ps1 -Listener LISTENER -DbHost myhost -Port 1521 --execute
#   .\listener_create_config.ps1 -Listener LIST2 -DbHost myhost -Port 1531 `
#        -StaticSid ORCL -StaticService orcl.example.com `
#        -OracleHome C:\app\oracle\product\19.0.0\dbhome_1 --execute
#
# Env: TNS_ADMIN (defaults to $ORACLE_HOME\network\admin). ODB_LISTENER default name.
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Listener,
    [string]$DbHost,
    [int]$Port = 1521,
    [string]$StaticSid,
    [string]$StaticService,
    [string]$OracleHome,
    [string]$Proto = 'TCP',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Skill = 'networking'
$Task  = 'lsnr-config'
$Tier  = 'T2'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 38 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

if (-not $Listener) { $Listener = if ($env:ODB_LISTENER) { $env:ODB_LISTENER } else { 'LISTENER' } }
if (-not $OracleHome) { $OracleHome = if ($env:ORACLE_HOME) { $env:ORACLE_HOME } else { '' } }

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'create/configure listener.ora ; backup+reload ; --dry-run default ; --execute to act'

function Fail-Usage {
    param([string]$Message)
    [Console]::Error.WriteLine("ERROR: $Message")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg $Message
    exit $script:EX_USAGE
}

# ---- validate inputs (block injection into the .ora) ----
if ($Listener -notmatch '^[A-Za-z][A-Za-z0-9_]{0,62}$') { Fail-Usage 'invalid -Listener name' }
if (-not $DbHost) { Fail-Usage '-DbHost is required' }
if ($DbHost -notmatch '^[A-Za-z0-9_.-]{1,253}$') { Fail-Usage 'invalid -DbHost' }
if ($Port -lt 1 -or $Port -gt 65535) { Fail-Usage '-Port out of range' }
if ($Proto -notmatch '^(TCP|TCPS|IPC)$') { Fail-Usage 'invalid -Proto (TCP|TCPS|IPC)' }
if ($StaticSid -and ($StaticSid -notmatch '^[A-Za-z0-9_$#]{1,30}$')) { Fail-Usage 'invalid -StaticSid' }
if ($StaticService -and ($StaticService -notmatch '^[A-Za-z0-9_.$#-]{1,128}$')) { Fail-Usage 'invalid -StaticService' }

# ---- locate TNS_ADMIN / listener.ora ----
$TnsAdmin = $env:TNS_ADMIN
if (-not $TnsAdmin) {
    if (-not $OracleHome) { Fail-Usage 'set TNS_ADMIN or pass -OracleHome (or set $env:ORACLE_HOME)' }
    $TnsAdmin = Join-Path $OracleHome 'network\admin'
}
$ListenerOra = Join-Path $TnsAdmin 'listener.ora'

# ---- desired block text ----
function Get-ListenerBlock {
    @"
$Listener =
  (DESCRIPTION_LIST =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = $Proto)(HOST = $DbHost)(PORT = $Port))
    )
  )
"@
}
function Get-StaticBlock {
    if (-not $StaticSid) { return '' }
    $gdb = if ($StaticService) { $StaticService } else { $StaticSid }
    $oh  = if ($OracleHome) { $OracleHome } else { '%ORACLE_HOME%' }
    @"
SID_LIST_$Listener =
  (SID_LIST =
    (SID_DESC =
      (GLOBAL_DBNAME = $gdb)
      (ORACLE_HOME = $oh)
      (SID_NAME = $StaticSid)
    )
  )
"@
}

# ---- idempotency probe: does listener.ora already contain a matching block? ----
function Test-AlreadyConfigured {
    if (-not (Test-Path -LiteralPath $ListenerOra)) { return $false }
    $content = Get-Content -LiteralPath $ListenerOra -Raw
    if ($content -notmatch "(?im)^\s*$Listener\s*=") { return $false }
    if ($content -notmatch "(?i)HOST\s*=\s*$([regex]::Escape($DbHost))") { return $false }
    if ($content -notmatch "(?i)PORT\s*=\s*$Port") { return $false }
    if ($StaticSid) {
        if ($content -notmatch "(?im)^\s*SID_LIST_$Listener\s*=") { return $false }
        if ($content -notmatch "(?i)SID_NAME\s*=\s*$([regex]::Escape($StaticSid))") { return $false }
    }
    return $true
}

# ---- DRY RUN ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] target file: $ListenerOra -----")
    [Console]::Error.WriteLine('----- [dry-run] would ensure this listener block exists: -----')
    [Console]::Error.WriteLine((Get-ListenerBlock))
    if ($StaticSid) {
        [Console]::Error.WriteLine('----- [dry-run] plus this STATIC SID_LIST block: -----')
        [Console]::Error.WriteLine((Get-StaticBlock))
    }
    [Console]::Error.WriteLine("----- [dry-run] then: backup listener.ora -> lsnrctl reload $Listener -> lsnrctl status $Listener -----")
    if (Test-AlreadyConfigured) {
        [Console]::Error.WriteLine('(idempotent: listener.ora ALREADY matches -> this would be a NO-OP)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ listener = $Listener; file = $ListenerOra } -Msg 'dry-run: already configured; --execute would no-op'
    } else {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ listener = $Listener; file = $ListenerOra } -Msg 'dry-run preview; --execute to write+reload'
    }
    exit $script:EX_OK
}

# ---- EXECUTE ----
if (Test-AlreadyConfigured) {
    [Console]::Error.WriteLine("listener.ora already matches the requested config for '$Listener' (noop).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ listener = $Listener; file = $ListenerOra } -Msg 'already configured; nothing to change'
    exit $script:EX_OK
}

if (-not (Test-Path -LiteralPath $TnsAdmin)) { New-Item -ItemType Directory -Force -Path $TnsAdmin | Out-Null }
if (-not (Test-Path -LiteralPath $ListenerOra)) { New-Item -ItemType File -Path $ListenerOra | Out-Null }

# Precheck: TNS_ADMIN writable.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'TNS_ADMIN writable' -ScriptBlock {
    try { $probe = Join-Path $TnsAdmin ".odb_write_probe_$PID"; Set-Content -LiteralPath $probe -Value 'x' -Encoding utf8; Remove-Item -LiteralPath $probe -Force } catch { throw 'not writable' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

# Backup (timestamped) so the change is reversible.
$stamp  = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$Backup = "$ListenerOra.$stamp.bak"
Copy-Item -LiteralPath $ListenerOra -Destination $Backup -Force
[Console]::Error.WriteLine("Backed up $ListenerOra -> $Backup (rollback: restore this file and 'lsnrctl reload $Listener').")
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ backup = $Backup } -Msg 'listener.ora backed up before edit'

# Rebuild: drop any old block(s) for this listener (top-level token at col 0), append fresh.
$lines = Get-Content -LiteralPath $ListenerOra
$kept  = New-Object System.Collections.Generic.List[string]
$skip  = $false
foreach ($ln in $lines) {
    if ($ln -match '^[A-Za-z]') {
        if ($ln -match "^$Listener\s*=" -or $ln -match "^SID_LIST_$Listener\s*=") { $skip = $true } else { $skip = $false }
    }
    if (-not $skip) { $kept.Add($ln) }
}
$kept.Add('')
foreach ($l in (Get-ListenerBlock) -split "`r?`n") { $kept.Add($l) }
if ($StaticSid) {
    $kept.Add('')
    foreach ($l in (Get-StaticBlock) -split "`r?`n") { $kept.Add($l) }
}

$tmp = "$ListenerOra.tmp.$stamp"
Set-Content -LiteralPath $tmp -Value $kept -Encoding utf8
Move-Item -LiteralPath $tmp -Destination $ListenerOra -Force
$staticLabel = if ($StaticSid) { $StaticSid } else { 'none' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ listener = $Listener; host = $DbHost; port = $Port; static = $staticLabel } -Msg 'listener.ora updated'

# Apply with the least-disruptive reload (falls back to start if down).
if (Get-Command lsnrctl -ErrorAction SilentlyContinue) {
    & lsnrctl status $Listener *> $null
    if ($LASTEXITCODE -eq 0) { & lsnrctl reload $Listener | Out-Null }
    else { & lsnrctl start $Listener | Out-Null }
} else {
    [Console]::Error.WriteLine('WARN: lsnrctl not on PATH; edited listener.ora but could not reload. Reload manually.')
}

# Postcheck: listener answers and (if static) advertises the SID/service.
$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "listener $Listener up and advertising config" -ScriptBlock {
    & lsnrctl status $Listener *> $null
    if ($LASTEXITCODE -ne 0) { throw 'listener not answering' }
    if ($StaticSid) {
        $svc = if ($StaticService) { $StaticService } else { $StaticSid }
        $st = (& lsnrctl status $Listener 2>&1 | Out-String)
        if ($st -notmatch "(?i)(Instance `"$([regex]::Escape($StaticSid))`"|Service `"$([regex]::Escape($svc))`")") { throw 'static SID/service not advertised' }
    }
}
if ($qc -ne $script:EX_OK) {
    [Console]::Error.WriteLine("Postcheck failed. To roll back: Copy-Item '$Backup' '$ListenerOra' -Force ; lsnrctl reload $Listener")
    exit $qc
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key listener_configured -Value 1
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ listener = $Listener } -Msg "listener created/configured and verified; backup at $Backup"
exit $script:EX_OK
