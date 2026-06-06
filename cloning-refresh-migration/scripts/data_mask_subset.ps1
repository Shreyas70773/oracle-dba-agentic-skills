# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data-masking / subsetting wrapper for Oracle 19c & 23ai, EE (NON-PROD ONLY).
# Behaviour-equivalent to data_mask_subset.sh.
#
# What it does:
#   Wraps the two masking SQLs behind the standard dry-run-default contract:
#     * dry-run (DEFAULT)  -> sql/mask_preview.sql  (T1, read-only): prints the plan +
#                            the non-prod guard evaluation; changes NOTHING.
#     * -Execute           -> sql/mask_apply.sql    (T2): applies the ruleset. The apply
#                            SQL is irreversible at the data level (PII destruction) and
#                            ALSO enforces, in the database:
#                              (1) unconditional %PROD%/%PRD% DB_UNIQUE_NAME refusal,
#                              (2) a recognised non-prod ENV_TAG AND a registered NONPROD
#                                  marker (DATABASE_PROPERTIES ODB_NONPROD_MARKER),
#                              (3) CONFIRM_APPLY=APPLY before it COMMITs.
#   This wrapper passes CONFIRM_APPLY=APPLY only on -Execute; otherwise preview only.
#
# SAFETY: masking must NEVER run in production. -EnvTag is a POSITIVE assertion only;
#   it can NEVER neutralize the in-DB prod-name refusal. Rollback at the data level is
#   by re-cloning / re-refreshing the non-prod environment from source.
#
# Usage:
#   .\data_mask_subset.ps1 -Ruleset NONPROD_DEFAULT -EnvTag TEST            # preview (default)
#   .\data_mask_subset.ps1 -Ruleset NONPROD_DEFAULT -EnvTag TEST -Execute   # apply (gated in-DB)
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [string]$Ruleset,
    [string]$EnvTag,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'cloning'
$Task  = 'data-mask-subset'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'data masking/subset (NON-PROD only) ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 | ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# ---- validate ----
if (-not $Ruleset) {
    [Console]::Error.WriteLine('ERROR: -Ruleset is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Ruleset'
    exit $script:EX_USAGE
}
if (-not $EnvTag -or $EnvTag.ToUpper() -notin @('TEST','DEV','QA','STAGE','NONPROD')) {
    [Console]::Error.WriteLine('ERROR: -EnvTag must be a non-prod tag (TEST|DEV|QA|STAGE|NONPROD).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'bad/missing -EnvTag'
    exit $script:EX_USAGE
}
$EnvTagUc = $EnvTag.ToUpper()

# ---- DRY-RUN path: T1 preview only (read-only) ----------------------------------
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] masking PREVIEW for ruleset $Ruleset (no changes) -----")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ ruleset = $Ruleset; env = $EnvTagUc } -Msg 'dry-run preview; --execute to apply'
    Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE RULESET=$Ruleset DEFINE ENV_TAG=$EnvTagUc @$SqlDir/mask_preview.sql" | Out-Null
    exit $script:EX_OK
}

# ---- EXECUTE path: T2 apply (gated hard in-DB) ----------------------------------
# Precheck: run the preview first so the non-prod guard + plan are logged before mutating.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'masking preview (non-prod guard + plan)' -ScriptBlock {
    $crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE RULESET=$Ruleset DEFINE ENV_TAG=$EnvTagUc @$SqlDir/mask_preview.sql"
    if ($crc -ne $script:EX_OK) { throw "preview connect rc=$crc" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ruleset = $Ruleset; env = $EnvTagUc } -Msg 'applying masking ruleset (CONFIRM_APPLY=APPLY)'
# mask_apply.sql enforces the prod-name refusal, the registered NONPROD marker, and the
# CONFIRM_APPLY gate; WHENEVER SQLERROR EXIT 1 surfaces a refusal as a non-zero connect rc.
$applyRc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE RULESET=$Ruleset DEFINE ENV_TAG=$EnvTagUc DEFINE CONFIRM_APPLY=APPLY @$SqlDir/mask_apply.sql"
if ($applyRc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; ruleset = $Ruleset } -Msg 'mask apply failed or was refused in-DB'
    exit $script:EX_GENERAL
}

# Postcheck: re-run the preview; converged rules show ~0 matching rows.
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'masking converged (preview re-run)' -ScriptBlock {
    $crc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE RULESET=$Ruleset DEFINE ENV_TAG=$EnvTagUc @$SqlDir/mask_preview.sql"
    if ($crc -ne $script:EX_OK) { throw "postcheck connect rc=$crc" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'data_mask_subset_rc' -Value '0'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ ruleset = $Ruleset; env = $EnvTagUc } -Msg 'masking apply complete'
exit $script:EX_OK
