# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; backout=T2 (--dry-run default ; --execute to act)
#
# Flashback Transaction = back out one (or a dependent chain of) COMMITTED transaction(s) by
# generating and applying compensating DML (DBMS_FLASHBACK.TRANSACTION_BACKOUT), WITHOUT
# rewinding the whole database. Behaviour-equivalent to flashback_transaction.sh. Because each
# call is its own SQLcl session, the default (no -Commit) runs the backout, prints the report,
# then ROLLS IT BACK — a true what-if that persists nothing. -Commit COMMITS it in the same
# session. T2: --dry-run default, --execute to run the preview, --execute -Commit to persist.
#
# Subcommands:
#   report -Xid XID                          (T1) FLASHBACK_TRANSACTION_QUERY preview: what the
#                                            txn did + UNDO_SQL + supplemental-logging status.
#   backout -Xid XID                         (T2) TRANSACTION_BACKOUT. Default NOCASCADE.
#           [-Option NOCASCADE|CASCADE|       Without -Commit the backout is ROLLED BACK after a
#                    NOCASCADE_FORCE|NONCONFLICT_ONLY]  preview; add -Commit to persist it.
#           [-Commit] [--execute]
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. REQUIRES minimal supplemental logging ON + FLASHBACK /
# SELECT ANY TRANSACTION / EXECUTE ON DBMS_FLASHBACK granted to dba_ai_conn.
#
# Usage:
#   .\flashback_transaction.ps1 report  -Xid 0A000C00B8030000
#   .\flashback_transaction.ps1 backout -Xid 0A000C00B8030000 [-Option NOCASCADE] [-Commit] --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Xid,
    [string]$Option = 'NOCASCADE',
    [switch]$Commit,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'flashback'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 25 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('report','backout')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected report|backout).")
    Show-Usage; exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Xid { param([string]$v) return ($v -match '^[0-9A-Fa-f]{8,32}$') }

if (-not $Xid -or -not (Test-Xid $Xid)) {
    [Console]::Error.WriteLine('ERROR: -Xid is required and must be a hex transaction id (e.g. 0A000C00B8030000).')
    Write-LogEvent -Skill $Skill -Task "fb-txn-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Xid'
    exit $script:EX_USAGE
}
if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task "fb-txn-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# ============================ REPORT (T1) ==================================
if ($Subcommand -eq 'report') {
    $Tier = 'T1'; $Task = 'fb-txn-report'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'preview transaction + UNDO_SQL before backout (read-only)'
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE FB_XID=$Xid`n@$SqlDir/flashback_transaction_report.sql")[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ xid = $Xid } -Msg 'transaction report produced'
    exit $script:EX_OK
}

# ============================ BACKOUT (T2) =================================
$Tier = 'T2'; $Task = 'fb-txn'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'TRANSACTION_BACKOUT ; --dry-run default ; --execute to act'

if ($Option -notin @('NOCASCADE','CASCADE','NOCASCADE_FORCE','NONCONFLICT_ONLY')) {
    [Console]::Error.WriteLine('ERROR: -Option must be NOCASCADE|CASCADE|NOCASCADE_FORCE|NONCONFLICT_ONLY.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Option'
    exit $script:EX_USAGE
}

$DoCommit = if ($Commit) { 'yes' } else { 'no' }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run: DBMS_FLASHBACK.TRANSACTION_BACKOUT(xid=$Xid, option=$Option) -----")
    [Console]::Error.WriteLine("    commit-after-backout=$DoCommit (default no => generate, report, then ROLLBACK; nothing persisted)")
    [Console]::Error.WriteLine("TIP: run 'flashback_transaction.ps1 report -Xid $Xid' first to review the UNDO_SQL.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ xid = $Xid; option = $Option } -Msg 'dry-run preview; --execute to back out transaction'
    exit $script:EX_OK
}

# Precheck: minimal supplemental logging must be ON.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'minimal supplemental logging enabled' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT supplemental_log_data_min FROM v`$database;" | Out-String)
    if ($out -notmatch '(?i)(YES|IMPLICIT)') { throw 'minimal supplemental logging is OFF' }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('HINT: enable deliberately, then retry: ALTER DATABASE ADD SUPPLEMENTAL LOG DATA;')
    [Console]::Error.WriteLine('      ALTER DATABASE ADD SUPPLEMENTAL LOG DATA (PRIMARY KEY) COLUMNS;')
    [Console]::Error.WriteLine('      See references/runbooks.md (supplemental-logging note).')
    exit $rc
}

$defines = @"
DEFINE FB_XID=$Xid
DEFINE FB_OPT=$Option
DEFINE FB_COMMIT=$DoCommit
@$SqlDir/flashback_transaction_backout.sql
"@
$actionOut = @(Connect-Db -Skill $Skill -Task $Task -Sql $defines)
$actionRc  = $actionOut[-1]
($actionOut | Select-Object -SkipLast 1) | ForEach-Object { Write-Output $_ }
if ($actionRc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; xid = $Xid; option = $Option } -Msg 'transaction backout failed'
    exit $script:EX_GENERAL
}

# Idempotent NOOP path: nothing to back out (ORA-55504/55505). The SQL prints a NOOP marker
# and records no DBA_FLASHBACK_TXN_STATE row, so SKIP the row postcheck and exit 0 noop.
if (($actionOut | Out-String) -match 'NOOP:') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ xid = $Xid; option = $Option } -Msg 'nothing to back out (already reversed / no effect)'
    exit $script:EX_OK
}

# Postcheck only applies when we PERSISTED the backout (-Commit). In the default preview path
# the SQL rolls the backout back, so the DBA_FLASHBACK_TXN_STATE row is gone by design and
# there is nothing durable to verify in a separate session.
if ($DoCommit -eq 'yes') {
    # Require COUNT >= 1 — a plain [0-9]+ also matches 0, a false positive. A committed
    # (non-noop) backout always leaves a DBA_FLASHBACK_TXN_STATE row.
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "backout state recorded for $Xid" -ScriptBlock {
        $q = "SELECT COUNT(*) c FROM dba_flashback_txn_state WHERE xid=HEXTORAW('$Xid') OR dependent_xid=HEXTORAW('$Xid');"
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
        if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'no backout state row found' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ xid = $Xid; option = $Option; committed = 'yes' } -Msg 'transaction backed out and COMMITTED (persisted)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ xid = $Xid; option = $Option; committed = 'no' } -Msg 'backout generated and ROLLED BACK (preview; nothing persisted) - re-run with -Commit to apply'
}
exit $script:EX_OK
