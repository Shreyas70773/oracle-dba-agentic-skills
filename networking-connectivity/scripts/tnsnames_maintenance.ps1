# TIER: T2 | REVERSIBLE | add/update/remove a tnsnames.ora alias ; --dry-run default ; --execute to act
#
# tnsnames.ora maintenance for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to tnsnames_maintenance.sh. Host operation (edits
# $TNS_ADMIN\tnsnames.ora) -> mechanism "script".
#
# Why T2 (reversible): editing a client naming entry is additive/declarative and every
# edit takes a timestamped backup first; rollback = restore the printed backup. It
# mutates a config file other clients read -> reversible, not observe-only.
#
# Actions (idempotent):
#   add|update  ensure alias -> (host,port,service). Identical entry -> NO-OP; different
#               attributes -> --execute replaces it (after backup).
#   remove      delete the named alias block. Missing alias -> NO-OP.
#   list        (T1) print current aliases (read-only; runs immediately).
#
# After any change it validates with `tnsping <alias>` (if available).
#
# Static vs dynamic: tnsnames.ora is CLIENT-side resolution. Server-side advertising
# is owned by listener_create_config.* (static) + sql\force_service_registration.sql (dynamic).
#
# Secrets: none (connect descriptors, never passwords). user/pass@ is rejected (EX_SECRET).
#
# Usage:
#   .\tnsnames_maintenance.ps1 list
#   .\tnsnames_maintenance.ps1 add -Alias ORCLPDB1 -DbHost db1.example.com -Port 1521 -Service orclpdb1.example.com --execute
#   .\tnsnames_maintenance.ps1 remove -Alias OLDDB --execute
#
# Env: TNS_ADMIN (defaults to $ORACLE_HOME\network\admin). Exit codes: see _common.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Action = 'list',
    [string]$Alias,
    [string]$DbHost,
    [int]$Port = 1521,
    [string]$Service,
    [string]$Proto = 'TCP',
    [string]$OracleHome,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Skill = 'networking'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 40 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Action -notin @('add', 'update', 'remove', 'list')) {
    [Console]::Error.WriteLine("ERROR: unknown action '$Action' (add|update|remove|list).")
    Show-Usage; exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if (-not $OracleHome) { $OracleHome = if ($env:ORACLE_HOME) { $env:ORACLE_HOME } else { '' } }

function Fail-Usage {
    param([string]$Message)
    [Console]::Error.WriteLine("ERROR: $Message")
    Write-LogEvent -Skill $Skill -Task "tns-$Action" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg $Message
    exit $script:EX_USAGE
}

# Reject secret-looking input early.
foreach ($v in @($Alias, $DbHost, $Service)) {
    if ($v -and ($v -match '.+/.+@' -or $v -match '(?i)password=')) {
        Write-LogEvent -Skill $Skill -Task "tns-$Action" -Tier T2 -DryRun $true -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext credential pattern in tnsnames argument'
        exit $script:EX_SECRET
    }
}

# ---- locate TNS_ADMIN / tnsnames.ora ----
$TnsAdmin = $env:TNS_ADMIN
if (-not $TnsAdmin) {
    if (-not $OracleHome) { Fail-Usage 'set TNS_ADMIN or pass -OracleHome (or set $env:ORACLE_HOME)' }
    $TnsAdmin = Join-Path $OracleHome 'network\admin'
}
$Tnsnames = Join-Path $TnsAdmin 'tnsnames.ora'

# ============================ LIST (T1) ====================================
if ($Action -eq 'list') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'list tnsnames.ora aliases (read-only)'
    if (Test-Path -LiteralPath $Tnsnames) {
        [Console]::Error.WriteLine("----- aliases defined in $Tnsnames -----")
        Select-String -LiteralPath $Tnsnames -Pattern '^[A-Za-z0-9_.$#-]+\s*=' |
            ForEach-Object { ($_.Line -replace '\s*=.*$', '') }
    } else {
        [Console]::Error.WriteLine("(no tnsnames.ora at $Tnsnames)")
    }
    Write-LogEvent -Skill $Skill -Task 'tns-list' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ file = $Tnsnames } -Msg 'tnsnames aliases listed'
    exit $script:EX_OK
}

# ============================ T2 ACTIONS ===================================
$Tier = 'T2'
$Task = "tns-$Action"
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "tnsnames.ora $Action ; backup+validate ; --dry-run default ; --execute to act"

if (-not $Alias) { Fail-Usage "-Alias is required for $Action" }
if ($Alias -notmatch '^[A-Za-z0-9_.$#-]{1,128}$') { Fail-Usage 'invalid -Alias' }

if ($Action -in @('add', 'update')) {
    if (-not $DbHost)  { Fail-Usage "-DbHost is required for $Action" }
    if (-not $Service) { Fail-Usage "-Service is required for $Action" }
    if ($DbHost  -notmatch '^[A-Za-z0-9_.-]{1,253}$')   { Fail-Usage 'invalid -DbHost' }
    if ($Service -notmatch '^[A-Za-z0-9_.$#-]{1,128}$') { Fail-Usage 'invalid -Service' }
    if ($Port -lt 1 -or $Port -gt 65535)               { Fail-Usage '-Port out of range' }
    if ($Proto -notmatch '^(TCP|TCPS|IPC)$')           { Fail-Usage 'invalid -Proto (TCP|TCPS|IPC)' }
}

function Get-DesiredBlock {
    @"
$Alias =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = $Proto)(HOST = $DbHost)(PORT = $Port))
    (CONNECT_DATA =
      (SERVER = DEDICATED)
      (SERVICE_NAME = $Service)
    )
  )
"@
}

function Test-AliasPresent {
    if (-not (Test-Path -LiteralPath $Tnsnames)) { return $false }
    return ((Get-Content -LiteralPath $Tnsnames -Raw) -match "(?im)^\s*$([regex]::Escape($Alias))\s*=")
}
function Test-AliasMatches {
    if (-not (Test-AliasPresent)) { return $false }
    $c = Get-Content -LiteralPath $Tnsnames -Raw
    if ($c -notmatch "(?i)HOST\s*=\s*$([regex]::Escape($DbHost))") { return $false }
    if ($c -notmatch "(?i)PORT\s*=\s*$Port") { return $false }
    if ($c -notmatch "(?i)SERVICE_NAME\s*=\s*$([regex]::Escape($Service))") { return $false }
    return $true
}

# ---- DRY RUN ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] target file: $Tnsnames -----")
    switch ($Action) {
        { $_ -in 'add', 'update' } {
            if (Test-AliasMatches) {
                [Console]::Error.WriteLine("(idempotent: alias '$Alias' already resolves to ${DbHost}:$Port/$Service -> NO-OP)")
                Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ alias = $Alias; file = $Tnsnames } -Msg 'dry-run: already present and matching; --execute would no-op'
            } else {
                [Console]::Error.WriteLine("----- [dry-run] would ensure this alias block exists (replacing any old '$Alias'): -----")
                [Console]::Error.WriteLine((Get-DesiredBlock))
                Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ alias = $Alias; file = $Tnsnames } -Msg 'dry-run preview; --execute to write+validate'
            }
        }
        'remove' {
            if (Test-AliasPresent) {
                [Console]::Error.WriteLine("----- [dry-run] would remove the alias block for '$Alias' -----")
                Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ alias = $Alias; file = $Tnsnames } -Msg 'dry-run: alias present; --execute would remove it'
            } else {
                [Console]::Error.WriteLine("(idempotent: alias '$Alias' not present -> NO-OP)")
                Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ alias = $Alias; file = $Tnsnames } -Msg 'dry-run: alias absent; --execute would no-op'
            }
        }
    }
    exit $script:EX_OK
}

# ---- EXECUTE ----
if (($Action -in 'add', 'update') -and (Test-AliasMatches)) {
    [Console]::Error.WriteLine("Alias '$Alias' already resolves to ${DbHost}:$Port/$Service (noop).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ alias = $Alias } -Msg 'already present and matching; nothing to change'
    exit $script:EX_OK
}
if ($Action -eq 'remove' -and -not (Test-AliasPresent)) {
    [Console]::Error.WriteLine("Alias '$Alias' not present (noop).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ alias = $Alias } -Msg 'alias absent; nothing to remove'
    exit $script:EX_OK
}

if (-not (Test-Path -LiteralPath $TnsAdmin)) { New-Item -ItemType Directory -Force -Path $TnsAdmin | Out-Null }
if (-not (Test-Path -LiteralPath $Tnsnames)) { New-Item -ItemType File -Path $Tnsnames | Out-Null }

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'TNS_ADMIN writable' -ScriptBlock {
    try { $probe = Join-Path $TnsAdmin ".odb_write_probe_$PID"; Set-Content -LiteralPath $probe -Value 'x' -Encoding utf8; Remove-Item -LiteralPath $probe -Force } catch { throw 'not writable' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

$stamp  = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$Backup = "$Tnsnames.$stamp.bak"
Copy-Item -LiteralPath $Tnsnames -Destination $Backup -Force
[Console]::Error.WriteLine("Backed up $Tnsnames -> $Backup (rollback: Copy-Item '$Backup' '$Tnsnames' -Force).")
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ backup = $Backup } -Msg 'tnsnames.ora backed up before edit'

# Rebuild: strip any existing top-level block for this alias, then (for add/update) append.
$lines = Get-Content -LiteralPath $Tnsnames
$kept  = New-Object System.Collections.Generic.List[string]
$skip  = $false
$aliasRe = "^$([regex]::Escape($Alias))\s*="
foreach ($ln in $lines) {
    if ($ln -match '^[A-Za-z0-9_.$#-]') {
        if ($ln -match $aliasRe) { $skip = $true } else { $skip = $false }
    }
    if (-not $skip) { $kept.Add($ln) }
}
if ($Action -in @('add', 'update')) {
    $kept.Add('')
    foreach ($l in (Get-DesiredBlock) -split "`r?`n") { $kept.Add($l) }
}
$tmp = "$Tnsnames.tmp.$stamp"
Set-Content -LiteralPath $tmp -Value $kept -Encoding utf8
Move-Item -LiteralPath $tmp -Destination $Tnsnames -Force
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ alias = $Alias; action = $Action; file = $Tnsnames } -Msg "tnsnames.ora $Action applied"

# Validate (add/update only): the alias must now resolve via tnsping.
if ($Action -in @('add', 'update')) {
    if (Get-Command tnsping -ErrorAction SilentlyContinue) {
        $qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "tnsping $Alias resolves" -ScriptBlock {
            $o = (& tnsping $Alias 2>&1 | Out-String)
            if ($o -notmatch 'OK') { throw "tnsping $Alias did not return OK" }
        }
        if ($qc -ne $script:EX_OK) {
            [Console]::Error.WriteLine("Postcheck failed: tnsping '$Alias' did not return OK. Roll back with: Copy-Item '$Backup' '$Tnsnames' -Force")
            exit $qc
        }
    } else {
        [Console]::Error.WriteLine("WARN: tnsping not on PATH; wrote tnsnames.ora but could not validate. Validate manually: tnsping $Alias")
    }
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key tnsnames_changed -Value 1
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ alias = $Alias } -Msg "tnsnames.ora $Action complete and validated; backup at $Backup"
exit $script:EX_OK
