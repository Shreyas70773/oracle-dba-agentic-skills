# TIER: T2 | REVERSIBLE | create/alter a PDB lockdown profile and assign it to a PDB ; --dry-run default ; --execute to act
#
# Lockdown profile configuration (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to lockdown_profile.sh.
# In-DB DDL (CREATE/ALTER LOCKDOWN PROFILE; ALTER SYSTEM SET PDB_LOCKDOWN inside a PDB)
# runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
# A lockdown profile is a CDB-level object that DISABLEs features; it takes effect in a
# PDB only once that PDB's PDB_LOCKDOWN is set to the profile name.
#
#   -Action apply     : create profile if absent + add DISABLE FEATURE rules (idempotent).
#   -Action drop-rule : remove named rules (idempotent).
#   -Action assign    : set PDB_LOCKDOWN=<profile> in -Pdb (idempotent). -Profile NONE clears.
# apply/drop-rule run from CDB$ROOT (verified). assign switches into -Pdb internally.
#
# Reversible: drop-rule / re-apply restore rules; assign NONE clears. Dropping the whole
# profile is more disruptive -> references/runbooks.md#lockdown-drop.
#
# Usage:
#   .\lockdown_profile.ps1 -Action apply     -Profile ODB_PDB_LOCKDOWN -Rules "ALTER_SYSTEM,OS_ACCESS" [--execute]
#   .\lockdown_profile.ps1 -Action drop-rule -Profile ODB_PDB_LOCKDOWN -Rules "OS_ACCESS" [--execute]
#   .\lockdown_profile.ps1 -Action assign    -Profile ODB_PDB_LOCKDOWN -Pdb SALES [--execute]
#   .\lockdown_profile.ps1 -Action assign    -Profile NONE             -Pdb SALES [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Action,
    [string]$Profile,
    [string]$Rules,
    [string]$Pdb,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'multitenant'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 26 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Action) { $Action = $Action.ToLower() }
if ($Action -notin @('apply','drop-rule','assign')) {
    [Console]::Error.WriteLine('ERROR: -Action must be apply|drop-rule|assign')
    Write-LogEvent -Skill $Skill -Task 'lockdown' -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -Action'
    Show-Usage
    exit $script:EX_USAGE
}

function Test-Ident([string]$v) { $v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$' }

function Test-Root {
    param([string]$Task)
    Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'connected to CDB$ROOT' -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT SYS_CONTEXT('USERENV','CON_NAME') FROM dual;" | Out-String)
        if ($out -notmatch 'CDB\$ROOT') { throw 'not connected to CDB$ROOT' }
    }
}

# ---------------- assign ----------------
if ($Action -eq 'assign') {
    $Task = 'lockdown-assign'
    if (-not $Profile -or -not $Pdb) {
        [Console]::Error.WriteLine('ERROR: -Profile and -Pdb are required for assign.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Profile/-Pdb'
        Show-Usage
        exit $script:EX_USAGE
    }
    $Profile = $Profile.ToUpper(); $Pdb = $Pdb.ToUpper()
    if (-not (Test-Ident $Pdb)) { [Console]::Error.WriteLine("ERROR: -Pdb '$Pdb' invalid."); exit $script:EX_USAGE }
    if ($Profile -ne 'NONE' -and -not (Test-Ident $Profile)) { [Console]::Error.WriteLine("ERROR: -Profile '$Profile' invalid."); exit $script:EX_USAGE }

    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "assign lockdown $Profile to PDB $Pdb ; --dry-run default ; --execute to act"

    if ($script:ODB_DRY_RUN) {
        $want = if ($Profile -eq 'NONE') { '' } else { $Profile }
        [Console]::Error.WriteLine("----- [dry-run] would run (in PDB $Pdb): ALTER SYSTEM SET PDB_LOCKDOWN='$want' SCOPE=BOTH -----")
        [Console]::Error.WriteLine('(idempotent: if already set to the target, the action is a no-op)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ pdb = $Pdb; profile = $Profile } -Msg 'dry-run preview; --execute to act'
        exit $script:EX_OK
    }

    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw 'connect failed' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    $sql = "DEFINE PDB_NAME=$Pdb`nDEFINE PROFILE=$Profile`n@$SqlDir/lockdown_assign.sql"
    $rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
    if ($rc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; pdb = $Pdb } -Msg 'assign failed'
        exit $script:EX_GENERAL
    }

    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "PDB_LOCKDOWN set in $Pdb" -ScriptBlock {
        $want = if ($Profile -eq 'NONE') { '' } else { $Profile }
        $q = "ALTER SESSION SET CONTAINER=`"$Pdb`";`nSELECT NVL(value,'EMPTY') FROM v`$parameter WHERE name='pdb_lockdown';"
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql $q | Out-String)
        if ($want -eq '') { if ($out -notmatch 'EMPTY') { throw 'PDB_LOCKDOWN not cleared' } }
        else { if ($out -notmatch [regex]::Escape($want)) { throw 'PDB_LOCKDOWN not set to target' } }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ pdb = $Pdb; profile = $Profile } -Msg 'lockdown assignment ensured'
    exit $script:EX_OK
}

# ---------------- apply / drop-rule ----------------
$Task = "lockdown-$Action"
if (-not $Profile -or -not $Rules) {
    [Console]::Error.WriteLine("ERROR: -Profile and -Rules are required for $Action.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Profile/-Rules'
    Show-Usage
    exit $script:EX_USAGE
}
$Profile = $Profile.ToUpper(); $Rules = $Rules.ToUpper()
if (-not (Test-Ident $Profile)) { [Console]::Error.WriteLine("ERROR: -Profile '$Profile' invalid."); exit $script:EX_USAGE }
if ($Rules -notmatch '^[A-Za-z][A-Za-z0-9_]*(,[A-Za-z][A-Za-z0-9_]*)*$') {
    [Console]::Error.WriteLine('ERROR: -Rules must be FEATURE[,FEATURE...] (identifiers only).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad -Rules format'
    exit $script:EX_USAGE
}

$ldAction = if ($Action -eq 'apply') { 'APPLY' } else { 'DROP_RULE' }
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "$Action lockdown $Profile rules=$Rules ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would $ldAction FEATURE rules ($Rules) on lockdown profile $Profile (from CDB`$ROOT) -----")
    [Console]::Error.WriteLine('(idempotent: existing rule on apply / absent rule on drop-rule -> no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ profile = $Profile } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

$rc = Test-Root -Task $Task
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('ERROR: lockdown profiles are managed from CDB$ROOT.')
    exit $rc
}

$sql = "DEFINE PROFILE=$Profile`nDEFINE RULES=$Rules`nDEFINE LD_ACTION=$ldAction`n@$SqlDir/lockdown_profile.sql"
$rc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; profile = $Profile } -Msg "$Action failed"
    exit $script:EX_GENERAL
}

if ($Action -eq 'apply') {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "lockdown profile $Profile present" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_lockdown_profiles WHERE lockdown_profile_name=UPPER('$Profile');" | Out-String)
        if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'profile not present after apply' }
    }
    if ($rc -ne $script:EX_OK) { exit $rc }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ profile = $Profile } -Msg "lockdown profile rules ensured ($Action)"
exit $script:EX_OK
