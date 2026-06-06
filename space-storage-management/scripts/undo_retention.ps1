# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; setretention/guarantee/noguarantee/autoextend=T2 (--dry-run default ; --execute)
#
# undo_retention.ps1 - Undo tablespace sizing / retention tuning via the SQLcl saved
# connection dba_ai_conn (wallet). Behaviour-equivalent to undo_retention.sh. In-DB DDL
# lives in sql/undo_retention.sql; this wrapper validates inputs, enforces the dry-run
# default, prechecks (active undo TS), runs the DDL, postchecks, and PRINTS the previous
# value so the change is easy to roll back.
#
# Operations (-Op):
#   info          (T1) current retention, tuned retention, ORA-01555 count. Read-only.
#   setretention  (T2) ALTER SYSTEM SET undo_retention=<sec> SCOPE=BOTH|SPFILE|MEMORY (idempotent)
#   guarantee     (T2) ALTER TABLESPACE <undo> RETENTION GUARANTEE   (idempotent)
#   noguarantee   (T2) ALTER TABLESPACE <undo> RETENTION NOGUARANTEE (idempotent)
#   autoextend    (T2) ALTER DATABASE DATAFILE <undo file> AUTOEXTEND ON NEXT.. MAXSIZE..
#
# SAFETY: only TUNES retention + GROWS existing undo files. Switching/replacing the undo
# tablespace is structural -> references/runbooks.md#undo-tablespace-switch (T3).
# Args: -Op OP [-Retention SEC] [-Scope BOTH|SPFILE|MEMORY] [-FileId N] [-Next 256M]
#       [-Max 32G|UNLIMITED] [--execute|--dry-run]
# Secrets: wallet only. Stable across Oracle 19c & 23ai EE.

[CmdletBinding()]
param(
    [ValidateSet('info','setretention','guarantee','noguarantee','autoextend')][string]$Op = 'info',
    [int]$Retention,
    [ValidateSet('BOTH','SPFILE','MEMORY')][string]$Scope = 'BOTH',
    [int]$FileId,
    [string]$Next,
    [string]$Max,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill   = 'storage'
$Task    = 'undo-retention'
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$Runbook = 'references/runbooks.md#undo-tablespace-switch'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-SizeStr { param([string]$V) return ($V -match '^[0-9]+[KMGTkmgt]$') }
function Test-SizeUnl { param([string]$V) return (($V -and $V.ToUpper() -eq 'UNLIMITED') -or (Test-SizeStr $V)) }

switch ($Op) {
    'setretention' { if ($Retention -le 0) { [Console]::Error.WriteLine('ERROR: -Op setretention needs positive -Retention (seconds).'); exit $script:EX_USAGE } }
    'autoextend' {
        if ($FileId -le 0) { [Console]::Error.WriteLine('ERROR: -Op autoextend needs positive -FileId.'); exit $script:EX_USAGE }
        if (-not (Test-SizeStr $Next) -or -not (Test-SizeUnl $Max)) {
            [Console]::Error.WriteLine('ERROR: -Op autoextend needs -Next (e.g. 256M) and -Max (e.g. 32G|UNLIMITED).'); exit $script:EX_USAGE
        }
    }
}

# Banner + tier
if ($Op -eq 'info') { $Tier = 'T1'; Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'undo retention/sizing info (read-only)' }
else { $Tier = 'T2'; Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "undo $Op ; --dry-run default ; --execute to act" }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

$OpU = $Op.ToUpper()
function Build-Defines([string]$EffOp) {
    $ret = if ($Retention) { $Retention } else { 0 }
    $fid = if ($FileId) { $FileId } else { 0 }
    $nx  = if ($Next) { $Next } else { '256M' }
    $mx  = if ($Max)  { $Max }  else { 'UNLIMITED' }
@"
DEFINE UN_OP=$EffOp
DEFINE UN_RETENTION=$ret
DEFINE UN_SCOPE=$Scope
DEFINE UN_FILE_ID=$fid
DEFINE AE_NEXT=$nx
DEFINE AE_MAX=$mx
@$SqlDir/undo_retention.sql
"@
}

# ---- precheck: connection reachable + an active undo tablespace exists ----
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'active undo_tablespace present' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL undo_ts=' || value FROM v`$parameter WHERE name='undo_tablespace' AND value IS NOT NULL;" | Out-String)
    if ($out -notmatch 'KEYVAL undo_ts=[A-Za-z]') { throw 'no active undo_tablespace' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

# ---- INFO (read-only): runs now, even in dry-run ----
if ($Op -eq 'info') {
    Connect-Db -Skill $Skill -Task $Task -Sql (Build-Defines 'INFO') | Out-Null
    Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Msg 'undo info reported'
    exit $script:EX_OK
}

# ---- capture the current value for rollback (printed to the operator) ----
$prior = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL prior_undo_retention=' || value FROM v`$parameter WHERE name='undo_retention';`nSELECT 'KEYVAL prior_retention=' || retention FROM dba_tablespaces WHERE contents='UNDO' AND ROWNUM=1;" | Out-String)
[Console]::Error.WriteLine('ROLLBACK INFO (current values before change):')
($prior -split "`n" | Where-Object { $_ -match 'KEYVAL prior_' }) | ForEach-Object { [Console]::Error.WriteLine($_.Trim()) }

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would $Op on the active undo tablespace via SQLcl (dba_ai_conn) -----")
    switch ($Op) {
        'setretention' { [Console]::Error.WriteLine("  ALTER SYSTEM SET undo_retention=$Retention SCOPE=$Scope (idempotent if unchanged)") }
        'guarantee'    { [Console]::Error.WriteLine('  ALTER TABLESPACE <undo> RETENTION GUARANTEE (idempotent)') }
        'noguarantee'  { [Console]::Error.WriteLine('  ALTER TABLESPACE <undo> RETENTION NOGUARANTEE (idempotent)') }
        'autoextend'   { [Console]::Error.WriteLine("  ALTER DATABASE DATAFILE <undo id=$FileId> AUTOEXTEND ON NEXT $Next MAXSIZE $Max") }
    }
    [Console]::Error.WriteLine("  (Switching/replacing the undo tablespace is NOT done here; that is T3 - see $Runbook.)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ op = $Op; scope = $Scope } -Msg 'preview only; --execute to act'
    exit $script:EX_OK
}

# ---- act ----
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ op = $Op; scope = $Scope } -Msg "applying $Op"
$out = @(Connect-Db -Skill $Skill -Task $Task -Sql (Build-Defines $OpU))
$rc  = $out[-1]
$text = ($out[0..($out.Count-2)] -join "`n")
Write-Output $text
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc; op = $Op } -Msg "$Op failed"
    exit $rc
}
if ($text -match '(?im)^NOOP:') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ op = $Op } -Msg 'already at target; idempotent no-op'
    exit $script:EX_OK
}

# ---- postcheck ----
switch ($Op) {
    'setretention' {
        $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "undo_retention now $Retention" -ScriptBlock {
            $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL undo_retention_sec=' || value FROM v`$parameter WHERE name='undo_retention';" | Out-String)
            if ($o -notmatch "(?m)^KEYVAL undo_retention_sec=$Retention\s*$") { throw 'undo_retention not at target' }
        }
    }
    { $_ -in 'guarantee','noguarantee' } {
        $want = $Op.ToUpper()
        $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "undo retention is $Op" -ScriptBlock {
            $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL undo_guarantee=' || retention FROM dba_tablespaces WHERE contents='UNDO' AND ROWNUM=1;" | Out-String)
            if ($o -notmatch "(?m)^KEYVAL undo_guarantee=$want\s*$") { throw 'retention guarantee not at target' }
        }
    }
    'autoextend' {
        $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "autoextend ON for undo file $FileId" -ScriptBlock {
            $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL undo_ae=' || autoextensible FROM dba_data_files WHERE file_id=$FileId;" | Out-String)
            if ($o -notmatch '(?m)^KEYVAL undo_ae=YES\s*$') { throw 'autoextend not ON' }
        }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key "undo_$Op" -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ op = $Op; scope = $Scope } -Msg "undo $Op applied and verified"
exit $script:EX_OK
