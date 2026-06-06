# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Multitenant CDB creation via DBCA (silent / template) for Oracle 19c & 23ai, EE.
# Behaviour-equivalent to create_cdb_dbca.sh. Covers "Database creation via DBCA
# (silent/template)" and "Multitenant CDB creation". HOST/OS operation: dbca runs
# against a fresh ORACLE_HOME; the DB does not exist yet (no dba_ai_conn during create).
# mechanism: script. NOT through SQLcl MCP. dbca authenticates via the OS owner;
# SYS/SYSTEM passwords resolve from the Oracle Wallet ($env:ODB_SYS_PWD_ALIAS /
# $env:ODB_SYSTEM_PWD_ALIAS via $env:ODB_WALLET_READ_CMD) and are fed to dbca on STDIN,
# NEVER on argv/env/files and NEVER logged.
#
# Idempotent: existing DB/service for this SID -> no-op. Reversible: delete with
# dbca -silent -deleteDatabase (T3 -> references/runbooks.md#drop-database).
# Post-creation verification uses sql/cdb_verify.sql once dba_ai_conn is reachable.
#
# Usage:
#   .\create_cdb_dbca.ps1 -Gdbname ORCL -Sid ORCL -DatafileDest D:\oradata `
#       [-Template General_Purpose.dbc] [-Charset AL32UTF8] [-Pdb PDB1] `
#       [-MemoryMb 4096] [-Storage FS|ASM] [-RecoveryDest E:\fra] --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Gdbname,
    [string]$Sid,
    [string]$DatafileDest,
    [string]$Template = 'General_Purpose.dbc',
    [string]$Charset = 'AL32UTF8',
    [string]$Pdb,
    [int]$MemoryMb,
    [ValidateSet('FS','ASM')][string]$Storage = 'FS',
    [string]$RecoveryDest,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'; $Task = 'create-cdb-dbca'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,29}$') }
function Test-Dest  { param([string]$V) return ($V -match '^(\+[A-Za-z][A-Za-z0-9_]*|/[A-Za-z0-9._/-]+|[A-Za-z]:[\\/][A-Za-z0-9._\\/ -]+)$') }

if (-not $Sid) { $Sid = $Gdbname }
if (-not $Gdbname -or -not (Test-Ident $Gdbname)) {
    [Console]::Error.WriteLine('ERROR: -Gdbname is required and must be a valid DB name.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid/missing -Gdbname'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Sid)) { [Console]::Error.WriteLine("ERROR: -Sid '$Sid' is not a valid SID."); exit $script:EX_USAGE }
if (-not $DatafileDest -or -not (Test-Dest $DatafileDest)) {
    [Console]::Error.WriteLine('ERROR: -DatafileDest is required (absolute path or +ASM disk group).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid/missing -DatafileDest'
    exit $script:EX_USAGE
}
if ($Pdb -and -not (Test-Ident $Pdb)) { [Console]::Error.WriteLine("ERROR: -Pdb '$Pdb' invalid."); exit $script:EX_USAGE }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "DBCA create CDB $Gdbname ; --dry-run default ; --execute to act"

# Build dbca silent args. Passwords are NOT placed here; dbca reads them from STDIN.
$dbcaArgs = @(
    '-silent', '-createDatabase',
    '-templateName', $Template,
    '-gdbName', $Gdbname,
    '-sid', $Sid,
    '-createAsContainerDatabase', 'true',
    '-characterSet', $Charset,
    '-emConfiguration', 'NONE',
    '-redoLogFileSize', '512'
)
if ($Pdb) { $dbcaArgs += @('-numberOfPDBs','1','-pdbName',$Pdb) } else { $dbcaArgs += @('-numberOfPDBs','0') }
$dbcaArgs += @('-storageType', $Storage, '-datafileDestination', $DatafileDest)
if ($RecoveryDest) { $dbcaArgs += @('-recoveryAreaDestination', $RecoveryDest) }
if ($MemoryMb)     { $dbcaArgs += @('-totalMemory', "$MemoryMb") }
$dbcaArgs += @('-sysPassword', '__STDIN__', '-systemPassword', '__STDIN__')

# Idempotency: existing Windows service / datafile dir for this SID?
function Test-DbExists {
    $svc = Get-Service -Name "OracleService$Sid" -ErrorAction SilentlyContinue
    if ($svc) { return $true }
    $lc = $Gdbname.ToLower()
    if ((Test-Path -LiteralPath (Join-Path $DatafileDest $Gdbname)) -or (Test-Path -LiteralPath (Join-Path $DatafileDest $lc))) { return $true }
    return $false
}

if (Test-DbExists) {
    [Console]::Error.WriteLine("[noop] a service/datafiles for SID '$Sid' already exist -> no-op.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ sid = $Sid; gdbname = $Gdbname } -Msg 'database already exists; idempotent no-op'
    exit $script:EX_OK
}

# ---- DRY-RUN (default) ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would run dbca (passwords on STDIN, never argv) -----')
    $shown = $dbcaArgs | ForEach-Object { if ($_ -eq '__STDIN__') { '<from-wallet-on-stdin>' } else { $_ } }
    [Console]::Error.WriteLine("dbca $($shown -join ' ')")
    [Console]::Error.WriteLine("(idempotent: if SID '$Sid' already exists, the action is a no-op)")
    [Console]::Error.WriteLine('(reversible: delete with dbca -silent -deleteDatabase -> references/runbooks.md#drop-database, T3)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ sid = $Sid; gdbname = $Gdbname; template = $Template } -Msg 'dry-run preview; --execute to create CDB via DBCA'
    exit $script:EX_OK
}

# ---- EXECUTE ----
$dbcaBin = if (Get-Command dbca.bat -ErrorAction SilentlyContinue) { 'dbca.bat' } elseif (Get-Command dbca -ErrorAction SilentlyContinue) { 'dbca' } else { $null }
if (-not $dbcaBin) {
    [Console]::Error.WriteLine('ERROR: dbca not found on PATH (ORACLE_HOME\bin not in PATH?).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'dbca not found'
    exit $script:EX_CONNECT
}

if (-not $env:ODB_SYS_PWD_ALIAS -or -not $env:ODB_SYSTEM_PWD_ALIAS) {
    [Console]::Error.WriteLine('ERROR: set $env:ODB_SYS_PWD_ALIAS and $env:ODB_SYSTEM_PWD_ALIAS (wallet aliases) before --execute.')
    [Console]::Error.WriteLine('       SYS/SYSTEM passwords must come from the Oracle Wallet, never plaintext.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'missing wallet password aliases'
    exit $script:EX_SECRET
}
if (-not $env:ODB_WALLET_READ_CMD) {
    [Console]::Error.WriteLine('ERROR: $env:ODB_WALLET_READ_CMD is not set; cannot resolve wallet secrets for dbca STDIN.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'no wallet read command configured'
    exit $script:EX_SECRET
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ sid = $Sid; gdbname = $Gdbname } -Msg 'starting DBCA CDB creation'

# Resolve secrets via the site wallet read command, feed dbca on STDIN (never logged).
$sysPwd    = & $env:ODB_WALLET_READ_CMD $env:ODB_SYS_PWD_ALIAS
$systemPwd = & $env:ODB_WALLET_READ_CMD $env:ODB_SYSTEM_PWD_ALIAS
$stdin = "$sysPwd`n$systemPwd`n"
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("dbca_{0}.out" -f ([System.IO.Path]::GetRandomFileName()))
try {
    $out = ($stdin | & $dbcaBin @dbcaArgs 2>&1)
    $dbcaRc = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }
} finally {
    Remove-Variable sysPwd, systemPwd, stdin -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

if ($dbcaRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $dbcaRc } -Msg 'dbca failed'
    exit $script:EX_GENERAL
}

# Postcheck: dba_ai_conn reachable and reports a healthy CDB.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "CDB $Gdbname healthy (CDB=YES, OPEN)" -ScriptBlock {
    $o = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/cdb_verify.sql" | Out-String)
    if ($o -notmatch 'YES') { throw 'CDB verification did not report CDB=YES' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ sid = $Sid; gdbname = $Gdbname } -Msg 'CDB created via DBCA and verified'
exit $script:EX_OK
