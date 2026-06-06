# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Database link management for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to dblink.sh. In-DB via SQLcl MCP-saved dba_ai_conn. mechanism: sqlcl-mcp.
#
# Subcommands:
#   list                          (T1) list visible database links. Read-only.
#   create -Name NAME -Tns ALIAS [-Public] [-Mode CONNECTED|CURRENT|NAMED] [-User U]
#                                 (T2) create a link. Idempotent: existing name -> no-op.
#   drop   -Name NAME [-Public]   (T2) drop a link. Idempotent: missing -> no-op.
#
# *** AUTOMATION IS PARTIAL BY DESIGN ***
#   Automates CONNECTED-user / CURRENT_USER links, and NAMED (fixed-user) links ONLY
#   when the remote password lives in the Oracle Wallet keyed to the -Tns alias.
#   NEVER accepts a remote password on argv/env/file. A NAMED link needing an inline
#   IDENTIFIED BY <pwd> is a T3 action -> references/runbooks.md#dblink-fixed-user-password.
#
# Secrets: wallet only. No SYSDBA, no plaintext.
#
# Usage:
#   .\dblink.ps1 list
#   .\dblink.ps1 create -Name SALES_RPT_LINK -Tns SALESDB -Mode CONNECTED --execute
#   .\dblink.ps1 create -Name SALES_RPT_LINK -Tns SALESDB -Mode NAMED -User RPT_READER --execute
#   .\dblink.ps1 drop   -Name SALES_RPT_LINK [-Public] --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [string]$Tns,
    [switch]$Public,
    [ValidateSet('CONNECTED','CURRENT','NAMED')][string]$Mode = 'CONNECTED',
    [string]$User,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 27 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) { Show-Usage; if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK } }
if ($Subcommand -notin @('list','create','drop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected list|create|drop).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# Reject plaintext creds in any field (wallet only).
foreach ($f in @($Tns, $User)) {
    if ($f -and ($f -match '.+/.+@' -or $f -match '(?i)password=' -or $f -match '(?i)identified by ')) {
        [Console]::Error.WriteLine('ERROR: credential-looking value rejected; remote secrets come from the wallet.')
        Write-LogEvent -Skill $Skill -Task "dblink-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext credential rejected'
        exit $script:EX_SECRET
    }
}

function Test-LinkName {
    param([string]$Tier)
    if (-not $Name) {
        [Console]::Error.WriteLine('ERROR: -Name is required.')
        Write-LogEvent -Skill $Skill -Task "dblink-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
        exit $script:EX_USAGE
    }
    if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid link identifier.")
        Write-LogEvent -Skill $Skill -Task "dblink-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid link name'
        exit $script:EX_USAGE
    }
}

$PubFlag = if ($Public) { 'Y' } else { 'N' }

# ============================ LIST (T1) ====================================
if ($Subcommand -eq 'list') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'list database links (read-only)'
    $sql = @"
COLUMN owner FORMAT A20
COLUMN db_link FORMAT A30
COLUMN username FORMAT A20
COLUMN host FORMAT A40
SELECT owner, db_link, username, host, created FROM dba_db_links ORDER BY owner, db_link;
"@
    $rc = @(Connect-Db -Skill $Skill -Task 'dblink-list' -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'dblink-list' -Tier $Tier -DryRun $false -Outcome ok -Msg 'database links listed'
    exit $script:EX_OK
}

# ============================ CREATE / DROP (T2) ===========================
$Tier = 'T2'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-LinkName -Tier $Tier

if ($Subcommand -eq 'create') {
    $Task = 'dblink-create'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'create database link ; --dry-run default ; --execute to act'
    if (-not $Tns) {
        [Console]::Error.WriteLine('ERROR: -Tns (USING alias / EZConnect) is required for create.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Tns'
        exit $script:EX_USAGE
    }
    if ($Mode -eq 'NAMED' -and -not $User) {
        [Console]::Error.WriteLine('ERROR: -Mode NAMED requires -User (remote password resolved from wallet via -Tns alias).')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'NAMED without -User'
        exit $script:EX_USAGE
    }
    if ($Mode -eq 'NAMED') {
        [Console]::Error.WriteLine("NOTE: NAMED link '$Name' will use the wallet credential stored against TNS alias")
        [Console]::Error.WriteLine("      '$Tns' for remote user '$User'. No IDENTIFIED BY is emitted. If the")
        [Console]::Error.WriteLine('      remote schema requires an inline password, STOP and use the T3 runbook')
        [Console]::Error.WriteLine('      (references/runbooks.md#dblink-fixed-user-password).')
    }

    if ($script:ODB_DRY_RUN) {
        $pubkw = if ($Public) { 'PUBLIC ' } else { '' }
        switch ($Mode) {
            'CURRENT' { $cc = ' CONNECT TO CURRENT_USER' }
            'NAMED'   { $cc = " CONNECT TO $User /* password from wallet via $Tns */" }
            default   { $cc = '' }
        }
        [Console]::Error.WriteLine("----- [dry-run] would run: CREATE ${pubkw}DATABASE LINK $Name$cc USING '$Tns' -----")
        [Console]::Error.WriteLine('(idempotent: if a link of this name+scope exists, the action is a no-op)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; mode = $Mode; public = $PubFlag } -Msg 'dry-run preview; --execute to create link'
        exit $script:EX_OK
    }

    $sql = @"
DEFINE DBL_NAME=$Name
DEFINE DBL_PUBLIC=$PubFlag
DEFINE DBL_USER=$User
DEFINE DBL_TNS=$Tns
DEFINE DBL_MODE=$Mode
@$SqlDir/dblink_create.sql
"@
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'create link failed'
        exit $script:EX_GENERAL
    }
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "link $Name exists" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT db_link FROM dba_db_links WHERE db_link=UPPER('$Name');" | Out-String)
        if ($out -notmatch [regex]::Escape($Name)) { throw 'link not present after create' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; mode = $Mode; public = $PubFlag } -Msg 'database link ensured'
    exit $script:EX_OK
}

if ($Subcommand -eq 'drop') {
    $Task = 'dblink-drop'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'drop database link ; --dry-run default ; --execute to act'
    if ($script:ODB_DRY_RUN) {
        $pubkw = if ($Public) { 'PUBLIC ' } else { '' }
        [Console]::Error.WriteLine("----- [dry-run] would run: DROP ${pubkw}DATABASE LINK $Name -----")
        [Console]::Error.WriteLine('(idempotent: if it does not exist, the action is a no-op)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; public = $PubFlag } -Msg 'dry-run preview; --execute to drop link'
        exit $script:EX_OK
    }
    $sql = @"
DEFINE DBL_NAME=$Name
DEFINE DBL_PUBLIC=$PubFlag
@$SqlDir/dblink_drop.sql
"@
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'drop link failed'
        exit $script:EX_GENERAL
    }
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "link $Name removed" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_db_links WHERE db_link=UPPER('$Name');" | Out-String)
        if ($out -notmatch '(^|\s)0(\s|$)') { throw 'link still present after drop' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; public = $PubFlag } -Msg 'database link dropped'
    exit $script:EX_OK
}
