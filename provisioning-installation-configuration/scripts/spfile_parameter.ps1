# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set=T2 (--dry-run default ; --execute to act)
#
# init/spfile parameter configuration for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to spfile_parameter.sh. In-DB via SQLcl MCP-saved dba_ai_conn. mechanism: sqlcl-mcp.
#
# Subcommands:
#   show -Name NAME[%]                  (T1) print running + spfile value(s). Read-only, runs now.
#   set  -Name NAME -Value VAL          (T2) ALTER SYSTEM SET. Idempotent (already-set -> no-op).
#        [-Scope BOTH|SPFILE|MEMORY] [-Quote] [-Comment "ref"]
#
# Reversibility: 'set' prints the CURRENT value first (your rollback value) and writes a
#   COMMENT= tag into the spfile. To roll back, re-run 'set' with the old value, or
#   ALTER SYSTEM RESET <name> SCOPE=SPFILE by hand. NEVER bounces the instance; static /
#   SCOPE=SPFILE changes need a restart (T3 -> references/runbooks.md).
#
# Secrets: wallet only via dba_ai_conn. No SYSDBA, no plaintext.
#
# Usage:
#   .\spfile_parameter.ps1 show -Name open_cursors
#   .\spfile_parameter.ps1 set  -Name open_cursors -Value 1000 -Scope BOTH --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [string]$Value,
    [ValidateSet('BOTH','SPFILE','MEMORY')][string]$Scope = 'BOTH',
    [switch]$Quote,
    [string]$Comment = 'oracle-dba provisioning',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

$StaticHint = @('processes','sga_max_size','db_block_size','db_files','log_buffer','audit_trail',
                'compatible','db_recovery_file_dest','enable_pluggable_database','cluster_database',
                'use_large_pages','memory_max_target')

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 | ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) { Show-Usage; if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK } }
if ($Subcommand -notin @('show','set')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected show|set).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Pname {
    param([string]$Tier)
    if (-not $Name) {
        [Console]::Error.WriteLine('ERROR: -Name is required.')
        Write-LogEvent -Skill $Skill -Task "spfile-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
        exit $script:EX_USAGE
    }
    if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_$#%]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid parameter name.")
        Write-LogEvent -Skill $Skill -Task "spfile-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid parameter name'
        exit $script:EX_USAGE
    }
}

# ============================ SHOW (T1) ====================================
if ($Subcommand -eq 'show') {
    $Tier = 'T1'
    Test-Pname -Tier $Tier
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'show parameter value (read-only)'
    $rc = @(Connect-Db -Skill $Skill -Task 'spfile-show' -Sql "DEFINE P_NAME=$Name`n@$SqlDir/spfile_parameter_show.sql")[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'spfile-show' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ param = $Name } -Msg 'parameter shown'
    exit $script:EX_OK
}

# ============================ SET (T2) =====================================
$Tier = 'T2'; $Task = 'spfile-set'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Test-Pname -Tier $Tier
if (-not $Value) {
    [Console]::Error.WriteLine("ERROR: -Value is required for 'set'.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Value'
    exit $script:EX_USAGE
}
if ($Value -match '.+/.+@' -or $Value -match '(?i)password=') {
    [Console]::Error.WriteLine('ERROR: value looks like a credential; secrets come from the wallet.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext value rejected'
    exit $script:EX_SECRET
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "ALTER SYSTEM SET $Name ; --dry-run default ; --execute to act"

$lowerName = $Name.ToLower()
if ($StaticHint -contains $lowerName) {
    [Console]::Error.WriteLine("NOTE: '$Name' is typically STATIC. Use -Scope SPFILE; the new value takes effect")
    [Console]::Error.WriteLine('      only after an instance RESTART (a T3 action -> references/runbooks.md). This')
    [Console]::Error.WriteLine('      script does NOT bounce the instance.')
}

if ($script:ODB_DRY_RUN) {
    $q = if ($Quote) { "'" } else { '' }
    [Console]::Error.WriteLine("----- [dry-run] would run: ALTER SYSTEM SET $Name = $q$Value$q COMMENT='$Comment' SCOPE=$Scope -----")
    [Console]::Error.WriteLine('(current value will be printed as your rollback value when run with --execute)')
    [Console]::Error.WriteLine("(idempotent: if already at this value in scope $Scope, the action is a no-op)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ param = $Name; scope = $Scope } -Msg 'dry-run preview; --execute to set parameter'
    exit $script:EX_OK
}

# Precheck: parameter exists (read-only).
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "parameter $Name exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT name FROM v`$parameter WHERE name=LOWER('$Name');" | Out-String)
    if ($out -notmatch [regex]::Escape($lowerName)) { throw 'parameter not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

$qflag = if ($Quote) { 'Y' } else { 'N' }
$setSql = @"
DEFINE P_NAME=$Name
DEFINE P_VALUE=$Value
DEFINE P_SCOPE=$Scope
DEFINE P_QUOTE=$qflag
DEFINE P_COMMENT=$Comment
@$SqlDir/spfile_parameter_set.sql
"@
$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $setSql)[-1]
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; param = $Name } -Msg 'set parameter failed'
    exit $script:EX_GENERAL
}

# Postcheck: spfile (or memory) reflects the value.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "parameter $Name = $Value persisted" -ScriptBlock {
    if ($Scope -eq 'MEMORY') {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT display_value FROM v`$parameter WHERE name=LOWER('$Name');" | Out-String)
    } else {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT display_value FROM v`$spparameter WHERE name=LOWER('$Name');" | Out-String)
    }
    if ($out -notmatch [regex]::Escape($Value)) { throw 'value not persisted' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ param = $Name; scope = $Scope } -Msg 'parameter set'
exit $script:EX_OK
