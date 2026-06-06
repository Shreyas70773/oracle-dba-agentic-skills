# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; create=T2 (--dry-run default ; --execute to act)
#
# ASM disk group creation & status for Oracle 19c & 23ai Grid Infrastructure, EE.
# Behaviour-equivalent to asm_diskgroup.sh. HOST/OS operation: ASM DDL runs on the
# local +ASM instance AS SYSASM via `sqlplus -S / as sysasm` (OS/grid-group auth ONLY,
# never plaintext creds). mechanism: script. NOT through SQLcl MCP / dba_ai_conn.
# $env:ORACLE_SID must be the +ASM instance and $env:ORACLE_HOME the Grid home.
#
# *** AUTOMATION IS PARTIAL BY DESIGN ***
#   CREATE DISKGROUP automated (idempotent). ADD/DROP DISK, rebalance-power,
#   MOUNT/DISMOUNT, DROP DISKGROUP are T3 -> references/runbooks.md#asm-dg-manage.
#
# Idempotent: a mounted disk group of the same name -> no-op. Reversible (drop = T3 runbook).
#
# Usage:
#   .\asm_diskgroup.ps1 status
#   .\asm_diskgroup.ps1 create -Name DATA -Redundancy EXTERNAL -Disks "ORCL:DISK1,ORCL:DISK2" `
#       [-AuSize 4] [-CompatAsm 19.0.0.0] [-CompatRdbms 19.0.0.0] --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [ValidateSet('EXTERNAL','NORMAL','HIGH','FLEX','EXTENDED')][string]$Redundancy = 'EXTERNAL',
    [string]$Disks,
    [ValidateSet('1','2','4','8','16','32','64')][string]$AuSize = '4',
    [string]$CompatAsm = '19.0.0.0',
    [string]$CompatRdbms = '19.0.0.0',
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 | ForEach-Object { $_ -replace '^#\s?','' }
}

# Run SQL on the local +ASM instance AS SYSASM (OS auth only, no creds).
function Invoke-AsmSqlplus {
    param([string]$SqlText)
    if (-not (Get-Command sqlplus -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: sqlplus not found on PATH (Grid Infrastructure ORACLE_HOME\bin not in PATH?).')
        return @{ rc = $script:EX_CONNECT; out = '' }
    }
    $input = "$SqlText`nEXIT`n"
    $out = $input | & sqlplus -S -L / as sysasm 2>&1
    $rc = $LASTEXITCODE
    $red = ($out | Out-String) | Invoke-OdbRedact
    $red | ForEach-Object { [Console]::Error.WriteLine($_) }
    return @{ rc = $rc; out = ($red | Out-String) }
}

if ($Help -or -not $Subcommand) { Show-Usage; if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK } }
if ($Subcommand -notin @('status','create')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected status|create).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# ============================ STATUS (T1) ==================================
if ($Subcommand -eq 'status') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'ASM disk group/disk status (read-only, AS SYSASM)'
    $r = Invoke-AsmSqlplus -SqlText "@$SqlDir/asm_status.sql"
    if ($r.rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task 'asm-status' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'could not query +ASM (check ORACLE_SID=+ASM, SYSASM OS group)'
        exit $script:EX_CONNECT
    }
    Write-LogEvent -Skill $Skill -Task 'asm-status' -Tier $Tier -DryRun $false -Outcome ok -Msg 'ASM status reported'
    exit $script:EX_OK
}

# ============================ CREATE (T2) ==================================
$Tier = 'T2'; $Task = 'asm-dg-create'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Name) { $Name = $Name.ToUpper() }
if (-not $Name -or $Name -notmatch '^[A-Za-z][A-Za-z0-9_]{0,29}$') {
    [Console]::Error.WriteLine('ERROR: -Name is required and must be a valid ASM disk group name.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid/missing -Name'
    exit $script:EX_USAGE
}
if (-not $Disks) {
    [Console]::Error.WriteLine('ERROR: -Disks is required (comma-separated ASM disk paths/discovery strings).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Disks'
    exit $script:EX_USAGE
}
if ($Disks -match "'" -or $Disks -match '.+/.+@') {
    [Console]::Error.WriteLine('ERROR: -Disks must not contain quotes or credentials.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'bad disk spec'
    exit $script:EX_SECRET
}

# CSV disk list -> quoted DISK clause: 'D1','D2'
$DiskSpec = (($Disks -split ',') | ForEach-Object { "'" + $_.Trim() + "'" }) -join ','

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "create ASM disk group $Name ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would create ASM disk group (AS SYSASM on local +ASM) -----')
    [Console]::Error.WriteLine("  name          : $Name")
    [Console]::Error.WriteLine("  redundancy    : $Redundancy")
    [Console]::Error.WriteLine("  disks         : $DiskSpec")
    [Console]::Error.WriteLine("  au_size       : ${AuSize}M")
    [Console]::Error.WriteLine("  compatible.asm: $CompatAsm   compatible.rdbms: $CompatRdbms")
    [Console]::Error.WriteLine('  SQL           : sql/asm_diskgroup_create.sql (CREATE DISKGROUP ...)')
    [Console]::Error.WriteLine("(idempotent: if a mounted disk group named $Name exists, the action is a no-op)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; redundancy = $Redundancy } -Msg 'dry-run preview; --execute to create disk group'
    exit $script:EX_OK
}

# Precheck: reach the +ASM instance AS SYSASM.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'connected to a +ASM instance AS SYSASM' -ScriptBlock {
    $r = Invoke-AsmSqlplus -SqlText "SELECT instance_name FROM v`$instance;"
    if ($r.out -notmatch '\+ASM') { throw 'not a +ASM instance' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$sql = @"
DEFINE DG_NAME=$Name
DEFINE REDUNDANCY=$Redundancy
DEFINE DISK_SPEC=$DiskSpec
DEFINE AU_SIZE=$AuSize
DEFINE COMPAT_ASM=$CompatAsm
DEFINE COMPAT_RDBMS=$CompatRdbms
@$SqlDir/asm_diskgroup_create.sql
"@
$r = Invoke-AsmSqlplus -SqlText $sql
if ($r.rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'create disk group failed'
    exit $script:EX_GENERAL
}

# Postcheck: disk group is mounted.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "disk group $Name mounted" -ScriptBlock {
    $r = Invoke-AsmSqlplus -SqlText "SELECT state FROM v`$asm_diskgroup WHERE UPPER(name)=UPPER('$Name');"
    if ($r.out -notmatch 'MOUNTED|CONNECTED') { throw 'disk group not mounted' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; redundancy = $Redundancy } -Msg 'ASM disk group created and mounted'
exit $script:EX_OK
