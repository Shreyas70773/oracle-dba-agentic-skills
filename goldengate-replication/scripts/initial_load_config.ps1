# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# GoldenGate initial-load configuration generator for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to initial_load_config.sh.
#
# WHAT THIS DOES (reversible L2 half of the L3 "Initial load configuration" task):
#   * Captures the instantiation SCN + source readiness via dba_ai_conn (read-only).
#   * GENERATES initial-load Replicat .prm, change-sync Extract .prm, an admin-client
#     OBEY script, and expdp/impdp parfiles pinned to the instantiation SCN.
#   * Idempotent: same SCN + same map already generated -> no-op (exit 0).
#   * Dry-run is DEFAULT: prints what WOULD be written, changes nothing.
#
# WHAT THIS DOES NOT DO: it does NOT run expdp/impdp, does NOT start GoldenGate
#   processes, does NOT perform the cutover. That instantiation is TIER 3 ->
#   references/runbooks.md#initial-load (operator-driven; will later front the guarded
#   oracle-dba-ops MCP).
#
# Credentials: DB work via wallet-backed dba_ai_conn; generated parfiles reference a
#   wallet TNS alias (/@<alias>), never user/pass. No plaintext anywhere.
#
# Usage:
#   .\initial_load_config.ps1 -Map "HR.*,SALES.*" -Schemas HR,SALES -TargetAlias tgt_dba_conn [options]
#   Pass --execute (or -Execute) to write; otherwise preview only.
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

[CmdletBinding()]
param(
    [string]$Map,
    [string]$Schemas,
    [string]$SourceAlias,
    [string]$TargetAlias,
    [string]$ReplicatName = 'RINIT',
    [string]$ExtractName  = 'ECHG',
    [string]$Directory    = 'DATA_PUMP_DIR',
    [string]$ConfigDir    = 'C:/ProgramData/oracle-dba/goldengate/initial-load',
    [string]$Scn,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Task  = 'initial-load-config'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'GoldenGate initial-load config gen ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 33 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if (-not $SourceAlias) { $SourceAlias = $script:ODB_CONN_NAME }

# ---- validate args ----
if (-not $Map -or -not $Schemas -or -not $TargetAlias) {
    [Console]::Error.WriteLine('ERROR: -Map, -Schemas and -TargetAlias are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
foreach ($a in @($SourceAlias, $TargetAlias)) {
    if ($a -match '.+/.+@' -or $a -match '(?i)password=') {
        [Console]::Error.WriteLine('ERROR: aliases must be wallet TNS aliases, never user/pass.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext alias rejected'
        exit $script:EX_SECRET
    }
}

# ---- resolve instantiation SCN (read-only via dba_ai_conn) ----
$InstantiationScn = $Scn
if (-not $InstantiationScn) {
    try {
        $sql = "VARIABLE require_ready VARCHAR2(1)`nVARIABLE load_schemas VARCHAR2(4000)`nEXEC :require_ready := 'N'; :load_schemas := '$Schemas';`n@$SqlDir/initial_load_readiness.sql"
        $scnOut = (Connect-Db -Skill $Skill -Task $Task -Sql $sql | Out-String)
        $m = [regex]::Match($scnOut, 'KEYVAL instantiation_scn=(\d+)')
        if ($m.Success) { $InstantiationScn = $m.Groups[1].Value }
    } catch { $InstantiationScn = $null }
}
if (-not ($InstantiationScn -match '^\d+$')) {
    [Console]::Error.WriteLine('ERROR: could not determine instantiation SCN (DB unreachable? pass -Scn N).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'no instantiation SCN'
    exit $script:EX_CONNECT
}

$ReplPrm    = Join-Path $ConfigDir "$ReplicatName.prm"
$ExtPrm     = Join-Path $ConfigDir "$ExtractName.prm"
$Obey       = Join-Path $ConfigDir "initial_load_$ReplicatName.oby"
$ExpPar     = Join-Path $ConfigDir "expdp_initial_$InstantiationScn.par"
$ImpPar     = Join-Path $ConfigDir "impdp_initial_$InstantiationScn.par"
$ScnMarker  = Join-Path $ConfigDir '.instantiation_scn'
$ScnMeta    = "$ScnMarker.meta"

# ---- idempotency: same SCN + same map -> no-op ----
if ((Test-Path $ScnMarker) -and (Test-Path $ReplPrm) -and (Test-Path $Obey)) {
    $prevScn = (Get-Content -LiteralPath $ScnMarker -ErrorAction SilentlyContinue | Select-Object -First 1)
    $prevMap = $null
    if (Test-Path $ScnMeta) {
        $prevMap = ((Get-Content -LiteralPath $ScnMeta | Where-Object { $_ -like 'MAP_SPEC=*' }) -replace '^MAP_SPEC=','')
    }
    if ($prevScn -eq $InstantiationScn -and $prevMap -eq $Map) {
        [Console]::Error.WriteLine("[noop] Initial-load artifacts already generated for SCN $InstantiationScn and this map.")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ scn = $InstantiationScn; replicat = $ReplicatName } -Msg 'artifacts current; idempotent no-op'
        exit $script:EX_OK
    }
}

# ---- build artifact bodies ----
$mapList   = $Map.Split(',') | Where-Object { $_ -ne '' }
$firstMap  = $mapList[0]

$replLines = @(
    "-- Initial-load Replicat (apply during/after Data Pump load). 19c & 23ai identical.",
    "-- Generated $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) for instantiation SCN $InstantiationScn.",
    "REPLICAT $ReplicatName",
    'SETENV (ORACLE_SID="<TARGET_SID>")',
    "USERIDALIAS $TargetAlias",
    'HANDLECOLLISIONS',
    'ASSUMETARGETDEFS',
    "DISCARDFILE ./dirrpt/$ReplicatName.dsc, APPEND, MEGABYTES 100",
    "-- Apply only transactions AFTER the instantiation point (AFTERCSN at START time)."
)
foreach ($m in $mapList) { $replLines += "MAP $m, TARGET $m;" }

$extLines = @(
    "-- Change-sync Integrated Extract (started BEFORE the load so no changes are lost).",
    '-- 19c & 23ai identical. Begins capturing at "now"; the dump is taken AT the',
    '-- FLASHBACK_SCN pinned in the expdp parfile, and Replicat applies AFTERCSN that SCN.',
    "EXTRACT $ExtractName",
    "USERIDALIAS $SourceAlias",
    "EXTTRAIL ./dirdat/ec"
)
foreach ($m in $mapList) { $extLines += "TABLE $m;" }

$obeyLines = @(
    "-- Admin-client OBEY script: ordered initial-load instantiation (operator-run).",
    "-- 19c & 23ai. Run AFTER pre-flight in references/runbooks.md#initial-load.",
    "-- Instantiation SCN = $InstantiationScn.",
    "DBLOGIN USERIDALIAS $SourceAlias",
    "REGISTER EXTRACT $ExtractName DATABASE",
    "ADD EXTRACT $ExtractName, INTEGRATED TRANLOG, BEGIN NOW",
    "ADD EXTTRAIL ./dirdat/ec, EXTRACT $ExtractName",
    "START EXTRACT $ExtractName",
    "-- (Operator) take expdp AT the SCN, impdp on target -- see parfiles in this dir.",
    "DBLOGIN USERIDALIAS $TargetAlias",
    "ADD REPLICAT $ReplicatName, INTEGRATED, EXTTRAIL ./dirdat/ec",
    "START REPLICAT $ReplicatName, AFTERCSN $InstantiationScn",
    "-- Once lag ~0 and no collisions: SEND REPLICAT $ReplicatName, NOHANDLECOLLISIONS"
)

$expLines = @(
    "DIRECTORY=$Directory",
    "DUMPFILE=gg_initial_${InstantiationScn}_%U.dmp",
    "LOGFILE=gg_initial_$InstantiationScn.explog",
    "SCHEMAS=$Schemas",
    "FLASHBACK_SCN=$InstantiationScn",
    "PARALLEL=4",
    "REUSE_DUMPFILES=NO",
    "LOGTIME=ALL"
)
$impLines = @(
    "DIRECTORY=$Directory",
    "DUMPFILE=gg_initial_${InstantiationScn}_%U.dmp",
    "LOGFILE=gg_initial_$InstantiationScn.implog",
    "SCHEMAS=$Schemas",
    "PARALLEL=4",
    "TABLE_EXISTS_ACTION=TRUNCATE",
    "LOGTIME=ALL"
)

$artifacts = @{
    (Split-Path $ReplPrm -Leaf) = $replLines
    (Split-Path $ExtPrm  -Leaf) = $extLines
    (Split-Path $Obey    -Leaf) = $obeyLines
    (Split-Path $ExpPar  -Leaf) = $expLines
    (Split-Path $ImpPar  -Leaf) = $impLines
}

# ---- DRY-RUN preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would write to $ConfigDir -----")
    foreach ($name in $artifacts.Keys) {
        [Console]::Error.WriteLine("===== $name =====")
        $artifacts[$name] | ForEach-Object { [Console]::Error.WriteLine($_) }
    }
    [Console]::Error.WriteLine("----- [dry-run] operator runs expdp/@$SourceAlias + impdp/@$TargetAlias per runbook -----")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ scn = $InstantiationScn; replicat = $ReplicatName; extract = $ExtractName } -Msg 'dry-run preview; --execute to write artifacts'
    exit $script:EX_OK
}

# ---- EXECUTE: write artifacts (reversible: back up prior set) ----
foreach ($d in @($ConfigDir, (Join-Path $ConfigDir 'dirrpt'), (Join-Path $ConfigDir 'dirdat'))) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}
if (Test-Path $ReplPrm) {
    $backup = Join-Path $ConfigDir (".bak_{0}" -f (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ'))
    New-Item -ItemType Directory -Force -Path $backup | Out-Null
    Get-ChildItem -LiteralPath $ConfigDir -File -Include *.prm,*.oby,*.par -ErrorAction SilentlyContinue |
        ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $backup -Force }
    [Console]::Error.WriteLine("[execute] prior artifacts backed up to $backup")
}
Set-Content -LiteralPath $ReplPrm -Value $replLines -Encoding utf8
Set-Content -LiteralPath $ExtPrm  -Value $extLines  -Encoding utf8
Set-Content -LiteralPath $Obey    -Value $obeyLines -Encoding utf8
Set-Content -LiteralPath $ExpPar  -Value $expLines  -Encoding utf8
Set-Content -LiteralPath $ImpPar  -Value $impLines  -Encoding utf8
Set-Content -LiteralPath $ScnMarker -Value $InstantiationScn -Encoding utf8
Set-Content -LiteralPath $ScnMeta   -Value "MAP_SPEC=$Map"   -Encoding utf8

# ---- postcheck ----
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "initial-load artifacts written for SCN $InstantiationScn" -ScriptBlock {
    if (-not ((Test-Path $ReplPrm) -and (Test-Path $ExtPrm) -and (Test-Path $Obey))) { throw 'missing artifacts' }
    if ((Get-Content -LiteralPath $ScnMarker | Select-Object -First 1) -ne $InstantiationScn) { throw 'scn marker mismatch' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'instantiation_scn' -Value $InstantiationScn
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ scn = $InstantiationScn; config_dir = $ConfigDir; replicat = $ReplicatName } -Msg 'initial-load artifacts generated; execute the load per runbook (T3)'
exit $script:EX_OK
