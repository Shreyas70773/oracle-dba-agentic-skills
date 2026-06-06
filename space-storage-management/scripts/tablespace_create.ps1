# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# tablespace_create.ps1 - Create a permanent / temporary / undo tablespace
# (smallfile or bigfile) via the SQLcl saved connection dba_ai_conn (wallet).
# Behaviour-equivalent to tablespace_create.sh. In-DB DDL lives in
# sql/tablespace_create.sql; this wrapper validates inputs, enforces the dry-run
# default, prechecks, runs the DDL, and postchecks.
#
#   --dry-run (DEFAULT) print the exact CREATE TABLESPACE plan; change nothing.
#   --execute           run the DDL (idempotent: existing tablespace -> no-op).
#
# Args:
#   -Name NAME              tablespace name (required; Oracle identifier)
#   -Type PERMANENT|TEMPORARY|UNDO  (default PERMANENT)
#   -Bigfile                make it a bigfile tablespace (default smallfile)
#   -DatafileSpec "SPEC"    storage clause WITHOUT leading DATAFILE/TEMPFILE keyword
#                           e.g.  "'+DATA' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G"
#   -Extra "CLAUSE"         trailing clause (permanent only)
#   --execute | --dry-run
#
# Secrets: NEVER on argv/env. Creds resolve from the wallet via dba_ai_conn only.
# Stable across Oracle 19c & 23ai EE (single_instance + Data Guard).

[CmdletBinding()]
param(
    [string]$Name,
    [ValidateSet('PERMANENT','TEMPORARY','UNDO')][string]$Type = 'PERMANENT',
    [switch]$Bigfile,
    [string]$DatafileSpec,
    [string]$Extra = '',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'storage'
$Task  = 'ts-create'
$Tier  = 'T2'
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'create tablespace ; --dry-run default ; --execute to act'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

# ---- validate ----
if (-not $Name) {
    [Console]::Error.WriteLine('ERROR: -Name is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
    exit $script:EX_USAGE
}
if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid tablespace identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid tablespace name'
    exit $script:EX_USAGE
}
if (-not $DatafileSpec) {
    [Console]::Error.WriteLine('ERROR: -DatafileSpec is required (e.g. "''+DATA'' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G").')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -DatafileSpec'
    exit $script:EX_USAGE
}
try { Assert-NoPlaintextSecret -Args @($DatafileSpec, $Extra) }
catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in storage spec'
    exit $script:EX_SECRET
}

$bf = if ($Bigfile) { 'YES' } else { 'NO' }
$defines = @"
DEFINE TS_NAME=$Name
DEFINE TS_TYPE=$Type
DEFINE TS_BIGFILE=$bf
DEFINE DF_SPEC=$DatafileSpec
DEFINE EXTRA=$Extra
"@

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would create tablespace -----')
    [Console]::Error.WriteLine("  name=$Name type=$Type bigfile=$bf")
    [Console]::Error.WriteLine("  storage: $DatafileSpec")
    if ($Extra) { [Console]::Error.WriteLine("  extra:   $Extra") }
    [Console]::Error.WriteLine("  (idempotent: if '$Name' already exists, --execute is a no-op)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; type = $Type; bigfile = $bf } -Msg 'dry-run preview; --execute to create'
    exit $script:EX_OK
}

# ---- precheck ----
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'connection check failed' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

# ---- act ----
$rc = Connect-Db -Skill $Skill -Task $Task -Sql "$defines`n@$SqlDir/tablespace_create.sql"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name } -Msg 'create tablespace failed'
    exit $script:EX_GENERAL
}

# ---- postcheck (anchored exact-row match, not a substring) ----
$NameU = $Name.ToUpper()
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "tablespace $Name exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL ts_exists='||tablespace_name FROM dba_tablespaces WHERE tablespace_name=UPPER('$Name');" | Out-String)
    if ($out -notmatch "(?m)^KEYVAL ts_exists=$([regex]::Escape($NameU))\s*$") { throw 'tablespace not found after create' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tablespace_created' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; type = $Type; bigfile = $bf } -Msg 'tablespace ensured'
exit $script:EX_OK
