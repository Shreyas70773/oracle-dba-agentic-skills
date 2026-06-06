# TIER: T2 | REVERSIBLE | enable/disable Advanced Row (OLTP) compression on ONE table ; --dry-run default ; --execute to act
#
# Basic / OLTP (Advanced Row) compression implementation (L2). Behaviour-equivalent
# to oltp_compression.sh. Sets the segment compression attribute and (optionally)
# ONLINE MOVE-rebuilds existing rows. Reversible: disable does NOCOMPRESS (+ optional
# re-expand MOVE).
#
# In-DB DDL runs through the SQLcl saved connection dba_ai_conn (wallet-backed). No
# SYSDBA, no plaintext credentials. Advanced Row compression requires the Advanced
# Compression Option license on BOTH 19c and 23ai.
#
# Subcommands:
#   enable  -Owner O -Table T [-Online yes|no]
#   disable -Owner O -Table T [-Online yes|no]
#
# Idempotent: enable on an already-Advanced table -> no-op; disable on an already
# NOCOMPRESS table -> no-op.
#
# Usage:
#   .\oltp_compression.ps1 enable  -Owner HR -Table ORDERS -Online yes [--execute]
#   .\oltp_compression.ps1 disable -Owner HR -Table ORDERS -Online yes [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Table,
    [ValidateSet('yes', 'no', 'YES', 'NO')][string]$Online = 'yes',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'advanced-features'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('enable', 'disable')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected enable|disable).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'
$Task = "oltp-compress-$Subcommand"

function Test-Ident {
    param([string]$Label, [string]$Value)
    if (-not $Value) {
        [Console]::Error.WriteLine("ERROR: -$Label is required.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "missing -$Label"
        exit $script:EX_USAGE
    }
    if ($Value -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: -$Label '$Value' is not a valid Oracle identifier.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "invalid identifier -$Label"
        exit $script:EX_USAGE
    }
}

$OnlineUc = $Online.ToUpper()

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-Ident -Label 'Owner' -Value $Owner
Test-Ident -Label 'Table' -Value $Table

$OwnerUc = $Owner.ToUpper()
$TableUc = $Table.ToUpper()

if ($Subcommand -eq 'enable') {
    $SqlFile = Join-Path $SqlDir 'oltp_compress_enable.sql'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'enable OLTP/Advanced-Row compression ; --dry-run default ; --execute to act'
} else {
    $SqlFile = Join-Path $SqlDir 'oltp_compress_disable.sql'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'disable OLTP/Advanced-Row compression (rollback) ; --dry-run default ; --execute to act'
}

if ($script:ODB_DRY_RUN) {
    if ($Subcommand -eq 'enable') {
        [Console]::Error.WriteLine("----- [dry-run] would run on `"$OwnerUc`".`"$TableUc`": ALTER TABLE ... ROW STORE COMPRESS ADVANCED (online_move=$OnlineUc) -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would run on `"$OwnerUc`".`"$TableUc`": ALTER TABLE ... NOCOMPRESS (online_move=$OnlineUc) -----")
    }
    [Console]::Error.WriteLine('(idempotent: if the table is already in the requested state, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ owner = $OwnerUc; table = $TableUc; online = $OnlineUc } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# Precheck: table exists.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "table $OwnerUc.$TableUc exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) FROM dba_tables WHERE owner='$OwnerUc' AND table_name='$TableUc';" | Out-String)
    if ($out -notmatch '(^|\s)1(\s|$)') { throw 'table not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

# Action: run the idempotent DDL SQL.
$sql = "DEFINE TGT_OWNER=$OwnerUc`nDEFINE TGT_TABLE=$TableUc`nDEFINE ONLINE_MOVE=$OnlineUc`n@$SqlFile"
$rc  = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; owner = $OwnerUc; table = $TableUc } -Msg "$Subcommand compression failed"
    exit $script:EX_GENERAL
}

# Postcheck: compression state matches intent.
if ($Subcommand -eq 'enable') {
    $expect = 'ENABLED'; $desc = "$OwnerUc.$TableUc compression ENABLED"
} else {
    $expect = 'DISABLED'; $desc = "$OwnerUc.$TableUc compression DISABLED"
}
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description $desc -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT compression FROM dba_tables WHERE owner='$OwnerUc' AND table_name='$TableUc';" | Out-String)
    if ($out -notmatch $expect) { throw "compression not $expect after $Subcommand" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $OwnerUc; table = $TableUc; online = $OnlineUc } -Msg "OLTP compression $Subcommand ensured"
exit $script:EX_OK
