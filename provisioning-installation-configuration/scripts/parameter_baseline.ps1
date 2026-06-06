# TIER: T1/T2 | OBSERVE+REVERSIBLE | check=T1 read-only ; apply=T2 (--dry-run default ; --execute)
#
# Parameter baseline standardization across a fleet (L3) for Oracle 19c & 23ai, EE.
# Behaviour-equivalent to parameter_baseline.sh. In-DB via SQLcl MCP-saved dba_ai_conn
# (wallet). mechanism: sqlcl-mcp.
#
# Reads a BASELINE MANIFEST (one `name=value[:scope]` per line; # comments allowed;
# scope optional, default BOTH) and either:
#   check   (T1) reports drift vs baseline (sql/parameter_baseline_check.sql).
#   apply   (T2) brings each drifting parameter to baseline via the idempotent setter
#           (sql/spfile_parameter_set.sql). Already-matching params no-op.
#
# STATIC parameters are SET in SCOPE=SPFILE only with a NOTE; this script NEVER bounces
# the instance (a bounce is a T3 runbook action). Idempotent + reversible (each setter
# prints the prior value; keep the pre-apply check output as your fleet rollback record).
#
# Secrets: wallet only. Manifest holds NO secrets; credential-looking values rejected.
#
# Usage:
#   .\parameter_baseline.ps1 check -Manifest references\parameter_baseline.example.conf
#   .\parameter_baseline.ps1 apply -Manifest references\parameter_baseline.example.conf --execute
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Manifest,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'provisioning'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

$StaticHint = @('processes','sga_max_size','db_block_size','db_files','log_buffer','audit_trail',
                'compatible','db_recovery_file_dest','enable_pluggable_database','cluster_database',
                'use_large_pages','memory_max_target')

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 25 | ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) { Show-Usage; if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK } }
if ($Subcommand -notin @('check','apply')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected check|apply).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

if (-not $Manifest -or -not (Test-Path -LiteralPath $Manifest)) {
    [Console]::Error.WriteLine('ERROR: -Manifest <file> is required and must exist.')
    Write-LogEvent -Skill $Skill -Task "param-baseline-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/unreadable manifest'
    exit $script:EX_USAGE
}

# Parse manifest into ordered records, validating each line.
$params = New-Object System.Collections.Generic.List[object]
foreach ($raw in Get-Content -LiteralPath $Manifest) {
    $line = ($raw -replace '#.*$', '').Trim()
    if (-not $line) { continue }
    if ($line -notmatch '=') { continue }
    $name = ($line -split '=', 2)[0].Trim().ToLower()
    $rest = ($line -split '=', 2)[1].Trim()
    $scope = 'BOTH'
    # Split a trailing :scope ONLY when the suffix is a valid scope keyword, so values
    # that legitimately contain a colon (e.g. a Windows path 'C:\fra') are not corrupted.
    if ($rest -match ':') {
        $maybeScope = ($rest -split ':')[-1].Trim().ToUpper()
        if ($maybeScope -in @('BOTH','SPFILE','MEMORY')) {
            $scope = $maybeScope
            $rest = ($rest -replace ':[^:]*$', '').Trim()
        }
    }
    if ($name -notmatch '^[a-z][a-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: invalid parameter name in manifest: '$name'.")
        Write-LogEvent -Skill $Skill -Task "param-baseline-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad manifest name'
        exit $script:EX_USAGE
    }
    if ($rest -match '.+/.+@' -or $rest -match '(?i)password=') {
        [Console]::Error.WriteLine("ERROR: credential-looking value for '$name' rejected (wallet only).")
        Write-LogEvent -Skill $Skill -Task "param-baseline-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext value in manifest'
        exit $script:EX_SECRET
    }
    $params.Add([pscustomobject]@{ Name = $name; Value = $rest; Scope = $scope })
}

if ($params.Count -eq 0) {
    [Console]::Error.WriteLine('ERROR: manifest contained no parameter lines.')
    Write-LogEvent -Skill $Skill -Task "param-baseline-$Subcommand" -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'empty manifest'
    exit $script:EX_USAGE
}

$BaselineCsv = ($params | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '|'

# ============================ CHECK (T1) ===================================
if ($Subcommand -eq 'check') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'parameter baseline drift report (read-only)'
    $rc = @(Connect-Db -Skill $Skill -Task 'param-baseline-check' -Sql "DEFINE BASELINE_CSV=$BaselineCsv`n@$SqlDir/parameter_baseline_check.sql")[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'param-baseline-check' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ params = $params.Count } -Msg 'baseline drift reported'
    exit $script:EX_OK
}

# ============================ APPLY (T2) ===================================
$Tier = 'T2'; $Task = 'param-baseline-apply'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "apply parameter baseline ($($params.Count) params) ; --dry-run default ; --execute to act"

[Console]::Error.WriteLine('----- pre-apply drift report -----')
try { Connect-Db -Skill $Skill -Task 'param-baseline-check' -Sql "DEFINE BASELINE_CSV=$BaselineCsv`n@$SqlDir/parameter_baseline_check.sql" | Out-Null } catch { }

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would set the following parameters via spfile_parameter_set.sql -----')
    foreach ($p in $params) {
        $note = if ($StaticHint -contains $p.Name) { ' (STATIC: SCOPE=SPFILE; restart required, not done here)' } else { '' }
        [Console]::Error.WriteLine("  ALTER SYSTEM SET $($p.Name) = $($p.Value) SCOPE=$($p.Scope)$note")
    }
    [Console]::Error.WriteLine('(idempotent: parameters already at baseline are no-ops)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ params = $params.Count } -Msg 'dry-run preview; --execute to apply baseline'
    exit $script:EX_OK
}

$failed = 0
foreach ($p in $params) {
    $scope = $p.Scope
    if ($StaticHint -contains $p.Name) {
        [Console]::Error.WriteLine("NOTE: '$($p.Name)' is STATIC; setting SCOPE=SPFILE only (restart required to take effect; not done here).")
        if ($scope -eq 'MEMORY') { $scope = 'SPFILE' }
    }
    $sql = @"
DEFINE P_NAME=$($p.Name)
DEFINE P_VALUE=$($p.Value)
DEFINE P_SCOPE=$scope
DEFINE P_QUOTE=N
DEFINE P_COMMENT=fleet baseline
@$SqlDir/spfile_parameter_set.sql
"@
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) {
        [Console]::Error.WriteLine("WARN: failed to set $($p.Name)")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; param = $p.Name } -Msg "baseline set failed for $($p.Name)"
        $failed++
    } else {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ param = $p.Name; scope = $scope } -Msg "baseline applied for $($p.Name)"
    }
}

[Console]::Error.WriteLine('----- post-apply drift report -----')
try { Connect-Db -Skill $Skill -Task 'param-baseline-check' -Sql "DEFINE BASELINE_CSV=$BaselineCsv`n@$SqlDir/parameter_baseline_check.sql" | Out-Null } catch { }

if ($failed -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; failed = $failed } -Msg 'one or more baseline params failed to apply'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'baseline_params' -Value "$($params.Count)"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ params = $params.Count } -Msg 'parameter baseline applied (static params need a restart)'
exit $script:EX_OK
