<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | activate an EXISTING in-DB DBRM plan ; --dry-run default ; --execute to act

.DESCRIPTION
  Behaviour-equivalent to dbrm_plan_apply.sh. Activates an existing Database Resource
  Manager (DBRM) consumer-group plan via ALTER SYSTEM SET RESOURCE_MANAGER_PLAN. On
  Exadata the in-DB DBRM plan's consumer-group shares are honoured by the storage cells,
  so this is the in-DB half of IORM. REVERSIBLE: only switches WHICH plan is active; never
  creates/alters/drops plan definitions. The previous plan name is printed for rollback.

  Idempotent: requested plan already active -> no-op. Plan does not exist -> blocked
  (creating/altering plan definitions is T3 -> #iorm-config).

  Mechanism: sqlcl-mcp via sql/dbrm_plan_apply.sql through dba_ai_conn (wallet). No SYSDBA,
  no plaintext creds.

.PARAMETER Plan      DBRM plan name to activate (empty -> report-only).
.PARAMETER Execute   run the activation (default is dry-run preview).
.PARAMETER DryRun    explicit preview (default).
#>
# TIER: T2 | REVERSIBLE | activate existing DBRM plan ; --dry-run default ; --execute to act
[CmdletBinding()]
param(
    [string]$Plan = '',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill   = 'exadata'
$Task    = 'dbrm-plan-apply-l3'
$Tier    = 'T2'
$Runbook = 'references/runbooks.md#iorm-config'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'dbrm_plan_apply.sql'

if ($Help) {
    Write-Host 'Usage: dbrm_plan_apply.ps1 -Plan EXADATA_DAY_PLAN [--execute]'
    Write-Host '  --dry-run (DEFAULT) report current plan + existence; change nothing.'
    Write-Host '  --execute           activate the plan (idempotent: already-active -> no-op).'
    Write-Host '  Creating/altering a DBRM plan DEFINITION is TIER 3: references\runbooks.md#iorm-config'
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'activate existing DBRM plan ; --dry-run default ; --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Plan -and ($Plan -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$')) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg "invalid DBRM plan name: $Plan"
    exit $script:EX_USAGE
}

function Invoke-PlanSql {
    # Routed through Connect-Db; pass the plan as &1. Returns Connect-Db output.
    $sql = "DEFINE 1=`"$Plan`"`n@$SqlFile"
    Connect-Db -Skill $Skill -Task $Task -Sql $sql
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Requested DBRM plan: '$($Plan)'")
    [Console]::Error.WriteLine("[dry-run] Would run (idempotent): ALTER SYSTEM SET RESOURCE_MANAGER_PLAN='$Plan'")
    [Console]::Error.WriteLine('[dry-run] Reporting current plan only; NOTHING is changed.')
    [Console]::Error.WriteLine("[dry-run] NOTE: creating/altering a DBRM plan DEFINITION is TIER 3: see $Runbook")
    $pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
        if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
    }
    if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }
    Connect-Db -Skill $Skill -Task $Task -Sql "SELECT NVL((SELECT name FROM v`$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1),'NONE') AS current_top_plan FROM dual;" | Out-Null
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ plan = $(if ($Plan) { $Plan } else { 'none' }) } -Msg 'dry-run: reported current DBRM plan; no activation'
    exit $script:EX_OK
}

# --execute
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ plan = $(if ($Plan) { $Plan } else { 'none' }) } -Msg 'activating DBRM plan (idempotent; already-active -> noop)'

$out = Invoke-PlanSql
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc; plan = $(if ($Plan) { $Plan } else { 'none' }) } -Msg 'DBRM plan activation failed'
    exit $rc
}

if ($outText -match 'dbrm_apply_outcome=blocked') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome blocked `
        -Extra @{ plan = $(if ($Plan) { $Plan } else { 'none' }) } -Msg "plan not found; create it first (T3 $Runbook)"
    exit $script:EX_PRECHECK
}

if ($Plan) {
    $post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "DBRM plan $Plan active" -ScriptBlock {
        $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT NVL((SELECT name FROM v`$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1),'NONE') FROM dual;" | Out-String)
        if ($o -notmatch [regex]::Escape($Plan)) { throw 'plan not active after apply' }
    }
    if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'dbrm_plan_applied' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ plan = $(if ($Plan) { $Plan } else { 'none' }) } -Msg 'DBRM plan activation complete (reversible: re-activate the previous plan to roll back)'
exit $script:EX_OK
