<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | enable/disable the auto optimizer stats autotask ; --dry-run default ; --execute to act

.DESCRIPTION
  Toggle the "auto optimizer stats collection" autotask client for Oracle 19c & 23ai,
  EE, single_instance / Data Guard. Behaviour-equivalent to autotask_stats_set.sh.
  THIS WRAPPER is the only sanctioned entry point — never @ sql/autotask_stats_set.sql
  directly.

  REVERSIBLE: re-run with the opposite -State to flip back. DISABLE stops automatic
  stats gathering, so this is gated at T2: --dry-run is the DEFAULT (previews
  current-vs-desired state, noop if already in state); --execute is required to change it.

  In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
  no plaintext credentials.

.PARAMETER State    ENABLE or DISABLE (required).
.PARAMETER Execute  Actually toggle. Without it, dry-run preview only.

.EXAMPLE
  .\autotask_stats_set.ps1 -State ENABLE
  .\autotask_stats_set.ps1 -State DISABLE --execute
#>
[CmdletBinding()]
param(
    [ValidateSet('ENABLE','DISABLE')][string]$State,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill  = 'performance-tuning'
$Task   = 'autotask-stats-set'
$Tier   = 'T2'
$Client = 'auto optimizer stats collection'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir  = Join-Path $PSScriptRoot '../sql'
$SqlFile = Join-Path $SqlDir 'autotask_stats_set.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 |
        ForEach-Object { $_ -replace '^#\s?','' -replace '^\s*<#','' -replace '^\s*#>','' }
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "set auto-stats autotask state=$State ; --dry-run default ; --execute to act"

if (-not $State) {
    [Console]::Error.WriteLine('ERROR: -State must be ENABLE or DISABLE.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing state'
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

$want = if ($State -eq 'DISABLE') { 'DISABLED' } else { 'ENABLED' }
function Get-Current {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SET HEADING OFF`nSET FEEDBACK OFF`nSET PAGESIZE 0`nSELECT status FROM dba_autotask_client WHERE client_name='$Client';" | Out-String)
    $m = [regex]::Match($out, 'ENABLED|DISABLED')
    if ($m.Success) { return $m.Value }
    return 'UNKNOWN'
}

# ----------------------------- DRY-RUN (default) ---------------------------
if ($script:ODB_DRY_RUN) {
    $cur = Get-Current
    [Console]::Error.WriteLine("[dry-run] current autotask status: $cur ; desired: $want")
    if ($cur -eq $want) {
        [Console]::Error.WriteLine('[dry-run] already in desired state -> would NOOP.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ state = $State; current = $cur } -Msg "dry-run: already $want; would noop"
    } else {
        [Console]::Error.WriteLine("[dry-run] WOULD call DBMS_AUTO_TASK_ADMIN.$State(client_name=>'$Client'). Re-run with --execute.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ state = $State; current = $cur } -Msg 'dry-run preview; --execute to toggle'
    }
    exit $script:EX_OK
}

# ----------------------------- EXECUTE -------------------------------------
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;' | Out-String)
    if ($out -notmatch '1') { throw 'probe failed' }
}
if ($pc -ne $script:EX_OK) { exit $pc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ state = $State } -Msg 'setting auto-stats autotask state'

$report = (Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE AUTOSTATS_STATE=$State`n@$SqlFile" | Out-String)
Write-Output $report
if ($report -match '(?i)ORA-\d{5}' -and $report -notmatch '(?i)autotask_stats_set\.sql complete') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; state = $State } -Msg 'autotask_stats_set.sql failed'
    exit $script:EX_GENERAL
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "autotask status now $want" -ScriptBlock {
    if ((Get-Current) -ne $want) { throw "status not $want" }
}
if ($post -ne $script:EX_OK) { exit $post }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ state = $State; result = $want } -Msg 'auto-stats autotask set; status verified'
exit $script:EX_OK
