# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# configure_rman.ps1 - Apply persistent RMAN CONFIGURE settings: retention,
# channels/parallelism, compression, encryption-aware, control file + spfile
# autobackup, archivelog deletion policy. Behaviour-equivalent to
# configure_rman.sh. Dot-sources oracle-dba-common helpers.
#
#   --dry-run (DEFAULT) SHOW ALL + print the exact CONFIGURE plan; change nothing.
#   --execute           apply CONFIGURE (idempotent), then SHOW ALL postcheck.
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_RETENTION (default 'RECOVERY WINDOW OF 14 DAYS'), ODB_PARALLELISM (4),
#   ODB_DEVTYPE (DISK), ODB_COMPRESS (MEDIUM), ODB_AUTOBACKUP_FMT ('%F'),
#   ODB_ENCRYPTION (ON; transparent/TDE only), ODB_TOPOLOGY (single_instance|data_guard).
#
# ENCRYPTION-AWARE: ON => transparent TDE-wallet encryption only; no embedded key.
# 19c & 23ai EE: identical CONFIGURE syntax. data_guard uses APPLIED-ON-STANDBY
# archivelog deletion policy. See references/version-notes.md.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'backup'
$Task  = 'configure-rman'
$Tier  = 'T2'
$RmanTemplate = Join-Path $PSScriptRoot '../rman/configure.rman'

$RmanBin     = if ($env:ODB_RMAN_BIN) { $env:ODB_RMAN_BIN } else { 'rman' }
$RmanTarget  = if ($env:ODB_RMAN_TARGET) { $env:ODB_RMAN_TARGET } else { '/' }
$RmanCatalog = if ($env:ODB_RMAN_CATALOG) { $env:ODB_RMAN_CATALOG } else { '' }

$Retention    = if ($env:ODB_RETENTION) { $env:ODB_RETENTION } else { 'RECOVERY WINDOW OF 14 DAYS' }
$Parallelism  = if ($env:ODB_PARALLELISM) { $env:ODB_PARALLELISM } else { '4' }
$DevType      = if ($env:ODB_DEVTYPE) { $env:ODB_DEVTYPE } else { 'DISK' }
$Compress     = if ($env:ODB_COMPRESS) { $env:ODB_COMPRESS } else { 'MEDIUM' }
$AutobackFmt  = if ($env:ODB_AUTOBACKUP_FMT) { $env:ODB_AUTOBACKUP_FMT } else { '%F' }
$Encryption   = if ($env:ODB_ENCRYPTION) { $env:ODB_ENCRYPTION } else { 'ON' }
$Topology     = if ($env:ODB_TOPOLOGY) { $env:ODB_TOPOLOGY } else { 'single_instance' }

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'RMAN persistent CONFIGURE + autobackup ; --dry-run default, --execute to act'

for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '-h'     { Write-Output 'Usage: configure_rman.ps1 [--dry-run|--execute]  (settings via ODB_* env vars)'; exit $script:EX_OK }
        '--help' { Write-Output 'Usage: configure_rman.ps1 [--dry-run|--execute]  (settings via ODB_* env vars)'; exit $script:EX_OK }
    }
}

Require-DryRun -Argv $Args | Out-Null

if ("$RmanTarget$RmanCatalog" -match '.+/.+@' -or "$RmanTarget$RmanCatalog" -match '(?i)password=') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext RMAN credential detected; use a wallet-backed connect identifier'
    exit $script:EX_SECRET
}

function Get-RmanConnect {
    $c = "TARGET $RmanTarget"
    if ($RmanCatalog) { $c += " CATALOG $RmanCatalog" }
    return $c
}

function Get-RenderedTemplate {
    $lines = Get-Content -LiteralPath $RmanTemplate
    $out = @()
    foreach ($ln in $lines) {
        $line = $ln
        $line = $line -replace '&&RETENTION', $Retention
        $line = $line -replace '&&PARALLELISM', $Parallelism
        $line = $line -replace '&&DEVTYPE', $DevType
        $line = $line -replace '&&COMPRESS', $Compress
        $line = $line -replace '&&AUTOBACKUP_FMT', $AutobackFmt
        if ($Encryption -eq 'OFF' -and $line -match '^CONFIGURE ENCRYPTION FOR DATABASE ON;') {
            $line = 'CONFIGURE ENCRYPTION FOR DATABASE OFF;'
        }
        if ($Topology -eq 'data_guard' -and $line -match '^CONFIGURE ARCHIVELOG DELETION POLICY') {
            $line = "CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY BACKED UP 1 TIMES TO DEVICE TYPE $DevType;"
        }
        $out += $line
    }
    return $out
}

function Invoke-RmanScript {
    param([string]$Body)
    $connect = Get-RmanConnect
    $cmd = "$connect`n$Body`nEXIT`n"
    $out = $cmd | & $RmanBin 2>&1
    $script:LastRmanRc = $LASTEXITCODE
    return ($out | Out-String)
}

function Invoke-RmanFile {
    param([string]$Path)
    $connect = Get-RmanConnect
    $cmd = "$connect`n@$Path`nEXIT`n"
    $out = $cmd | & $RmanBin 2>&1
    $script:LastRmanRc = $LASTEXITCODE
    return ($out | Out-String)
}

# ---- main -------------------------------------------------------------------
if (-not (Get-Command $RmanBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "rman binary '$RmanBin' not found"
    exit $script:EX_CONNECT
}

$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$rendered = Join-Path $env:TEMP "odb_${Skill}_${Task}_$stamp.rman"
$lines = Get-RenderedTemplate
Set-Content -LiteralPath $rendered -Value $lines -Encoding utf8

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
    -Extra @{ retention = ($Retention -replace ' ', '_'); parallelism = $Parallelism; devtype = $DevType; compress = $Compress; encryption = $Encryption; topology = $Topology } `
    -Msg 'desired RMAN configuration computed'

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] CURRENT configuration (SHOW ALL):')
    $cur = Invoke-RmanScript -Body 'SHOW ALL;'
    $cur | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    [Console]::Error.WriteLine('[dry-run] DESIRED CONFIGURE plan (would be applied with --execute):')
    $lines | Where-Object { $_ -match '^CONFIGURE ' } | ForEach-Object { [Console]::Error.WriteLine($_) }
    Remove-Item -LiteralPath $rendered -ErrorAction SilentlyContinue
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Msg 'dry-run: printed current vs desired CONFIGURE; changed nothing'
    exit $script:EX_OK
}

$out = Invoke-RmanFile -Path $rendered
$out | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
Remove-Item -LiteralPath $rendered -ErrorAction SilentlyContinue
if ($script:LastRmanRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'RMAN CONFIGURE apply failed'
    exit $script:EX_GENERAL
}

$qc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'autobackup ON + retention policy set' -ScriptBlock {
    $v = Invoke-RmanScript -Body "SHOW CONTROLFILE AUTOBACKUP;`nSHOW RETENTION POLICY;"
    if ($v -notmatch '(?i)AUTOBACKUP ON' -or $v -match '(?i)RETENTION POLICY TO NONE') { throw 'config verify failed' }
}
if ($qc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'configuration verification failed after apply'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'rman_configured' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'RMAN persistent configuration applied and verified'
exit $script:EX_OK
