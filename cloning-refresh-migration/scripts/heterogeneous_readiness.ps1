# TIER: T1 | OBSERVE | read-only heterogeneous-migration readiness (non-Oracle source/target)
#
# Heterogeneous migration READINESS driver (non-Oracle <-> Oracle) for Oracle 19c &
# 23ai, EE, single_instance / Data Guard, on-prem. Behaviour-equivalent to
# heterogeneous_readiness.sh.
#
# What it does (READ-ONLY):
#   * In-DB: runs sql/heterogeneous_gateway_check.sql (gateway DB link exists + live probe).
#   * OS-side: best-effort display of the gateway init file and listener HS entries.
#   * Emits a PASS/FAIL summary used BEFORE the TIER-3 heterogeneous migration runbook
#     (references/runbooks.md#heterogeneous).
#
# The actual data movement, GoldenGate setup, schema conversion, and cutover are
# DESTRUCTIVE/structural and live in the runbook - NOT here.
#
# Read-only (T1): no --execute / dry-run gate.
#
# Credentials: in-DB checks run through the SQLcl saved wallet connection dba_ai_conn.
#
# Usage:
#   .\heterogeneous_readiness.ps1 -DbLink PGSRC
#   .\heterogeneous_readiness.ps1 -DbLink MSSQL_FIN -GatewayInit C:\oracle\dg4msql\admin\initDG4MSQL.ora
#
# Exit codes: 0 ok (PASS), 2 usage, 3 precheck (gateway NOT ready), 4 connect.

[CmdletBinding()]
param(
    [string]$DbLink,
    [string]$GatewayInit,
    [string]$TnsAdmin,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'hetero-readiness'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'heterogeneous gateway readiness ; read-only'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if (-not $DbLink) {
    [Console]::Error.WriteLine('ERROR: -DbLink NAME is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -DbLink'
    exit $script:EX_USAGE
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ dblink = $DbLink } -Msg 'starting heterogeneous gateway readiness'

# 1. OS-side: gateway init file (redacted) - informational.
if ($GatewayInit) {
    if (Test-Path -LiteralPath $GatewayInit) {
        [Console]::Error.WriteLine("----- gateway init file: $GatewayInit -----")
        (Get-Content -LiteralPath $GatewayInit | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }
    } else {
        [Console]::Error.WriteLine("WARN: gateway init file not readable: $GatewayInit")
    }
}

# 2. OS-side: listener.ora HS/dg4 entries - informational.
if ($TnsAdmin) {
    $lst = Join-Path $TnsAdmin 'listener.ora'
    if (Test-Path -LiteralPath $lst) {
        [Console]::Error.WriteLine("----- listener.ora HS/dg4 entries: $lst -----")
        (Select-String -LiteralPath $lst -Pattern 'dg4|hsodbc|PROGRAM|SID_NAME|GLOBAL_DBNAME' -AllMatches |
            ForEach-Object { $_.Line } | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }
    }
}

# 3. In-DB: gateway DB link existence + live probe (hard gate: exit 3 if not ready).
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "gateway link $DbLink reachable" -ScriptBlock {
    $sql = "DEFINE DBLINK=$DbLink`n@$SqlDir/heterogeneous_gateway_check.sql"
    $crc = Connect-Db -Skill $Skill -Task $Task -Sql $sql
    if ($crc -ne $script:EX_OK) { throw "hetero check rc=$crc" }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine("RESULT: FAIL - gateway link '$DbLink' missing or probe failed (see above).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_PRECHECK; dblink = $DbLink } -Msg 'heterogeneous readiness FAILED'
    exit $rc
}

[Console]::Error.WriteLine("RESULT: PASS - gateway link '$DbLink' answered the probe.")
[Console]::Error.WriteLine('        Proceed with references/runbooks.md#heterogeneous for the migration plan.')
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'hetero_ready' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ dblink = $DbLink } -Msg 'heterogeneous readiness PASSED'
exit $script:EX_OK
