<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | terminate ONE blocking/runaway session ; --dry-run default ; --execute to act

.DESCRIPTION
  Kill / disconnect ONE Oracle session for Oracle 19c & 23ai, EE,
  single_instance / Data Guard. Behaviour-equivalent to kill_session.sh. THIS WRAPPER
  is the only sanctioned entry point — never @ sql/kill_session.sql directly.

  "Reversible": killing a session ROLLS BACK its uncommitted work and the app can
  reconnect/retry — committed data is untouched. Gated at T2: --dry-run is the DEFAULT
  (previews the exact SID,SERIAL#,username it WOULD kill and exits noop); --execute is
  required to actually issue ALTER SYSTEM KILL/DISCONNECT.

  In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
  no plaintext credentials.

.PARAMETER Sid       Target session SID (integer, required).
.PARAMETER Serial    Target session SERIAL# (integer, required).
.PARAMETER Mode      IMMEDIATE (default, ALTER SYSTEM KILL) or MARK (ALTER SYSTEM DISCONNECT).
.PARAMETER Execute   Actually kill. Without it, dry-run preview only.

.EXAMPLE
  .\kill_session.ps1 -Sid 123 -Serial 45678
  .\kill_session.ps1 -Sid 123 -Serial 45678 -Mode MARK --execute
#>
[CmdletBinding()]
param(
    [int]$Sid,
    [int]$Serial,
    [ValidateSet('IMMEDIATE','MARK')][string]$Mode = 'IMMEDIATE',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill   = 'performance-tuning'
$Task    = 'kill-session'
$Tier    = 'T2'
$Runbook = 'references/runbooks.md#kill-session-escalation'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$SqlFile = Join-Path $SqlDir 'kill_session.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' -replace '^\s*<#','' -replace '^\s*#>','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "kill session sid=$Sid serial=$Serial mode=$Mode ; --dry-run default ; --execute to act"

if ($Sid -le 0) {
    [Console]::Error.WriteLine('ERROR: -Sid must be a positive integer.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Sid'
    exit $script:EX_USAGE
}
if ($Serial -le 0) {
    [Console]::Error.WriteLine('ERROR: -Serial must be a positive integer.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Serial'
    exit $script:EX_USAGE
}
if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

# Read-only target lookup. Emits COUNT|USERNAME|STATUS for matching live USER session(s).
$targetSql = @"
SET HEADING OFF
SET FEEDBACK OFF
SET PAGESIZE 0
SELECT COUNT(*)||'|'||NVL(MAX(username),'(none)')||'|'||NVL(MAX(status),'(none)')
FROM v`$session
WHERE sid=$Sid AND serial#=$Serial AND type='USER';
"@

function Get-Target {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql $targetSql | Out-String)
    $m = [regex]::Match($out, '(?m)^\s*(\d+)\|([^\|]*)\|(.*)$')
    if ($m.Success) {
        return [pscustomobject]@{ Count = [int]$m.Groups[1].Value; User = $m.Groups[2].Value.Trim(); Status = $m.Groups[3].Value.Trim() }
    }
    return [pscustomobject]@{ Count = 0; User = '(none)'; Status = '(none)' }
}

# ----------------------------- DRY-RUN (default) ---------------------------
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] resolving target session sid=$Sid serial=$Serial (mode=$Mode) -----")
    $t = Get-Target
    if ($t.Count -eq 0) {
        [Console]::Error.WriteLine("[dry-run] NO live USER session matches sid=$Sid serial=$Serial (already gone or SID reused). Would NOOP.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ sid = $Sid; serial = $Serial } -Msg 'dry-run: no matching live USER session; would noop'
        exit $script:EX_OK
    }
    if ($Mode -eq 'MARK') {
        [Console]::Error.WriteLine("[dry-run] WOULD issue: ALTER SYSTEM DISCONNECT SESSION '$Sid,$Serial' IMMEDIATE")
    } else {
        [Console]::Error.WriteLine("[dry-run] WOULD issue: ALTER SYSTEM KILL SESSION '$Sid,$Serial' IMMEDIATE")
    }
    [Console]::Error.WriteLine("[dry-run] target user=$($t.User) (mode=$Mode). Re-run with --execute to terminate it.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ sid = $Sid; serial = $Serial; user = $t.User; mode = $Mode } -Msg 'dry-run preview; --execute to kill'
    exit $script:EX_OK
}

# ----------------------------- EXECUTE -------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "exactly one live USER session sid=$Sid serial=$Serial" -ScriptBlock {
    $t = Get-Target
    if ($t.Count -ne 1) { throw "expected exactly 1 live USER session, found $($t.Count)" }
}
if ($pc -ne $script:EX_OK) {
    [Console]::Error.WriteLine("ERROR: precheck did not find exactly one live USER session for sid=$Sid serial=$Serial.")
    exit $script:EX_PRECHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ sid = $Sid; serial = $Serial; mode = $Mode } -Msg 'killing session'

$sql = "DEFINE K_SID=$Sid`nDEFINE K_SERIAL=$Serial`nDEFINE K_MODE=$Mode`n@$SqlFile"
$report = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
Write-Output $report
if ($report -match '(?i)ORA-\d{5}' -and $report -notmatch '(?i)kill_session\.sql complete') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; sid = $Sid; serial = $Serial } -Msg 'kill_session.sql failed'
    exit $script:EX_GENERAL
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "session sid=$Sid serial=$Serial KILLED/GONE" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF`nSET FEEDBACK OFF`nSET PAGESIZE 0`nSELECT 'STILL_ACTIVE' FROM v`$session WHERE sid=$Sid AND serial#=$Serial AND status NOT IN ('KILLED');" | Out-String)
    if ($out -match 'STILL_ACTIVE') { throw 'session still active' }
}
if ($post -ne $script:EX_OK) {
    [Console]::Error.WriteLine("WARN: session may still be active (PMON may still be cleaning up). See runbook: $Runbook")
    exit $script:EX_POSTCHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ sid = $Sid; serial = $Serial; mode = $Mode } -Msg 'session terminated (KILLED/GONE)'
exit $script:EX_OK
