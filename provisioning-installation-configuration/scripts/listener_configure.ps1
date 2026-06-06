# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create / configure an Oracle Net listener (listener.ora) and start it via lsnrctl.
# Behaviour-equivalent to listener_configure.sh. Oracle 19c & 23ai, EE.
#
# HOST/OS operation (writes $env:ORACLE_HOME or $env:TNS_ADMIN\listener.ora, runs lsnrctl).
# Mechanism: script. CANNOT go through SQLcl MCP (host commands blocked at restrict
# level 4). Uses OS/grid authentication only; NO plaintext credentials anywhere.
#
# Idempotent:
#   * listener.ora already defines the named listener on the host/port AND it is
#     running -> no-op.
#   * Otherwise writes/refreshes the entry (backing up listener.ora first) and
#     (re)loads/starts the listener.
#
# Usage:
#   .\listener_configure.ps1 -Name LISTENER -Port 1521 -ListenerHost db01.example.com     # dry-run (default)
#   .\listener_configure.ps1 -Name LISTENER -Port 1521 -ListenerHost db01.example.com --execute
#   .\listener_configure.ps1 -Name LISTENER -Status                                        # T1 read-only status
#   Optional: -TnsAdmin C:\path  (defaults to $env:TNS_ADMIN or $env:ORACLE_HOME\network\admin)
#             -Protocol TCP|TCPS (default TCP)
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Name = 'LISTENER',
    [int]$Port = 1521,
    [string]$ListenerHost,
    [ValidateSet('TCP','TCPS')][string]$Protocol = 'TCP',
    [string]$TnsAdmin,
    [switch]$Status,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# Resolve TNS_ADMIN if not given.
if (-not $TnsAdmin) {
    if ($env:TNS_ADMIN)      { $TnsAdmin = $env:TNS_ADMIN }
    elseif ($env:ORACLE_HOME) { $TnsAdmin = Join-Path $env:ORACLE_HOME 'network\admin' }
    else {
        [Console]::Error.WriteLine('ERROR: cannot resolve TNS_ADMIN; set $env:TNS_ADMIN or $env:ORACLE_HOME, or pass -TnsAdmin.')
        Write-LogEvent -Skill $Skill -Task 'listener-config' -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'no TNS_ADMIN'
        exit $script:EX_USAGE
    }
}
$LsnrOra = Join-Path $TnsAdmin 'listener.ora'

# --------------------------- STATUS (T1) -----------------------------------
if ($Status) {
    Write-Banner -Tier 'T1' -Class 'OBSERVE' -Note 'lsnrctl status (read-only)'
    if (-not (Get-Command lsnrctl -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: lsnrctl not found on PATH (ORACLE_HOME\bin not in PATH?).')
        Write-LogEvent -Skill $Skill -Task 'listener-status' -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'lsnrctl not found'
        exit $script:EX_CONNECT
    }
    $env:TNS_ADMIN = $TnsAdmin
    try { & lsnrctl status $Name } catch { }
    Write-LogEvent -Skill $Skill -Task 'listener-status' -Tier T1 -DryRun $false -Outcome ok -Extra @{ name = $Name } -Msg 'listener status reported'
    exit $script:EX_OK
}

# --------------------------- validation ------------------------------------
function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_]{0,62}$') }
function Test-Hostname { param([string]$V) return ($V -match '^[A-Za-z0-9._-]{1,253}$') }

$Tier = 'T2'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $ListenerHost) {
    try { $ListenerHost = [System.Net.Dns]::GetHostEntry([string]$env:COMPUTERNAME).HostName } catch { $ListenerHost = $env:COMPUTERNAME }
}

if (-not (Test-Ident $Name)) {
    [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid listener name.")
    Write-LogEvent -Skill $Skill -Task 'listener-config' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid listener name'
    exit $script:EX_USAGE
}
if ($Port -lt 1 -or $Port -gt 65535) {
    [Console]::Error.WriteLine("ERROR: -Port '$Port' is invalid (1-65535).")
    Write-LogEvent -Skill $Skill -Task 'listener-config' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid port'
    exit $script:EX_USAGE
}
if (-not (Test-Hostname $ListenerHost)) {
    [Console]::Error.WriteLine("ERROR: -ListenerHost '$ListenerHost' is invalid.")
    Write-LogEvent -Skill $Skill -Task 'listener-config' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid host'
    exit $script:EX_USAGE
}

$Task = 'listener-config'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "configure listener $Name on ${ListenerHost}:$Port ; --dry-run default ; --execute to act"

# Desired stanza for this listener.
$Desired = @"
$Name =
  (DESCRIPTION_LIST =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = $Protocol)(HOST = $ListenerHost)(PORT = $Port))
      (ADDRESS = (PROTOCOL = IPC)(KEY = EXTPROC1521))
    )
  )
"@

function Test-AlreadyConfigured {
    if (-not (Test-Path -LiteralPath $LsnrOra)) { return $false }
    $content = Get-Content -LiteralPath $LsnrOra -Raw
    if ($content -notmatch "(?m)^$([regex]::Escape($Name))\s*=") { return $false }
    if ($content -notmatch "HOST\s*=\s*$([regex]::Escape($ListenerHost))\b") { return $false }
    if ($content -notmatch "PORT\s*=\s*$Port\b") { return $false }
    return $true
}
function Test-ListenerRunning {
    if (-not (Get-Command lsnrctl -ErrorAction SilentlyContinue)) { return $false }
    $env:TNS_ADMIN = $TnsAdmin
    try { & lsnrctl status $Name *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false }
}

# --------------------------- DRY-RUN (default) -----------------------------
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] listener.ora target: $LsnrOra -----")
    [Console]::Error.WriteLine('----- [dry-run] would ensure this stanza exists: -----')
    [Console]::Error.WriteLine($Desired)
    if ((Test-AlreadyConfigured) -and (Test-ListenerRunning)) {
        [Console]::Error.WriteLine("(idempotent: listener '$Name' already configured on ${ListenerHost}:$Port and running -> no-op)")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; host = $ListenerHost; port = $Port } -Msg 'dry-run: already configured+running'
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would: backup listener.ora -> write stanza -> 'lsnrctl reload/start $Name' -----")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; host = $ListenerHost; port = $Port } -Msg 'dry-run preview; --execute to configure+start'
    }
    exit $script:EX_OK
}

# --------------------------- EXECUTE ---------------------------------------
if (-not (Get-Command lsnrctl -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine('ERROR: lsnrctl not found on PATH.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'lsnrctl not found'
    exit $script:EX_CONNECT
}

# Precheck: TNS_ADMIN dir writable.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'TNS_ADMIN dir writable' -ScriptBlock {
    if (-not (Test-Path -LiteralPath $TnsAdmin)) { New-Item -ItemType Directory -Force -Path $TnsAdmin | Out-Null }
    $probe = Join-Path $TnsAdmin (".odbprobe_{0}" -f ([System.IO.Path]::GetRandomFileName()))
    try { Set-Content -LiteralPath $probe -Value 'x' -Encoding ascii; Remove-Item -LiteralPath $probe -Force } catch { throw 'TNS_ADMIN not writable' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

if ((Test-AlreadyConfigured) -and (Test-ListenerRunning)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ name = $Name; host = $ListenerHost; port = $Port } -Msg 'listener already configured+running (idempotent no-op)'
    exit $script:EX_OK
}

# Back up existing listener.ora (timestamped) and strip any prior stanza for this name.
if (Test-Path -LiteralPath $LsnrOra) {
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $bak = "$LsnrOra.bak.$stamp"
    Copy-Item -LiteralPath $LsnrOra -Destination $bak -Force
    [Console]::Error.WriteLine("[info] backed up existing listener.ora -> $bak")
    # Remove a leading "<NAME> =" block up to the next top-level entry.
    $lines = Get-Content -LiteralPath $bak
    $out = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($line in $lines) {
        if ($line -match "^$([regex]::Escape($Name))\s*=") { $skip = $true; continue }
        if ($skip -and $line -match '^[A-Za-z0-9_]+\s*=' -and $line -notmatch "^$([regex]::Escape($Name))\s*=") { $skip = $false }
        if (-not $skip) { $out.Add($line) }
    }
    Set-Content -LiteralPath $LsnrOra -Value $out -Encoding ascii
}

# Append the desired stanza.
$header = "`n# --- listener $Name managed by oracle-dba provisioning ($((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))) ---"
Add-Content -LiteralPath $LsnrOra -Value $header -Encoding ascii
Add-Content -LiteralPath $LsnrOra -Value $Desired -Encoding ascii

# (Re)load: start if not running, reload if running.
$env:TNS_ADMIN = $TnsAdmin
if (Test-ListenerRunning) {
    & lsnrctl reload $Name
    if ($LASTEXITCODE -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'lsnrctl reload failed'
        exit $script:EX_GENERAL
    }
} else {
    & lsnrctl start $Name
    if ($LASTEXITCODE -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'lsnrctl start failed'
        exit $script:EX_GENERAL
    }
}

# Postcheck: listener is up and listening on the requested endpoint.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "listener up on port $Port" -ScriptBlock {
    $env:TNS_ADMIN = $TnsAdmin
    $out = (& lsnrctl status $Name 2>&1 | Out-String)
    if ($out -notmatch "PORT=$Port|PORT = $Port") { throw 'listener not on requested port' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; host = $ListenerHost; port = $Port } -Msg 'listener configured and running'
exit $script:EX_OK
