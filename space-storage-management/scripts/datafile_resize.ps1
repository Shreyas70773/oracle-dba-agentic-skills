<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | resize-UP / manage autoextend on a datafile or tempfile ; -DryRun preview (default) ; -Execute to act

.DESCRIPTION
  Datafile resize / autoextend management (L1, T2). Wraps sql/datafile_resize.sql via
  the SQLcl MCP saved connection dba_ai_conn (wallet-backed). Behaviour-equivalent to
  datafile_resize.sh. GROW-ONLY: shrinking a datafile is destructive/structural -> T3
  runbook (runbooks.md#datafile-segment-shrink). Idempotent. -DryRun is DEFAULT.

.PARAMETER Kind     data | temp
.PARAMETER FileId   Numeric file_id to operate on.
.PARAMETER Op       resize | autoextend | info
.PARAMETER Size     Target absolute size for resize, e.g. 20G.
.PARAMETER Mode     on | off (autoextend).
.PARAMETER Next     Autoextend increment, e.g. 256M.
.PARAMETER Max      Autoextend maxsize, e.g. 32G or UNLIMITED.
.PARAMETER Execute  Perform the change (default preview only).
.PARAMETER DryRun   Force preview (default).
#>
# TIER: T2 | REVERSIBLE | datafile/tempfile resize-up + autoextend management
[CmdletBinding()]
param(
    [ValidateSet('data','temp')][string]$Kind = 'data',
    [Parameter(Mandatory)][int]$FileId,
    [Parameter(Mandatory)][ValidateSet('resize','autoextend','info')][string]$Op,
    [string]$Size,
    [ValidateSet('on','off')][string]$Mode = 'on',
    [string]$Next,
    [string]$Max,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill   = 'storage'
$Task    = 'datafile-resize-l1'
$Tier    = 'T2'
$SqlDir  = (Resolve-Path "$PSScriptRoot/../sql").Path
$Runbook = 'references/runbooks.md#datafile-segment-shrink'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

if ($Help) { Write-Host 'Usage: datafile_resize.ps1 -Kind data|temp -FileId N -Op resize|autoextend|info [-Size 20G] [-Mode on|off] [-Next 256M] [-Max 32G] [-Execute]'; exit $script:EX_OK }

if ($Op -eq 'resize' -and -not $Size) { Write-Host 'ERROR: -Op resize needs -Size'; exit $script:EX_USAGE }
if ($Op -eq 'autoextend' -and $Mode -eq 'on' -and (-not $Next -or -not $Max)) { Write-Host 'ERROR: -Op autoextend -Mode on needs -Next and -Max'; exit $script:EX_USAGE }
foreach ($v in @($Size, $Next)) { if ($v -and ($v -notmatch '(?i)^[0-9]+[KMGT]$')) { Write-Host "ERROR: bad size token '$v'"; exit $script:EX_USAGE } }
if ($Max -and ($Max -notmatch '(?i)^([0-9]+[KMGT]|UNLIMITED)$')) { Write-Host "ERROR: bad -Max '$Max'"; exit $script:EX_USAGE }

Write-Banner -Tier $Tier -Class REVERSIBLE -Note "datafile $Op (kind=$Kind id=$FileId)"
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$DfKind = $Kind.ToUpper()
$DfOp   = $Op.ToUpper()
$AeMode = $Mode.ToUpper()

function Build-Payload([string]$EffOp) {
    $sz = if ($Size) { $Size } else { '0K' }
    $nx = if ($Next) { $Next } else { '256M' }
    $mx = if ($Max)  { $Max }  else { 'UNLIMITED' }
@"
DEFINE DF_KIND = $DfKind
DEFINE DF_ID   = $FileId
DEFINE DF_OP   = $EffOp
DEFINE DF_SIZE = $sz
DEFINE AE_MODE = $AeMode
DEFINE AE_NEXT = $nx
DEFINE AE_MAX  = $mx
@$SqlDir/datafile_resize.sql
"@
}

$view = if ($Kind -eq 'temp') { 'dba_temp_files' } else { 'dba_data_files' }

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "dba_ai_conn reachable + file_id $FileId in $view" -ScriptBlock {
    $out = @(Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 1 FROM $view WHERE file_id=$FileId;")
    if ($out[-1] -ne $script:EX_OK) { throw "connect failed rc=$($out[-1])" }
    if (-not (($out -join "`n") -match '\b1\b')) { throw "file_id $FileId not found" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

if ($Op -eq 'info') {
    Connect-Db -Skill $Skill -Task $Task -Sql (Build-Payload 'INFO') | Out-Null
    Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome ok -Extra @{ kind = $Kind; file_id = $FileId } -Msg 'info report'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    Connect-Db -Skill $Skill -Task $Task -Sql (Build-Payload 'INFO') | Out-Null
    [Console]::Error.WriteLine("[dry-run] Would $Op $Kind file_id $FileId via SQLcl (dba_ai_conn).")
    [Console]::Error.WriteLine("  resize -> grow-only; autoextend -> mode=$Mode next=$Next max=$Max")
    [Console]::Error.WriteLine("  (Shrinking a datafile is NOT done here; that is T3 - see $Runbook.)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ kind = $Kind; file_id = $FileId; op = $Op } -Msg 'preview only; -Execute to act'
    exit $script:EX_OK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ kind = $Kind; file_id = $FileId; op = $Op } -Msg "applying $Op"
$out = @(Connect-Db -Skill $Skill -Task $Task -Sql (Build-Payload $DfOp))
$rc  = $out[-1]
$text = ($out[0..($out.Count-2)] -join "`n")
Write-Output $text
if ($rc -ne $script:EX_OK) { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg "$Op failed"; exit $rc }
if ($text -match '(?im)^NOOP:') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ kind = $Kind; file_id = $FileId; op = $Op } -Msg 'already at target; idempotent no-op'
    exit $script:EX_OK
}

if ($Op -eq 'resize') {
    $u = $Size.Substring($Size.Length-1).ToUpper()
    $n = [int64]($Size.Substring(0, $Size.Length-1))
    $mult = switch ($u) { 'K' {1024} 'M' {1048576} 'G' {1073741824} 'T' {1099511627776} default {1} }
    $want = $n * $mult
    $pcOut = @(Connect-Db -Skill $Skill -Task $Task -Sql "SELECT CASE WHEN bytes>=$want THEN 1 ELSE 0 END FROM $view WHERE file_id=$FileId;")
    if (-not (($pcOut -join "`n") -match '\b1\b')) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'file not at target size after resize'
        exit $script:EX_POSTCHECK
    }
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ kind = $Kind; file_id = $FileId; op = $Op } -Msg "$Op complete"
exit $script:EX_OK
