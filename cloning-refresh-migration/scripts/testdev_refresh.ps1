# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Test / Dev environment refresh ORCHESTRATOR for Oracle 19c & 23ai, EE.
# Behaviour-equivalent to testdev_refresh.sh.
#
# What it does:
#   One command to refresh a non-prod environment, choosing a strategy:
#     * pdb     : refresh a refreshable-clone PDB     -> pdb_clone_refresh.ps1 -Op refresh
#     * schema  : Data Pump schema import refresh     -> schema_refresh.ps1
#   Then OPTIONALLY runs post-refresh masking/subsetting -> data_mask_subset.ps1.
#   Pure orchestration: real actions go through the sibling T2 scripts, inheriting
#   dry-run/precheck/postcheck/logging. Dry-run is DEFAULT and propagated to children.
#
# SAFETY: refuses a clearly-production environment (-EnvTag must be non-prod) and
#   requires -IUnderstand because this OVERWRITES the target environment's data.
#
# Usage:
#   .\testdev_refresh.ps1 -Strategy pdb -Target SALES_TEST -EnvTag TEST -IUnderstand [-Mask RULESET] [-Execute]
#   .\testdev_refresh.ps1 -Strategy schema -Directory DPDIR -Dumpfile d.dmp -Schemas HR `
#       -RemapSchema HR:HR -EnvTag DEV -IUnderstand -Mask NONPROD_DEFAULT -Execute
#
# Pass -Execute (or --execute) to act; otherwise preview only.
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [ValidateSet('pdb','schema')][string]$Strategy,
    [string]$Target,
    [string]$EnvTag,
    [switch]$IUnderstand,
    [string]$Mask,
    [string]$Directory,
    [string]$Dumpfile,
    [string]$Schemas,
    [string]$RemapSchema,
    [string]$RemapTablespace,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'testdev-refresh'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'test/dev refresh orchestrator ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 36 | ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$ChildFlag = if (-not $script:ODB_DRY_RUN) { '--execute' } else { '--dry-run' }

# ---- validate ----
if (-not $Strategy) {
    [Console]::Error.WriteLine('ERROR: -Strategy must be pdb|schema.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad/missing -Strategy'
    exit $script:EX_USAGE
}
if ($EnvTag.ToUpper() -notin @('TEST','DEV','QA','STAGE','NONPROD')) {
    [Console]::Error.WriteLine('ERROR: -EnvTag must be a non-prod tag (TEST|DEV|QA|STAGE|NONPROD).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad/missing -EnvTag'
    exit $script:EX_USAGE
}
if (-not $script:ODB_DRY_RUN -and -not $IUnderstand) {
    [Console]::Error.WriteLine('ERROR: refusing to refresh (overwrite) a real environment without -IUnderstand.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -IUnderstand for execute'
    exit $script:EX_USAGE
}

# Fail closed: if masking was requested, the masker wrapper MUST exist, or a refresh
# could succeed and leave an UNMASKED non-prod copy with live PII.
$maskScript = Join-Path $PSScriptRoot 'data_mask_subset.ps1'
if ($Mask -and -not (Test-Path -LiteralPath $maskScript)) {
    [Console]::Error.WriteLine("ERROR: -Mask requested but masker not found: $maskScript")
    [Console]::Error.WriteLine('Refusing to refresh: a successful refresh would leave an UNMASKED copy. ' +
        'Install scripts/data_mask_subset.ps1, or run sql/mask_preview.sql + sql/mask_apply.sql by hand ' +
        '(see references/runbooks.md#mask).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK } -Msg 'masker missing; refusing to refresh with --mask'
    exit $script:EX_PRECHECK
}

$maskTag = if ($Mask) { $Mask } else { 'none' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok -Extra @{ strategy = $Strategy; env = $EnvTag; mask = $maskTag } -Msg 'orchestrating test/dev refresh'

# ---- step 1: refresh ----
if ($Strategy -eq 'pdb') {
    if (-not $Target) {
        [Console]::Error.WriteLine('ERROR: -Strategy pdb requires -Target.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Target'
        exit $script:EX_USAGE
    }
    & (Join-Path $PSScriptRoot 'pdb_clone_refresh.ps1') -Op refresh -Target $Target $ChildFlag
    $refreshRc = $LASTEXITCODE
} else {
    foreach ($pair in @(@('Directory',$Directory), @('Dumpfile',$Dumpfile), @('Schemas',$Schemas))) {
        if (-not $pair[1]) {
            [Console]::Error.WriteLine("ERROR: -Strategy schema requires -$($pair[0]).")
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "missing -$($pair[0])"
            exit $script:EX_USAGE
        }
    }
    $schemaArgs = @('-Directory', $Directory, '-Dumpfile', $Dumpfile, '-Schemas', $Schemas)
    if ($RemapSchema)     { $schemaArgs += @('-RemapSchema', $RemapSchema) }
    if ($RemapTablespace) { $schemaArgs += @('-RemapTablespace', $RemapTablespace) }
    & (Join-Path $PSScriptRoot 'schema_refresh.ps1') @schemaArgs $ChildFlag
    $refreshRc = $LASTEXITCODE
}

if ($refreshRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $refreshRc; strategy = $Strategy } -Msg 'refresh step failed'
    exit $refreshRc
}

# ---- step 2: optional masking ----
if ($Mask) {
    & $maskScript -Ruleset $Mask -EnvTag $EnvTag $ChildFlag
    $maskRc = $LASTEXITCODE
    if ($maskRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $maskRc; ruleset = $Mask } -Msg 'masking step failed'
        exit $maskRc
    }
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Key 'testdev_refresh_rc' -Value '0'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok -Extra @{ strategy = $Strategy; env = $EnvTag } -Msg 'test/dev refresh orchestration complete'
exit $script:EX_OK
