# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Privilege analysis — CAPTURE control half (L2). Creates+enables (start) or
# disables+generates results (stop) a DBMS_PRIVILEGE_CAPTURE policy via
# sql/privilege_capture_manage.sql through the SQLcl saved connection dba_ai_conn.
# Behaviour-equivalent to privilege_analysis.sh. A capture grants/revokes NOTHING, so
# it is reversible (stop disables) and idempotent. Acting on the UNUSED list is
# operator-driven (runbook #priv-analysis). 19c & 23ai EE.
#
#   --dry-run (DEFAULT) prints captures + intended START/STOP; changes nothing.
#   --execute           applies it, then verifies via dba_priv_captures.
#
# Usage:
#   privilege_analysis.ps1 -Action start -Capture APP_LEAST_PRIV [--execute]
#   privilege_analysis.ps1 -Action stop  -Capture APP_LEAST_PRIV [--execute]

[CmdletBinding()]
param(
    [ValidateSet('start', 'stop')][string]$Action = 'start',
    [string]$Capture = 'APP_LEAST_PRIV',
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'security'
$Task  = 'privilege-analysis'
$Tier  = 'T2'

$SqlDir    = Join-Path $PSScriptRoot '../sql'
$ManageSql = Join-Path $SqlDir 'privilege_capture_manage.sql'

foreach ($a in $Rest) { if ($a -in @('-h', '--help')) {
    Write-Output 'Usage: privilege_analysis.ps1 -Action start|stop -Capture NAME [--dry-run|--execute]'
    exit $script:EX_OK
} }

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'start/stop privilege-analysis capture ; --dry-run default, --execute to act'
Require-DryRun -Argv $Rest | Out-Null

if ($Capture -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid capture name'
    exit $script:EX_USAGE
}
$CapAction = $Action.ToUpper()

function Get-Captures { Connect-Db -Skill $Skill -Task $Task -Sql "SELECT name||' '||type||' enabled='||enabled FROM dba_priv_captures ORDER BY name;" }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] CURRENT privilege-analysis captures:')
    try { Get-Captures | ForEach-Object { Write-Output $_ } } catch {}
    [Console]::Error.WriteLine("[dry-run] WOULD run: $CapAction capture '$Capture'")
    [Console]::Error.WriteLine('          (idempotent: start on already-enabled = no-op; stop regenerates results)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ capture = $Capture; action = $CapAction } -Msg 'dry-run preview; --execute to apply'
    exit $script:EX_OK
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$out = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE CAP_NAME=$Capture`nDEFINE CAP_ACTION=$CapAction`n@$ManageSql"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
($out | Out-String) | ForEach-Object { Write-Output $_ }
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc; capture = $Capture; action = $CapAction } -Msg 'capture management failed'
    exit $script:EX_GENERAL
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "capture $Capture ${CapAction}ed" -ScriptBlock {
    $s = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 'CAP '||name||' '||enabled FROM dba_priv_captures WHERE name=UPPER('$Capture');" | Out-String)
    if ($CapAction -eq 'START') {
        if ($s -notmatch "CAP $Capture\s+.*YES") { throw 'not enabled' }
    } else {
        if ($s -match "CAP $Capture\s+.*YES") { throw 'still enabled' }
    }
}
if ($qc -ne 0) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'privilege_capture_changed' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ capture = $Capture; action = $CapAction } -Msg 'privilege-analysis capture state ensured (rollback: run the opposite -Action)'
exit $script:EX_OK
