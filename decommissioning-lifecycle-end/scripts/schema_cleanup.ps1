# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Schema / object cleanup (L2) for Oracle 19c & 23ai, EE, single_instance /
# Data Guard, on-prem. Behaviour-equivalent to schema_cleanup.sh.
#
# What it does (REVERSIBLE quarantine, NOT a drop):
#   * For each named application schema, ACCOUNT LOCK + PASSWORD EXPIRE it so no
#     one can log in, WITHOUT dropping a single object. Data is untouched and can
#     be unlocked (ALTER USER <u> ACCOUNT UNLOCK) at any time.
#   * Runs sql/schema_quarantine.sql (refuses oracle_maintained='Y'; no-op if
#     already LOCKED) then verifies with sql/schema_quarantine_verify.sql.
#   * Idempotent: an already-LOCKED schema -> noop. Re-runnable safely.
#   * Dry-run is DEFAULT: previews the exact ALTER USER per schema, changes nothing.
#
# WHY T2 (not T3): LOCK+EXPIRE is fully reversible and destroys no data. DROP USER
#   ... CASCADE (irreversible) is NOT done here - it is a T3 runbook action ->
#   references/runbooks.md#schema-drop.
#
# Usage:
#   .\schema_cleanup.ps1 -Schemas APPA,APPB [-Execute]
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard,
#   7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [string]$Schemas,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'schema-cleanup'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'schema quarantine (lock+expire, no drop) ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 26 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $Schemas) {
    [Console]::Error.WriteLine('ERROR: -Schemas A,B,C is required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Schemas'
    exit $script:EX_USAGE
}
if ($Schemas -match '.+/.+@' -or $Schemas -match '(?i)password=') {
    [Console]::Error.WriteLine('ERROR: plaintext-credential pattern in -Schemas; names only.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in -Schemas'
    exit $script:EX_SECRET
}

$overallRc = $script:EX_OK
foreach ($raw in ($Schemas -split ',')) {
    $usr = $raw.Trim().ToUpper()
    if (-not $usr) { continue }

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine("----- [dry-run] schema '$usr' -----")
        $sql = "DEFINE QUARANTINE_USER=$usr`nDEFINE DO_EXECUTE=NO`n@$SqlDir/schema_quarantine.sql"
        (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String) | ForEach-Object { [Console]::Error.WriteLine($_) }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ user = $usr } -Msg 'dry-run preview; --execute to lock+expire'
        continue
    }

    # EXECUTE path. Precheck: schema exists and is application-owned.
    $rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "schema $usr exists and is application-owned" -ScriptBlock {
        # Connect-Db returns its rc as the LAST pipeline element (after any rows).
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 1 FROM dba_users WHERE username='$usr' AND oracle_maintained='N';")[-1]
        if ($crc -ne $script:EX_OK) { throw "precheck rc=$crc" }
    }
    if ($rc -ne $script:EX_OK) {
        [Console]::Error.WriteLine("WARN: skipping '$usr' (not found or Oracle-maintained).")
        $overallRc = $script:EX_PRECHECK
        continue
    }

    $sql = "DEFINE QUARANTINE_USER=$usr`nDEFINE DO_EXECUTE=YES`n@$SqlDir/schema_quarantine.sql"
    $qrc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($qrc -ne $script:EX_OK) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT; user = $usr } -Msg "quarantine SQL failed (rc=$qrc)"
        $overallRc = $script:EX_GENERAL
        continue
    }

    # Postcheck: confirm the schema is now LOCKED.
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "schema $usr is LOCKED" -ScriptBlock {
        $vsql = "DEFINE QUARANTINE_USER=$usr`n@$SqlDir/schema_quarantine_verify.sql"
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql $vsql)[-1]
        if ($crc -ne $script:EX_OK) { throw "quarantine verify failed (rc=$crc)" }
    }
    if ($rc -ne $script:EX_OK) { $overallRc = $script:EX_POSTCHECK; continue }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ user = $usr } -Msg 'schema quarantined (locked+expired)'
}

if ($overallRc -eq $script:EX_OK) {
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Key 'schema_cleanup_rc' -Value '0'
}
exit $overallRc
