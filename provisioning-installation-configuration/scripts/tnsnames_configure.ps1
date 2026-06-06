# TIER: T1/T2 | OBSERVE+REVERSIBLE | check=T1 read-only ; add-alias/set-sqlnet=T2 (--dry-run default ; --execute)
#
# tnsnames.ora / sqlnet.ora setup for Oracle 19c & 23ai, EE. Behaviour-equivalent to
# tnsnames_configure.sh. HOST/OS operation (edits $env:TNS_ADMIN\tnsnames.ora and
# sqlnet.ora, runs tnsping). mechanism: script. NOT through SQLcl MCP. No credentials
# are ever written to these files (descriptors only; passwords live in the wallet).
#
# Subcommands:
#   check  [-Alias NAME]                        (T1) tnsping all or one alias. Read-only.
#   add-alias -Alias NAME -DbHost H -Port P -Service S [-Protocol TCP|TCPS]
#                                               (T2) ensure a tnsnames alias exists (idempotent).
#   set-sqlnet -Key K -Value V                  (T2) set ONE sqlnet.ora parameter (idempotent).
#
# Idempotent + reversible (timestamped backups before any edit). Secrets: wallet only.
#
# Usage:
#   .\tnsnames_configure.ps1 check
#   .\tnsnames_configure.ps1 add-alias -Alias SALESDB -DbHost db01 -Port 1521 -Service sales.example.com --execute
#   .\tnsnames_configure.ps1 set-sqlnet -Key SQLNET.WALLET_OVERRIDE -Value TRUE --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Alias,
    [string]$DbHost,
    [int]$Port = 1521,
    [string]$Service,
    [ValidateSet('TCP','TCPS')][string]$Protocol = 'TCP',
    [string]$Key,
    [string]$Value,
    [string]$TnsAdmin,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 25 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) { Show-Usage; if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK } }
if ($Subcommand -notin @('check','add-alias','set-sqlnet')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected check|add-alias|set-sqlnet).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

if (-not $TnsAdmin) {
    if ($env:TNS_ADMIN)       { $TnsAdmin = $env:TNS_ADMIN }
    elseif ($env:ORACLE_HOME) { $TnsAdmin = Join-Path $env:ORACLE_HOME 'network\admin' }
    else {
        [Console]::Error.WriteLine('ERROR: cannot resolve TNS_ADMIN; set $env:TNS_ADMIN or $env:ORACLE_HOME, or pass -TnsAdmin.')
        Write-LogEvent -Skill $Skill -Task "tns-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'no TNS_ADMIN'
        exit $script:EX_USAGE
    }
}
$Tnsnames = Join-Path $TnsAdmin 'tnsnames.ora'
$Sqlnet   = Join-Path $TnsAdmin 'sqlnet.ora'

# Reject credential-looking inputs.
foreach ($f in @($DbHost, $Service, $Value)) {
    if ($f -and ($f -match '.+/.+@' -or $f -match '(?i)password=')) {
        [Console]::Error.WriteLine('ERROR: credential-looking value rejected; net config holds no secrets (wallet only).')
        Write-LogEvent -Skill $Skill -Task "tns-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext value rejected'
        exit $script:EX_SECRET
    }
}

function Backup-File {
    param([string]$F)
    if (Test-Path -LiteralPath $F) {
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
        Copy-Item -LiteralPath $F -Destination "$F.bak.$stamp" -Force
        [Console]::Error.WriteLine("[info] backed up $F -> $F.bak.$stamp")
    }
}

# ============================ CHECK (T1) ===================================
if ($Subcommand -eq 'check') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'tnsping connectivity test (read-only)'
    if (-not (Get-Command tnsping -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: tnsping not found on PATH.')
        Write-LogEvent -Skill $Skill -Task 'tns-check' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'tnsping not found'
        exit $script:EX_CONNECT
    }
    $env:TNS_ADMIN = $TnsAdmin
    if ($Alias) {
        try { & tnsping $Alias } catch { }
    } else {
        [Console]::Error.WriteLine("[info] tnsnames.ora: $Tnsnames")
        if (Test-Path -LiteralPath $Tnsnames) {
            $aliases = Select-String -LiteralPath $Tnsnames -Pattern '^([A-Za-z0-9_.]+)\s*=' | ForEach-Object { $_.Matches[0].Groups[1].Value }
            foreach ($a in $aliases) { [Console]::Error.WriteLine("--- tnsping $a ---"); try { & tnsping $a } catch { } }
        } else {
            [Console]::Error.WriteLine("[info] no tnsnames.ora present at $Tnsnames")
        }
    }
    Write-LogEvent -Skill $Skill -Task 'tns-check' -Tier $Tier -DryRun $false -Outcome ok -Msg 'tnsping connectivity checked'
    exit $script:EX_OK
}

# ============================ T2 setup =====================================
$Tier = 'T2'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# ---------------------------- ADD-ALIAS ------------------------------------
if ($Subcommand -eq 'add-alias') {
    $Task = 'tns-add-alias'
    if ($Alias) { $Alias = $Alias.ToUpper() }
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "ensure tnsnames alias $Alias ; --dry-run default ; --execute to act"
    if (-not $Alias -or -not $DbHost -or -not $Service) {
        [Console]::Error.WriteLine('ERROR: -Alias, -DbHost and -Service are required for add-alias.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing alias/host/service'
        exit $script:EX_USAGE
    }
    if ($Alias -notmatch '^[A-Za-z][A-Za-z0-9_.]{0,127}$') { [Console]::Error.WriteLine("ERROR: -Alias '$Alias' invalid."); exit $script:EX_USAGE }
    if ($Port -lt 1 -or $Port -gt 65535) { [Console]::Error.WriteLine("ERROR: -Port '$Port' invalid (1-65535)."); exit $script:EX_USAGE }

    $Desired = @"
$Alias =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = $Protocol)(HOST = $DbHost)(PORT = $Port))
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = $Service))
  )
"@

    function Test-AliasPresent {
        if (-not (Test-Path -LiteralPath $Tnsnames)) { return $false }
        $c = Get-Content -LiteralPath $Tnsnames -Raw
        if ($c -notmatch "(?m)^$([regex]::Escape($Alias))\s*=") { return $false }
        if ($c -notmatch "HOST\s*=\s*$([regex]::Escape($DbHost))\b") { return $false }
        if ($c -notmatch "PORT\s*=\s*$Port\b") { return $false }
        if ($c -notmatch "SERVICE_NAME\s*=\s*$([regex]::Escape($Service))\b") { return $false }
        return $true
    }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] tnsnames.ora target: $Tnsnames -----")
        [Console]::Error.WriteLine('----- [dry-run] would ensure this alias exists: -----')
        [Console]::Error.WriteLine($Desired)
        if (Test-AliasPresent) {
            [Console]::Error.WriteLine("(idempotent: alias '$Alias' already defined identically -> no-op)")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ alias = $Alias } -Msg 'dry-run: already present'
        } else {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ alias = $Alias } -Msg 'dry-run preview; --execute to add alias'
        }
        exit $script:EX_OK
    }

    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'TNS_ADMIN dir writable' -ScriptBlock {
        if (-not (Test-Path -LiteralPath $TnsAdmin)) { New-Item -ItemType Directory -Force -Path $TnsAdmin | Out-Null }
        $probe = Join-Path $TnsAdmin (".odbprobe_{0}" -f ([System.IO.Path]::GetRandomFileName()))
        try { Set-Content -LiteralPath $probe -Value 'x' -Encoding ascii; Remove-Item -LiteralPath $probe -Force } catch { throw 'not writable' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    if (Test-AliasPresent) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ alias = $Alias } -Msg 'alias already present (idempotent no-op)'
        exit $script:EX_OK
    }

    Backup-File $Tnsnames
    if (Test-Path -LiteralPath $Tnsnames) {
        $lines = Get-Content -LiteralPath $Tnsnames
        $out = New-Object System.Collections.Generic.List[string]
        $skip = $false
        foreach ($line in $lines) {
            if ($line -match "^$([regex]::Escape($Alias))\s*=") { $skip = $true; continue }
            if ($skip -and $line -match '^[A-Za-z0-9_.]+\s*=' -and $line -notmatch "^$([regex]::Escape($Alias))\s*=") { $skip = $false }
            if (-not $skip) { $out.Add($line) }
        }
        Set-Content -LiteralPath $Tnsnames -Value $out -Encoding ascii
    }
    $header = "`n# --- alias $Alias managed by oracle-dba provisioning ($((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))) ---"
    Add-Content -LiteralPath $Tnsnames -Value $header -Encoding ascii
    Add-Content -LiteralPath $Tnsnames -Value $Desired -Encoding ascii

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "alias $Alias present in tnsnames.ora" -ScriptBlock {
        $c = Get-Content -LiteralPath $Tnsnames -Raw
        if ($c -notmatch "(?m)^$([regex]::Escape($Alias))\s*=") { throw 'alias not present after add' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    if (Get-Command tnsping -ErrorAction SilentlyContinue) {
        $env:TNS_ADMIN = $TnsAdmin
        try { & tnsping $Alias *> $null; if ($LASTEXITCODE -eq 0) { [Console]::Error.WriteLine("[info] tnsping $Alias OK") } else { [Console]::Error.WriteLine("[warn] tnsping $Alias did not resolve (listener/service may be down)") } } catch { }
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ alias = $Alias; host = $DbHost; port = $Port } -Msg 'tnsnames alias ensured'
    exit $script:EX_OK
}

# ---------------------------- SET-SQLNET -----------------------------------
if ($Subcommand -eq 'set-sqlnet') {
    $Task = 'tns-set-sqlnet'
    if ($Key) { $Key = $Key.ToUpper() }
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "set sqlnet.ora parameter $Key ; --dry-run default ; --execute to act"
    if (-not $Key -or -not $Value) {
        [Console]::Error.WriteLine('ERROR: -Key and -Value are required for set-sqlnet.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Key/-Value'
        exit $script:EX_USAGE
    }
    if ($Key -notmatch '^[A-Za-z][A-Za-z0-9_.]{0,127}$') { [Console]::Error.WriteLine("ERROR: -Key '$Key' invalid."); exit $script:EX_USAGE }

    function Test-SqlnetSet {
        if (-not (Test-Path -LiteralPath $Sqlnet)) { return $false }
        $c = Get-Content -LiteralPath $Sqlnet
        return [bool]($c | Where-Object { $_ -match "(?i)^\s*$([regex]::Escape($Key))\s*=\s*$([regex]::Escape($Value))\s*$" })
    }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] sqlnet.ora target: $Sqlnet -----")
        [Console]::Error.WriteLine("----- [dry-run] would ensure: $Key = $Value -----")
        if (Test-SqlnetSet) {
            [Console]::Error.WriteLine('(idempotent: already set to this value -> no-op)')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ key = $Key } -Msg 'dry-run: already set'
        } else {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ key = $Key } -Msg 'dry-run preview; --execute to set sqlnet param'
        }
        exit $script:EX_OK
    }

    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'TNS_ADMIN dir writable' -ScriptBlock {
        if (-not (Test-Path -LiteralPath $TnsAdmin)) { New-Item -ItemType Directory -Force -Path $TnsAdmin | Out-Null }
        $probe = Join-Path $TnsAdmin (".odbprobe_{0}" -f ([System.IO.Path]::GetRandomFileName()))
        try { Set-Content -LiteralPath $probe -Value 'x' -Encoding ascii; Remove-Item -LiteralPath $probe -Force } catch { throw 'not writable' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    if (Test-SqlnetSet) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ key = $Key } -Msg 'sqlnet param already set (idempotent no-op)'
        exit $script:EX_OK
    }

    Backup-File $Sqlnet
    if (Test-Path -LiteralPath $Sqlnet) {
        $kept = Get-Content -LiteralPath $Sqlnet | Where-Object { $_ -notmatch "(?i)^\s*$([regex]::Escape($Key))\s*=" }
        Set-Content -LiteralPath $Sqlnet -Value $kept -Encoding ascii
    }
    Add-Content -LiteralPath $Sqlnet -Value "$Key = $Value" -Encoding ascii

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Key = $Value persisted" -ScriptBlock {
        if (-not (Test-SqlnetSet)) { throw 'sqlnet param not persisted' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ key = $Key } -Msg 'sqlnet.ora parameter set'
    exit $script:EX_OK
}
