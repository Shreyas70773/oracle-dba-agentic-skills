# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create a Pluggable Database (PDB) from PDB$SEED in a multitenant CDB.
# Behaviour-equivalent to pdb_create.sh. Oracle 19c & 23ai, EE.
#
# IN-DB action routed through SQLcl MCP / saved connection dba_ai_conn (wallet).
# Mechanism: sqlcl-mcp. No SYS/SYSTEM, no plaintext credentials. PDB admin password
# (if any) resolves from the Oracle Wallet via $env:ODB_PDB_ADMIN_PWD_ALIAS; if
# absent the admin account is created LOCKED with a random throwaway password.
#
# Idempotent: existing PDB of the same name -> no-op (converges OPEN + SAVE STATE).
#
# Usage:
#   .\pdb_create.ps1 -Name SALESPDB -Admin PDBADMIN -FileDest +DATA            # dry-run (default)
#   .\pdb_create.ps1 -Name SALESPDB -Admin PDBADMIN -FileDest D:\oradata --execute
#   .\pdb_create.ps1 -Status                                                    # T1 read-only report
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Name,
    [string]$Admin = 'PDBADMIN',
    [string]$FileDest,
    [switch]$Status,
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
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# ----------------------- STATUS (T1, read-only) ----------------------------
if ($Status) {
    Write-Banner -Tier 'T1' -Class 'OBSERVE' -Note 'list pluggable databases (read-only)'
    $rc = @(Connect-Db -Skill $Skill -Task 'pdb-status' -Sql "@$SqlDir/pdb_status.sql")[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'pdb-status' -Tier 'T1' -DryRun $false -Outcome ok -Msg 'PDB status reported'
    exit $script:EX_OK
}

function Test-Ident { param([string]$V) return ($V -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }
function Test-Dest  { param([string]$V) return ($V -match '^(\+[A-Za-z][A-Za-z0-9_]*|/[A-Za-z0-9._/-]+|[A-Za-z]:[\\/][A-Za-z0-9._\\/ -]+)$') }

$Tier = 'T2'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Name -or -not $FileDest) {
    [Console]::Error.WriteLine('ERROR: -Name and -FileDest are required (or use -Status).')
    Write-LogEvent -Skill $Skill -Task 'pdb-create' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name/-FileDest'
    Show-Usage; exit $script:EX_USAGE
}
if (-not (Test-Ident $Name)) {
    [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid PDB identifier.")
    Write-LogEvent -Skill $Skill -Task 'pdb-create' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid PDB name'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Admin)) {
    [Console]::Error.WriteLine("ERROR: -Admin '$Admin' is not a valid user identifier.")
    Write-LogEvent -Skill $Skill -Task 'pdb-create' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid admin user'
    exit $script:EX_USAGE
}
if (-not (Test-Dest $FileDest)) {
    [Console]::Error.WriteLine("ERROR: -FileDest '$FileDest' must be an ASM disk group (+NAME) or absolute path.")
    Write-LogEvent -Skill $Skill -Task 'pdb-create' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid file-dest'
    exit $script:EX_USAGE
}

$Task = 'pdb-create'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "create PDB $Name ; --dry-run default ; --execute to act"

# ----------------------- DRY-RUN (default) ---------------------------------
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would create pluggable database -----')
    [Console]::Error.WriteLine("  PDB name   : $Name")
    [Console]::Error.WriteLine("  admin user : $Admin (LOCKED unless a wallet password alias is configured)")
    [Console]::Error.WriteLine("  file dest  : $FileDest")
    [Console]::Error.WriteLine('  SQL        : sql/pdb_create.sql via dba_ai_conn (SQLcl MCP)')
    [Console]::Error.WriteLine("  DDL        : CREATE PLUGGABLE DATABASE `"$Name`" FROM PDB`$SEED ... ; OPEN RW ; SAVE STATE")
    [Console]::Error.WriteLine('(idempotent: if the PDB already exists, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name } -Msg 'dry-run preview; --execute to create PDB'
    exit $script:EX_OK
}

# ----------------------- EXECUTE -------------------------------------------
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'connected to a multitenant CDB' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT cdb FROM v`$database;" | Out-String)
    if ($out -notmatch 'YES') { throw 'not a multitenant CDB' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

# ADMIN_PWD is ALWAYS defined for the SQL (which never redefines it): the wallet marker
# when an alias is configured, else the '__LOCK__' sentinel so the SQL creates the admin
# account LOCKED with a random throwaway (no default/blank credential ever exists).
if ($env:ODB_PDB_ADMIN_PWD_ALIAS) {
    $adminPwdDefine = "DEFINE ADMIN_PWD=__FROM_WALLET__`n"
    [Console]::Error.WriteLine("[info] PDB admin password will resolve from wallet alias '$($env:ODB_PDB_ADMIN_PWD_ALIAS)'.")
} else {
    $adminPwdDefine = "DEFINE ADMIN_PWD=__LOCK__`n"
}

$sql = "DEFINE PDB_NAME=$Name`nDEFINE ADMIN_USER=$Admin`nDEFINE FILE_DEST=$FileDest`n$adminPwdDefine@$SqlDir/pdb_create.sql"
$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'PDB create failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "PDB $Name OPEN READ WRITE" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT open_mode FROM v`$pdbs WHERE UPPER(name)=UPPER('$Name');" | Out-String)
    if ($out -notmatch 'READ WRITE') { throw 'PDB not OPEN READ WRITE after create' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name } -Msg 'pluggable database ensured OPEN READ WRITE + SAVE STATE'
exit $script:EX_OK
