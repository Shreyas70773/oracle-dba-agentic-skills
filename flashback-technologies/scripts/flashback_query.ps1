# TIER: T1 | OBSERVE | read-only Flashback Query / Flashback Version Query (no changes)
#
# Inspect a PAST state of a table using AS OF (point-in-time) or VERSIONS BETWEEN
# (row-version history). Behaviour-equivalent to flashback_query.sh. Read-only T1.
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials.
#
# Usage:
#   .\flashback_query.ps1 -Owner HR -Table EMPLOYEES `
#       -AsOf "TIMESTAMP (SYSTIMESTAMP - INTERVAL '15' MINUTE)" [-Where "EMP_ID=42"]
#   .\flashback_query.ps1 -Owner HR -Table EMPLOYEES -Versions `
#       [-VStart "SCN 12345678"] [-VEnd "MAXVALUE"] [-Where "EMP_ID=42"]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Table,
    [string]$AsOf,
    [switch]$Versions,
    [string]$VStart = 'MINVALUE',
    [string]$VEnd   = 'MAXVALUE',
    [string]$Where  = '1=1',
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'flashback'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 18 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }

$Task = 'fb-query'
$Tier = 'T1'
$Mode = if ($Versions) { 'versions' } else { 'asof' }
Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only flashback query (AS OF / VERSIONS)'

function Test-Ident { param([string]$v) return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Table) {
    [Console]::Error.WriteLine('ERROR: -Owner and -Table are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Owner/-Table'
    Show-Usage; exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Table)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Table must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner/table identifier'
    exit $script:EX_USAGE
}
if ($Mode -eq 'asof' -and -not $AsOf) {
    [Console]::Error.WriteLine('ERROR: -AsOf requires an expression (or use -Versions).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'asof mode without expression'
    exit $script:EX_USAGE
}

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

$defines = @"
DEFINE FB_OWNER=$Owner
DEFINE FB_TABLE=$Table
DEFINE FB_MODE=$Mode
DEFINE FB_ASOF=$AsOf
DEFINE FB_PRED=$Where
DEFINE FB_VSTART=$VStart
DEFINE FB_VEND=$VEnd
@$SqlDir/flashback_query.sql
"@

$rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $defines)[-1]
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ owner = $Owner; table = $Table; mode = $Mode } -Msg 'flashback query reported'
exit $script:EX_OK
