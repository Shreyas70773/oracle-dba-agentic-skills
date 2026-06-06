# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; addfile/autoextend/shrink/setdefault=T2 (--dry-run default ; --execute)
#
# temp_manage.ps1 - Temporary tablespace management via the SQLcl saved connection
# dba_ai_conn (wallet). Behaviour-equivalent to temp_manage.sh. In-DB DDL lives in
# sql/temp_manage.sql; this wrapper validates inputs, enforces the dry-run default,
# prechecks (temp TS exists), runs the DDL, and postchecks.
#
# Operations (-Op):
#   info        (T1) report the temp tablespace's files / default. Read-only.
#   addfile     (T2) ALTER TABLESPACE tt ADD TEMPFILE <spec>   (idempotent via -Tag)
#   autoextend  (T2) ALTER DATABASE TEMPFILE <id> AUTOEXTEND ON NEXT.. MAXSIZE..
#   shrink      (T2) ALTER TABLESPACE tt SHRINK SPACE KEEP <n> (reclaims UNUSED temp; reversible)
#   setdefault  (T2) ALTER DATABASE DEFAULT TEMPORARY TABLESPACE tt (idempotent)
#
# SAFETY: never DROPs a tempfile/tablespace (T3 -> references/runbooks.md#drop-tempfile).
# Args: -Name NAME -Op OP [-TempfileSpec SPEC] [-Tag TAG] [-FileId N] [-Next 256M]
#       [-Max 32G|UNLIMITED] [-Keep 1G] [--execute|--dry-run]
# Secrets: wallet only. Stable across Oracle 19c & 23ai EE.

[CmdletBinding()]
param(
    [string]$Name,
    [ValidateSet('info','addfile','autoextend','shrink','setdefault')][string]$Op = 'info',
    [string]$TempfileSpec,
    [string]$Tag,
    [int]$FileId,
    [string]$Next,
    [string]$Max,
    [string]$Keep,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill   = 'storage'
$Task    = 'temp-manage'
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$Runbook = 'references/runbooks.md#drop-tempfile'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-SizeStr { param([string]$V) return ($V -match '^[0-9]+[KMGTkmgt]$') }
function Test-SizeUnl { param([string]$V) return (($V -and $V.ToUpper() -eq 'UNLIMITED') -or (Test-SizeStr $V)) }

# ---- validate identifier ----
if (-not $Name) {
    [Console]::Error.WriteLine('ERROR: -Name (temporary tablespace) is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
    exit $script:EX_USAGE
}
if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid tablespace identifier.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid tablespace name'
    exit $script:EX_USAGE
}

# ---- op-specific validation ----
switch ($Op) {
    'addfile' {
        if (-not $TempfileSpec) {
            [Console]::Error.WriteLine('ERROR: -Op addfile needs -TempfileSpec (e.g. "''+TEMP'' SIZE 4G AUTOEXTEND ON NEXT 256M MAXSIZE 32G").')
            exit $script:EX_USAGE
        }
        try { Assert-NoPlaintextSecret -Args @($TempfileSpec, $Tag) }
        catch {
            Write-LogEvent -Skill $Skill -Task $Task -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in tempfile spec'
            exit $script:EX_SECRET
        }
    }
    'autoextend' {
        if ($FileId -le 0) { [Console]::Error.WriteLine('ERROR: -Op autoextend needs positive -FileId.'); exit $script:EX_USAGE }
        if (-not (Test-SizeStr $Next) -or -not (Test-SizeUnl $Max)) {
            [Console]::Error.WriteLine('ERROR: -Op autoextend needs -Next (e.g. 256M) and -Max (e.g. 32G|UNLIMITED).'); exit $script:EX_USAGE
        }
    }
    'shrink' {
        if (-not (Test-SizeStr $Keep)) { [Console]::Error.WriteLine('ERROR: -Op shrink needs -Keep SIZE (e.g. 1G).'); exit $script:EX_USAGE }
    }
}

# Banner + tier
if ($Op -eq 'info') { $Tier = 'T1'; Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'temp tablespace info (read-only)' }
else { $Tier = 'T2'; Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "temp $Op ; --dry-run default ; --execute to act" }
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

$OpU   = $Op.ToUpper()
$NameU = $Name.ToUpper()
function Build-Defines([string]$EffOp) {
    $spec = if ($TempfileSpec) { $TempfileSpec } else { '' }
    $tg   = if ($Tag) { $Tag } else { '' }
    $fid  = if ($FileId) { $FileId } else { 0 }
    $nx   = if ($Next) { $Next } else { '256M' }
    $mx   = if ($Max)  { $Max }  else { 'UNLIMITED' }
    $kp   = if ($Keep) { $Keep } else { '1G' }
@"
DEFINE TT_NAME=$Name
DEFINE TT_OP=$EffOp
DEFINE TF_SPEC=$spec
DEFINE TF_TAG=$tg
DEFINE TF_ID=$fid
DEFINE AE_NEXT=$nx
DEFINE AE_MAX=$mx
DEFINE SHRINK_KEEP=$kp
@$SqlDir/temp_manage.sql
"@
}

# ---- precheck: connection reachable + temp tablespace exists (anchored exact match) ----
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "temp tablespace $Name exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL temp_ts=' || tablespace_name FROM dba_tablespaces WHERE tablespace_name=UPPER('$Name') AND contents='TEMPORARY';" | Out-String)
    if ($out -notmatch "(?m)^KEYVAL temp_ts=$([regex]::Escape($NameU))\s*$") { throw 'temp tablespace not found' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

# ---- INFO (read-only): runs now, even in dry-run ----
if ($Op -eq 'info') {
    Connect-Db -Skill $Skill -Task $Task -Sql (Build-Defines 'INFO') | Out-Null
    Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Extra @{ name = $Name } -Msg 'temp info reported'
    exit $script:EX_OK
}

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would $Op on temp tablespace '$Name' via SQLcl (dba_ai_conn) -----")
    switch ($Op) {
        'addfile'    { [Console]::Error.WriteLine("  ALTER TABLESPACE ""$Name"" ADD TEMPFILE $TempfileSpec (idempotent via tag '$(if($Tag){$Tag}else{'none'})')") }
        'autoextend' { [Console]::Error.WriteLine("  ALTER DATABASE TEMPFILE <id=$FileId> AUTOEXTEND ON NEXT $Next MAXSIZE $Max") }
        'shrink'     { [Console]::Error.WriteLine("  ALTER TABLESPACE ""$Name"" SHRINK SPACE KEEP $Keep (reclaims UNUSED temp; reversible)") }
        'setdefault' { [Console]::Error.WriteLine("  ALTER DATABASE DEFAULT TEMPORARY TABLESPACE ""$Name"" (idempotent)") }
    }
    [Console]::Error.WriteLine("  (DROP of a tempfile/tablespace is NOT done here; that is T3 - see $Runbook.)")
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
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ name = $Name; op = $Op } -Msg 'already at target; idempotent no-op'
    exit $script:EX_OK
}

# ---- postcheck ----
if ($Op -eq 'setdefault') {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Name is the default temporary tablespace" -ScriptBlock {
        $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL default_temp_ts=' || property_value FROM database_properties WHERE property_name='DEFAULT_TEMP_TABLESPACE';" | Out-String)
        if ($o -notmatch "(?m)^KEYVAL default_temp_ts=$([regex]::Escape($NameU))\s*$") { throw 'default temp TS not set' }
    }
} else {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "temp tablespace $Name has >=1 tempfile" -ScriptBlock {
        $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF FEEDBACK OFF PAGESIZE 0`nSELECT 'KEYVAL tempfiles=' || TO_CHAR(COUNT(*)) FROM dba_temp_files WHERE tablespace_name=UPPER('$Name');" | Out-String)
        if ($o -notmatch 'KEYVAL tempfiles=[1-9][0-9]*') { throw 'no tempfiles after op' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key "temp_$Op" -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; op = $Op } -Msg "temp $Op applied and verified"
exit $script:EX_OK
