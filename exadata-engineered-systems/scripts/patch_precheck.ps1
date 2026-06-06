<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to run patchmgr PRECHECK

.DESCRIPTION
  Behaviour-equivalent to patch_precheck.sh. Runs the Exadata patch READINESS PRECHECK
  for storage cells, RoCE/InfiniBand switches, or compute (db) nodes. This wrapper ONLY
  runs the non-destructive `patchmgr -precheck` (a.k.a. -check_prereq) phase, which
  validates that a patch CAN be applied without applying it. Reversible/no-op by nature.

  It DELIBERATELY REFUSES to apply patches. The actual patch APPLY (cells -patch, switch
  firmware upgrade, dbnodeupdate/compute patch, rolling reboots) is TIER 3, DESTRUCTIVE,
  and lives in references\runbooks.md#exadata-patching behind Require-ApprovalToken.
  "When in doubt, runbook."

  Mechanism: script (host). patchmgr/dbnodeupdate/cellcli are OS binaries SQLcl MCP
  cannot run (restrict level 4). A future guarded "oracle-dba-ops" MCP can front the
  precheck as a T2 tool and route the apply to the T3 runbook gate.

.PARAMETER Component   cells | switch | compute (required)
.PARAMETER PatchDir    unzipped patch directory (must exist on --execute)
.PARAMETER TargetList  patchmgr group file of hostnames (cells/switches/nodes)
.PARAMETER Execute     run patchmgr -precheck (default is dry-run preview)
.PARAMETER DryRun      explicit preview (default)

  Env (never credentials; patchmgr uses key-based SSH set up out of band):
    ODB_PATCHMGR_BIN   path to patchmgr (default: patchmgr on PATH)

  Idempotent: precheck is read-only and safe to repeat. Exit: 0 ok/noop, 2 usage,
  3 precheck (inputs missing), 5 dry-run guard, 7 postcheck (precheck reported NOT ready).
#>
# TIER: T2 | REVERSIBLE | patchmgr PRECHECK only ; --dry-run default ; APPLY is T3 runbook
[CmdletBinding()]
param(
    [string]$Component,
    [string]$PatchDir,
    [string]$TargetList,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill   = 'exadata'
$Task    = 'patch-precheck-l2'
$Tier    = 'T2'
$Runbook = 'references/runbooks.md#exadata-patching'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$PatchmgrBin = if ($env:ODB_PATCHMGR_BIN) { $env:ODB_PATCHMGR_BIN } else { 'patchmgr' }

if ($Help) {
    Write-Host 'Usage: patch_precheck.ps1 -Component cells|switch|compute [-PatchDir <dir>] [-TargetList <file>] [--execute]'
    Write-Host '  --dry-run (DEFAULT) print the exact patchmgr precheck command; run nothing.'
    Write-Host '  --execute           run patchmgr -precheck for the chosen component, then postcheck.'
    Write-Host '  APPLY is TIER 3 (runbook): references\runbooks.md#exadata-patching'
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'patchmgr PRECHECK only ; --dry-run default ; APPLY is T3 runbook'

# --execute/--dry-run may arrive as switches or as passthrough tokens.
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($Component -notin @('cells', 'switch', 'compute')) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg '-Component must be one of: cells, switch, compute'
    exit $script:EX_USAGE
}

# Build the exact, read-only precheck command for the chosen component.
# These are the standard patchmgr precheck invocations; -precheck never applies.
function Build-PrecheckCmd {
    switch ($Component) {
        'cells' {
            $tl = if ($TargetList) { $TargetList } else { '/opt/oracle.SupportTools/onecommand/cell_group' }
            return "$PatchmgrBin -cells `"$tl`" -patch_check_prereq -rolling -log_dir `"$PatchDir`""
        }
        'switch' {
            $tl = if ($TargetList) { $TargetList } else { '/opt/oracle.SupportTools/onecommand/ibswitch_group' }
            return "$PatchmgrBin -ibswitches `"$tl`" -ibswitch_precheck -upgrade"
        }
        'compute' {
            $tl = if ($TargetList) { $TargetList } else { '/opt/oracle.SupportTools/onecommand/dbs_group' }
            return "$PatchmgrBin -dbnodes `"$tl`" -precheck -iso_repo `"$PatchDir`" -target_version <VERSION>"
        }
    }
}

$PrecheckCmd = Build-PrecheckCmd

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] Component: $Component")
    [Console]::Error.WriteLine('[dry-run] Would run the READ-ONLY patchmgr precheck:')
    [Console]::Error.WriteLine("  $PrecheckCmd")
    [Console]::Error.WriteLine('[dry-run] NOTE: this wrapper NEVER applies patches. The APPLY phase is TIER 3:')
    [Console]::Error.WriteLine("          see $Runbook (Require-ApprovalToken, rolling reboots, rollback).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ component = $Component } -Msg 'dry-run: printed patchmgr precheck command; ran nothing'
    exit $script:EX_OK
}

# --execute: validate inputs, then actually run the precheck (still non-destructive).
if (-not (Get-Command $PatchmgrBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg "patchmgr binary '$PatchmgrBin' not found"
    exit $script:EX_PRECHECK
}
if ($PatchDir -and -not (Test-Path -LiteralPath $PatchDir -PathType Container)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg "patch dir not found: $PatchDir"
    exit $script:EX_PRECHECK
}
if ($TargetList -and -not (Test-Path -LiteralPath $TargetList -PathType Leaf)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg "target list file not found: $TargetList"
    exit $script:EX_PRECHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ component = $Component } -Msg 'running patchmgr precheck (read-only readiness assessment)'

$out = & cmd /c $PrecheckCmd 2>&1
$rc  = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
$outText | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

# postcheck: precheck output should indicate SUCCESS/PASSED and no FAILED/ERROR lines.
$ready = ($outText -imatch 'SUCCESS|passed|prerequisite check.*ok') -and `
         -not ($outText -imatch 'FAILED|ERROR|not ready|prereq.*fail')

if ($rc -ne 0 -or -not $ready) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK; component = $Component } `
        -Msg "patch precheck reported NOT ready or errored (rc=$rc); resolve findings before the T3 apply runbook"
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'patch_precheck_ready' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ component = $Component } -Msg "patch precheck PASSED; apply remains TIER 3 (see $Runbook)"
exit $script:EX_OK
