# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set/enable=T2 (--dry-run default ; --execute to act)
#
# Data Guard Broker (dgmgrl) configuration for Oracle 19c & 23ai, EE, Data Guard.
# Behaviour-equivalent to dg_broker_config.sh.
#
# HOST/OS operation: dgmgrl CANNOT go through the SQLcl MCP server (no host commands).
# Runs as a script; candidate to later front a guarded "oracle-dba-ops" MCP.
#
# Scope (reversible broker actions only):
#   show                                (T1) dgmgrl SHOW CONFIGURATION / DATABASE — read-only.
#   set -Property NAME -Value VAL -Member DB_UNIQUE_NAME
#                                       (T2) set a broker property idempotently. --dry-run default.
#   enable [-Member DB_UNIQUE_NAME]     (T2) ENABLE CONFIGURATION / member. Idempotent.
#
# NOT in scope (T3 -> references/runbooks.md, never automated):
#   SWITCHOVER/FAILOVER, protection-mode change, ENABLE FAST_START FAILOVER,
#   REMOVE CONFIGURATION/DATABASE.
#
# AUTH: dgmgrl connects with OS / wallet auth only ("dgmgrl /@<wallet_alias>").
# NEVER put sys/password@db on the command line. -ConnectAlias default dba_ai_conn.
#
# Usage:
#   .\dg_broker_config.ps1 show
#   .\dg_broker_config.ps1 set -Property LogXptMode -Value ASYNC -Member STBY_DB [--execute]
#   .\dg_broker_config.ps1 enable [-Member STBY_DB] [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Property,
    [string]$Value,
    [string]$Member,
    [string]$ConnectAlias = 'dba_ai_conn',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'data-guard'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$DgmgrlBin = if ($env:ODB_DGMGRL_BIN) { $env:ODB_DGMGRL_BIN } else { 'dgmgrl' }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('show','set','enable')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected show|set|enable).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# Reject any unknown remaining argument (parity with the .sh unknown-argument guard).
foreach ($a in $Rest) {
    if ($a -ne '--execute' -and $a -ne '--dry-run') {
        [Console]::Error.WriteLine("ERROR: unknown argument '$a'")
        Show-Usage
        exit $script:EX_USAGE
    }
}

# Guard: connect alias must be a wallet alias, never user/pass.
if ($ConnectAlias -match '.+/.+@' -or $ConnectAlias -match '(?i)password=') {
    [Console]::Error.WriteLine("ERROR: -ConnectAlias must be a wallet TNS alias, never user/pass.")
    Write-LogEvent -Skill $Skill -Task "broker-$Subcommand" -Tier T2 -DryRun $true -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext alias rejected'
    exit $script:EX_SECRET
}

# dgmgrl helper: run commands via the wallet connection "/@alias". Output redacted.
function Invoke-Dgmgrl {
    param([string]$Commands)
    $out = $Commands | & $DgmgrlBin -silent "/@$ConnectAlias" 2>&1
    $script:DgRc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact
}

function Assert-Dgmgrl {
    param([string]$Tier = 'T2')
    if (-not (Get-Command $DgmgrlBin -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine("ERROR: dgmgrl binary '$DgmgrlBin' not found on PATH.")
        Write-LogEvent -Skill $Skill -Task "broker-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'dgmgrl not found'
        exit $script:EX_CONNECT
    }
}

# ============================ SHOW (T1) ====================================
if ($Subcommand -eq 'show') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'dgmgrl SHOW CONFIGURATION (read-only)'
    Assert-Dgmgrl -Tier $Tier
    Invoke-Dgmgrl -Commands "SHOW CONFIGURATION VERBOSE;`nSHOW CONFIGURATION LAG;"
    if ($script:DgRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task 'broker-show' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'dgmgrl show failed'
        exit $script:EX_CONNECT
    }
    Write-LogEvent -Skill $Skill -Task 'broker-show' -Tier $Tier -DryRun $false -Outcome ok -Msg 'broker configuration reported'
    exit $script:EX_OK
}

# ============================ SET / ENABLE (T2) ============================
$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Assert-Dgmgrl -Tier $Tier

if ($Subcommand -eq 'set') {
    $Task = 'broker-set'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'set broker property ; --dry-run default ; --execute to act'

    if (-not $Property -or -not $Value -or -not $Member) {
        [Console]::Error.WriteLine("ERROR: set requires -Property, -Value and -Member.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing set args'
        exit $script:EX_USAGE
    }
    if ($Property -match '(?i)^FastStartFailover' -or $Property -match '(?i)Protection') {
        [Console]::Error.WriteLine("ERROR: '$Property' alters failover/protection posture - that is a TIER-3 change.")
        [Console]::Error.WriteLine("       Use references/runbooks.md (#fsfo-enable / #protection-mode-change).")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_APPROVAL; prop = $Property } -Msg 'T3 property routed to runbook'
        exit $script:EX_APPROVAL
    }
    if ($Property -notmatch '^[A-Za-z][A-Za-z0-9_]{0,63}$') {
        [Console]::Error.WriteLine("ERROR: -Property '$Property' is not a valid broker property name.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad property name'
        exit $script:EX_USAGE
    }
    if ($Member -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,29}$') {
        [Console]::Error.WriteLine("ERROR: -Member '$Member' is not a valid db_unique_name.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad member name'
        exit $script:EX_USAGE
    }
    # The value is interpolated into a single-quoted dgmgrl literal. Reject any
    # quote / newline / CR / semicolon so an operator cannot break out of the
    # literal and inject extra dgmgrl commands (e.g. ENABLE FAST_START FAILOVER
    # or a protection-mode change) - that would circumvent the T3 PROP refusal
    # above. Constrain to a conservative allowlist of broker-value characters.
    if ($Value -match "['`"`r`n;]" -or $Value -match '[\x00-\x1f]' -or $Value -notmatch '^[A-Za-z0-9_.:+()=, /-]+$') {
        [Console]::Error.WriteLine("ERROR: -Value contains characters that are not allowed in a broker property value.")
        [Console]::Error.WriteLine("       (no quotes, newlines, carriage returns, semicolons, or other control characters)")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE; prop = $Property } -Msg 'unsafe property value rejected'
        exit $script:EX_USAGE
    }

    # Idempotency: read current value first.
    $cur = $null
    $showOut = (Invoke-Dgmgrl -Commands "SHOW DATABASE '$Member' '$Property';" | Out-String)
    $m = [regex]::Match($showOut, "$([regex]::Escape($Property))\s*=\s*'?([^'\r\n]*)'?")
    if ($m.Success) { $cur = $m.Groups[1].Value.Trim() }
    if ($cur -eq $Value) {
        [Console]::Error.WriteLine("[noop] $Member.$Property already = '$Value'.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ member = $Member; prop = $Property } -Msg 'property already at desired value'
        exit $script:EX_OK
    }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run via dgmgrl /@$ConnectAlias -----")
        [Console]::Error.WriteLine("EDIT DATABASE '$Member' SET PROPERTY $Property = '$Value';")
        $shown = if ($cur) { $cur } else { '<unread>' }
        [Console]::Error.WriteLine("(current value: '$shown'  ->  desired: '$Value')")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ member = $Member; prop = $Property } -Msg 'dry-run preview; --execute to set property'
        exit $script:EX_OK
    }

    Invoke-Dgmgrl -Commands "EDIT DATABASE '$Member' SET PROPERTY $Property = '$Value';"
    if ($script:DgRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; member = $Member; prop = $Property } -Msg 'EDIT DATABASE SET PROPERTY failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Member.$Property = $Value" -ScriptBlock {
        $out = (Invoke-Dgmgrl -Commands "SHOW DATABASE '$Member' '$Property';" | Out-String)
        if ($out -notmatch "=\s*'?$([regex]::Escape($Value))'?") { throw 'property not at desired value after set' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ member = $Member; prop = $Property } -Msg 'broker property set'
    exit $script:EX_OK
}

if ($Subcommand -eq 'enable') {
    $Task = 'broker-enable'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ENABLE broker configuration/member ; --dry-run default ; --execute to act'

    if ($Member -and $Member -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,29}$') {
        [Console]::Error.WriteLine("ERROR: -Member '$Member' is not a valid db_unique_name.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad member name'
        exit $script:EX_USAGE
    }

    $enableCmd = if ($Member) { "ENABLE DATABASE '$Member';" } else { "ENABLE CONFIGURATION;" }

    $status = (Invoke-Dgmgrl -Commands "SHOW CONFIGURATION;" | Out-String)
    if ($status -match '(?i)Configuration Status:\s*SUCCESS' -and -not $Member) {
        [Console]::Error.WriteLine('[noop] configuration already enabled (status SUCCESS).')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'configuration already enabled'
        exit $script:EX_OK
    }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] would run via dgmgrl /@$ConnectAlias -----")
        [Console]::Error.WriteLine($enableCmd)
        $mem = if ($Member) { $Member } else { 'ALL' }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ member = $mem } -Msg 'dry-run preview; --execute to enable'
        exit $script:EX_OK
    }

    Invoke-Dgmgrl -Commands $enableCmd
    if ($script:DgRc -ne 0) {
        $mem = if ($Member) { $Member } else { 'ALL' }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; member = $mem } -Msg 'ENABLE failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'configuration status SUCCESS' -ScriptBlock {
        $out = (Invoke-Dgmgrl -Commands "SHOW CONFIGURATION;" | Out-String)
        if ($out -notmatch '(?i)Configuration Status:\s*SUCCESS') { throw 'configuration not SUCCESS after enable' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    $mem = if ($Member) { $Member } else { 'ALL' }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ member = $mem } -Msg 'broker configuration enabled'
    exit $script:EX_OK
}
