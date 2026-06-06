# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 ; add/rebalance=T2 (--dry-run default ; --execute)
#                                   ; drop=T3 -> NEVER self-executes (runbook only)
#
# asm_disk_manage.ps1 - ASM disk add / drop / rebalance for a diskgroup.
# Behaviour-equivalent to asm_disk_manage.sh. HOST operation: ASM admin runs via the
# ASM instance (sqlplus "/ as sysasm") on the host — it CANNOT go through the SQLcl
# MCP server (host-restrict). Mechanism = script. (A future guarded "oracle-dba-ops"
# MCP would front this host task.)
#
# Subcommands:
#   status     (T1) diskgroup/disk/rebalance report. Read-only.
#   add        (T2) ADD DISK <path...> then implicit rebalance. Idempotent on members.
#   rebalance  (T2) ALTER DISKGROUP <dg> REBALANCE POWER <n> [WAIT]. Reversible.
#   drop       (T3) DESTRUCTIVE/STRUCTURAL -> NOT IMPLEMENTED BY DESIGN. Prints the
#                   runbook pointer and exits EX_APPROVAL. Use runbooks.md#asm-disk-drop.
#
# Args: -Dg NAME ; -Disk PATH (repeatable via multiple -Disk or comma list) ;
#       -Power N (0..1024, default 1) ; -Wait ; -Token TICKET ; --execute|--dry-run
# Secrets: OS/sysasm auth only; wallet for cataloged creds. No plaintext.
# Stable across Oracle 19c & 23ai EE (Grid Infrastructure ASM).

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Dg,
    [string[]]$Disk = @(),
    [int]$Power = 1,
    [switch]$Wait,
    [string]$Token,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill   = 'storage'
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$Runbook = (Join-Path $PSScriptRoot '../references/runbooks.md') + '#asm-disk-drop'

$SqlplusBin = if ($env:ODB_SQLPLUS_BIN) { $env:ODB_SQLPLUS_BIN } else { 'sqlplus' }
$AsmConnect = if ($env:ODB_ASM_CONNECT) { $env:ODB_ASM_CONNECT } else { '/ as sysasm' }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 27 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('status','add','rebalance','drop')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected status|add|rebalance|drop).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$WaitClause = if ($Wait) { 'WAIT' } else { '' }

function Test-Dg {
    param([string]$Tier)
    if (-not $Dg) {
        [Console]::Error.WriteLine('ERROR: -Dg is required.')
        Write-LogEvent -Skill $Skill -Task "asm-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Dg'
        exit $script:EX_USAGE
    }
    if ($Dg -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,29}$') {
        [Console]::Error.WriteLine("ERROR: -Dg '$Dg' is not a valid ASM diskgroup name.")
        Write-LogEvent -Skill $Skill -Task "asm-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid diskgroup name'
        exit $script:EX_USAGE
    }
}

# Run SQL against the ASM instance via sqlplus AS SYSASM (OS auth). Returns @(output, rc).
function Invoke-AsmSqlplus {
    param([string]$Body)
    if (-not (Get-Command $SqlplusBin -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task "asm-$Subcommand" -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "sqlplus '$SqlplusBin' not found"
        return @('', $script:EX_CONNECT)
    }
    $hdr = "SET HEADING ON FEEDBACK OFF PAGESIZE 200 LINESIZE 200`nWHENEVER SQLERROR EXIT FAILURE`n"
    $sqlInput = "$hdr$Body`nEXIT`n"
    $out = $sqlInput | & $SqlplusBin -S $AsmConnect 2>&1
    $rc  = $LASTEXITCODE
    $red = ($out | Out-String) | Invoke-OdbRedact
    return @($red, $rc)
}

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'ASM diskgroup/disk/rebalance status (read-only)'
    $res = Invoke-AsmSqlplus -Body "@$SqlDir/asm_status.sql"
    Write-Output $res[0]
    if ($res[1] -ne 0) {
        Write-LogEvent -Skill $Skill -Task 'asm-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'ASM status query failed'
        exit $script:EX_CONNECT
    }
    Write-LogEvent -Skill $Skill -Task 'asm-status' -Tier $Tier -DryRun $false -Outcome ok -Msg 'ASM status reported'
    exit $script:EX_OK
}

# ============================ DROP (T3) — runbook only =====================
if ($Subcommand -eq 'drop') {
    $Task = 'asm-drop'; $Tier = 'T3'
    Write-Banner -Tier $Tier -Class 'DESTRUCTIVE' -Note 'ASM DROP DISK is structural/destructive ; runbook-only ; never self-executes'
    Test-Dg -Tier $Tier
    [Console]::Error.WriteLine('********************************************************************************')
    [Console]::Error.WriteLine('ASM DROP DISK is a TIER-3 structural operation. Dropping a disk forces ASM to')
    [Console]::Error.WriteLine('rebalance its contents onto remaining disks and can REDUCE redundancy/usable')
    [Console]::Error.WriteLine('space until rebalance completes. It NEVER self-executes here.')
    [Console]::Error.WriteLine('Follow references/runbooks.md#asm-disk-drop with an approval token.')
    [Console]::Error.WriteLine('********************************************************************************')
    $rc = Require-ApprovalToken -Skill $Skill -Task $Task -RunbookPath $Runbook -Token $Token
    if ($rc -ne $script:EX_OK) { exit $script:EX_APPROVAL }
    [Console]::Error.WriteLine('Approval token accepted, but ASM disk drop must be performed by the operator')
    [Console]::Error.WriteLine('using the exact commands in the runbook. This wrapper will not execute the drop.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked -Extra @{ code = $script:EX_APPROVAL; dg = $Dg } -Msg "drop is runbook-only; see $Runbook"
    exit $script:EX_APPROVAL
}

# ============================ ADD / REBALANCE (T2) =========================
$Tier = 'T2'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Test-Dg -Tier $Tier

if ($Power -lt 0 -or $Power -gt 1024) {
    [Console]::Error.WriteLine('ERROR: -Power must be an integer 0..1024.')
    Write-LogEvent -Skill $Skill -Task "asm-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Power'
    exit $script:EX_USAGE
}

if ($Subcommand -eq 'add') {
    $Task = 'asm-add'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'ADD DISK to diskgroup ; --dry-run default ; --execute to act'
    if ($Disk.Count -eq 0) {
        [Console]::Error.WriteLine('ERROR: at least one -Disk PATH is required for add.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'no -Disk paths'
        exit $script:EX_USAGE
    }
    try { Assert-NoPlaintextSecret -Args $Disk }
    catch {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in disk path'
        exit $script:EX_SECRET
    }
    $diskClause = ($Disk | ForEach-Object { "'$_'" }) -join ','
    $addDdl = "ALTER DISKGROUP $Dg ADD DISK $diskClause REBALANCE POWER $Power $WaitClause;"

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('----- [dry-run] would run on ASM instance (AS SYSASM): -----')
        [Console]::Error.WriteLine("  $addDdl")
        [Console]::Error.WriteLine("  (idempotent: a path already a member of $Dg is skipped)")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ dg = $Dg; disks = $Disk.Count; power = $Power } -Msg 'dry-run preview; --execute to add'
        exit $script:EX_OK
    }

    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Dg mounted" -ScriptBlock {
        $r = Invoke-AsmSqlplus -Body "SELECT state FROM v`$asm_diskgroup WHERE name=UPPER('$Dg');"
        if ($r[0] -notmatch '(?i)MOUNTED') { throw 'diskgroup not mounted' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    $res = Invoke-AsmSqlplus -Body $addDdl
    Write-Output $res[0]
    if ($res[1] -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; dg = $Dg } -Msg 'ADD DISK failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "all disks added to $Dg" -ScriptBlock {
        foreach ($d in $Disk) {
            $r = Invoke-AsmSqlplus -Body "SELECT COUNT(*) c FROM v`$asm_disk dk JOIN v`$asm_diskgroup g ON g.group_number=dk.group_number WHERE g.name=UPPER('$Dg') AND dk.path='$d';"
            if ($r[0] -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw "disk $d not a member after add" }
        }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'asm_disks_added' -Value "$($Disk.Count)"
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ dg = $Dg; disks = $Disk.Count; power = $Power } -Msg 'disks added; rebalance initiated'
    exit $script:EX_OK
}

if ($Subcommand -eq 'rebalance') {
    $Task = 'asm-rebalance'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'REBALANCE diskgroup ; --dry-run default ; --execute to act'
    $rebalDdl = "ALTER DISKGROUP $Dg REBALANCE POWER $Power $WaitClause;"

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('----- [dry-run] would run on ASM instance (AS SYSASM): -----')
        [Console]::Error.WriteLine("  $rebalDdl")
        [Console]::Error.WriteLine('  (POWER 0 halts an in-flight rebalance; reversible — re-issue with a new power)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ dg = $Dg; power = $Power } -Msg 'dry-run preview; --execute to rebalance'
        exit $script:EX_OK
    }

    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Dg mounted" -ScriptBlock {
        $r = Invoke-AsmSqlplus -Body "SELECT state FROM v`$asm_diskgroup WHERE name=UPPER('$Dg');"
        if ($r[0] -notmatch '(?i)MOUNTED') { throw 'diskgroup not mounted' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    $res = Invoke-AsmSqlplus -Body $rebalDdl
    Write-Output $res[0]
    if ($res[1] -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; dg = $Dg } -Msg 'REBALANCE failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Dg mounted after rebalance request" -ScriptBlock {
        $r = Invoke-AsmSqlplus -Body "SELECT state FROM v`$asm_diskgroup WHERE name=UPPER('$Dg');"
        if ($r[0] -notmatch '(?i)MOUNTED') { throw 'diskgroup not mounted after rebalance' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'asm_rebalance_power' -Value "$Power"
    $wlog = if ($WaitClause) { 'yes' } else { 'no' }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ dg = $Dg; power = $Power; wait = $wlog } -Msg 'rebalance issued'
    exit $script:EX_OK
}
