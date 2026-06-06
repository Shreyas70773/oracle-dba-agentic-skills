# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; coalesce/rebuild_idx=T2 (--dry-run default ; --execute)
#
# tablespace_defrag.ps1 - Non-destructive tablespace defragmentation via the SQLcl saved
# connection dba_ai_conn (wallet). Behaviour-equivalent to tablespace_defrag.sh. In-DB DDL
# lives in sql/tablespace_defrag.sql; this wrapper validates inputs, enforces the dry-run
# default, prechecks (tablespace exists), runs the DDL, and postchecks fragmentation.
#
# Operations (-Op):
#   info        (T1) report free-extent fragmentation. Read-only.
#   coalesce    (T2) ALTER TABLESPACE <ts> COALESCE (LMT auto-coalesces; safe + idempotent).
#   rebuild_idx (T2) REBUILD ONLINE any UNUSABLE indexes in the tablespace.
#
# NOTE: true segment defragmentation is segment_reorg.ps1 (T2) or SHRINK (T3 ->
# references/runbooks.md#datafile-segment-shrink). This only does safe tablespace-level work.
# Args: -Name NAME -Op info|coalesce|rebuild_idx [--execute|--dry-run]
# Secrets: wallet only. Stable across Oracle 19c & 23ai EE.

[CmdletBinding()]
param(
    [string]$Name,
    [ValidateSet('info','coalesce','rebuild_idx')][string]$Op = 'coalesce',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill  = 'storage'
$Task   = 'ts-defrag'
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

if (-not $Name) {
    [Console]::Error.WriteLine('ERROR: -Name is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
    exit $script:EX_USAGE
}
if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid tablespace identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid tablespace name'
    exit $script:EX_USAGE
}

if ($Op -eq 'info') { $Tier = 'T1'; Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'tablespace fragmentation info (read-only)' }
else { $Tier = 'T2'; Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "tablespace $Op ; --dry-run default ; --execute to act" }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

$OpU   = $Op.ToUpper()
$NameU = $Name.ToUpper()
function Build-Defines([string]$EffOp) {
@"
DEFINE TS_NAME=$Name
DEFINE DF_OP=$EffOp
@$SqlDir/tablespace_defrag.sql
"@
}

# ---- precheck: connection reachable + tablespace exists (anchored exact match) ----
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "tablespace $Name exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL ts_exists=' || tablespace_name FROM dba_tablespaces WHERE tablespace_name=UPPER('$Name');" | Out-String)
    if ($out -notmatch "(?m)^KEYVAL ts_exists=$([regex]::Escape($NameU))\s*$") { throw 'tablespace not found' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

# ---- INFO (read-only): runs now, even in dry-run ----
if ($Op -eq 'info') {
    Connect-Db -Skill $Skill -Task $Task -Sql (Build-Defines 'INFO') | Out-Null
    Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Extra @{ name = $Name } -Msg 'fragmentation info reported'
    exit $script:EX_OK
}

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would $Op tablespace '$Name' via SQLcl (dba_ai_conn) -----")
    switch ($Op) {
        'coalesce'    { [Console]::Error.WriteLine("  ALTER TABLESPACE ""$Name"" COALESCE (LMT auto-coalesces; safe + idempotent)") }
        'rebuild_idx' { [Console]::Error.WriteLine("  REBUILD ONLINE any UNUSABLE indexes in ""$Name"" (no-op if none)") }
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; op = $Op } -Msg 'preview only; --execute to act'
    exit $script:EX_OK
}

# ---- act ----
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; op = $Op } -Msg "applying $Op"
$out = @(Connect-Db -Skill $Skill -Task $Task -Sql (Build-Defines $OpU))
$rc  = $out[-1]
$text = ($out[0..($out.Count-2)] -join "`n")
Write-Output $text
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc; name = $Name; op = $Op } -Msg "$Op failed"
    exit $rc
}
if ($text -match '(?im)^NOOP:') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ name = $Name; op = $Op } -Msg 'nothing to do; idempotent no-op'
    exit $script:EX_OK
}

# ---- postcheck ----
if ($Op -eq 'rebuild_idx') {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "no UNUSABLE indexes remain in $Name" -ScriptBlock {
        $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL unusable=' || TO_CHAR(COUNT(*)) FROM dba_indexes WHERE tablespace_name=UPPER('$Name') AND status='UNUSABLE';" | Out-String)
        if ($o -notmatch '(?m)^KEYVAL unusable=0\s*$') { throw 'UNUSABLE indexes remain' }
    }
} else {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "free-space accounting readable for $Name after coalesce" -ScriptBlock {
        $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL freespace_rows=' || TO_CHAR(COUNT(*)) FROM dba_free_space WHERE tablespace_name=UPPER('$Name');" | Out-String)
        if ($o -notmatch 'KEYVAL freespace_rows=[0-9]+') { throw 'free-space not readable' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key "ts_defrag_$Op" -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; op = $Op } -Msg "tablespace $Op applied and verified"
exit $script:EX_OK
