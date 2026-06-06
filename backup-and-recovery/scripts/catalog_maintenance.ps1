<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | RMAN recovery-catalog maintenance ; -DryRun preview (default) ; -Execute to act

.DESCRIPTION
  RMAN recovery catalog maintenance (L2): RESYNC CATALOG, REGISTER DATABASE, and a
  guarded catalog "purge" (RESYNC + record reconcile via CROSSCHECK). Reversible,
  low blast-radius repository operations; no physical backups are deleted.
  Behaviour-equivalent to catalog_maintenance.sh.

  NOT in this script (T3 runbook-only — references/runbooks.md):
    * DROP CATALOG / UNREGISTER DATABASE  -> #drop-catalog
    * CREATE CATALOG bootstrap            -> #create-catalog

  Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent: REGISTER on an
  already-registered DB no-ops; RESYNC is repeatable.

  Connection model: CATALOG uses wallet alias $env:ODB_RMAN_CATALOG; TARGET uses
  $env:ODB_RMAN_TARGET (alias) or '/'. No plaintext credentials ever.

.PARAMETER Action  resync | register | purge | all (default all)
.PARAMETER Execute Perform maintenance (default preview only).
.PARAMETER DryRun  Force preview (default).
#>
# TIER: T2 | REVERSIBLE | catalog resync/register/purge; -Execute to act
[CmdletBinding()]
param(
    [ValidateSet('resync', 'register', 'purge', 'all')][string]$Action = 'all',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'backup'
$Task  = 'catalog-maint-l2'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: catalog_maintenance.ps1 [-Action resync|register|purge|all] [-Execute] [-DryRun]"
    Write-Host "  DROP CATALOG / UNREGISTER are T3 and NOT performed here (see references/runbooks.md)."
    Write-Host "  Requires ODB_RMAN_CATALOG set to the wallet-backed catalog alias."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'catalog resync/register/purge; -Execute to act'

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

$Catalog = $env:ODB_RMAN_CATALOG
$Target  = if ($env:ODB_RMAN_TARGET) { $env:ODB_RMAN_TARGET } else { '/' }

if (-not $Catalog) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg 'ODB_RMAN_CATALOG (wallet alias) not set; catalog maintenance needs a recovery catalog'
    Write-Host 'ERROR: set ODB_RMAN_CATALOG to the wallet-backed RMAN catalog connection alias.'
    exit $script:EX_USAGE
}

foreach ($v in @($Catalog, $Target)) {
    if ($v -match '.+/.+@' -or $v -match '(?i)password=') {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_SECRET } -Msg 'refused plaintext RMAN connection alias'
        exit $script:EX_SECRET
    }
}

function Invoke-RmanCatalog([string]$ScriptText) {
    if (-not (Get-Command rman -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_CONNECT } -Msg 'rman binary not found'
        $script:RmanRc = $script:EX_CONNECT; return ''
    }
    $rmanInput = "$ScriptText`nEXIT;`n"
    $out = $rmanInput | & rman target $Target catalog $Catalog 2>&1
    $script:RmanRc = $LASTEXITCODE
    if ($null -eq $script:RmanRc) { $script:RmanRc = 0 }
    return (($out | Out-String) | Invoke-OdbRedact | Out-String)
}

# Precheck: target reachable. Capture and act on Connect-Db's return code so an
# unreachable dba_ai_conn aborts at precheck (EX_PRECHECK), matching the .sh.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    # Connect-Db streams (redacted) output then returns its rc as the final value.
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

function Test-Registered {
    # READ-ONLY probe: LIST INCARNATION reads the catalog/controlfile and does NOT
    # write to the recovery catalog (unlike RESYNC). Safe to run in dry-run.
    $out = Invoke-RmanCatalog 'LIST INCARNATION OF DATABASE;'
    if ($out -match '(?i)RMAN-20001|not found in recovery catalog') { return $false }
    return $true
}

function Invoke-Register {
    # Dry-run MUST change nothing: do not even run the (read-only) probe — just
    # state intent. The execute path probes with the read-only LIST INCARNATION.
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('[dry-run] Would probe registration (LIST INCARNATION, read-only) then REGISTER DATABASE if absent.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
            -Extra @{ action = 'register' } -Msg 'preview; -Execute to register (no catalog write in dry-run)'
        return $script:EX_OK
    }
    if (Test-Registered) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop `
            -Extra @{ action = 'register' } -Msg 'database already registered in catalog; no-op'
        return $script:EX_OK
    }
    $out = Invoke-RmanCatalog 'REGISTER DATABASE;'
    Write-Output $out
    if ($script:RmanRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:RmanRc; action = 'register' } -Msg 'REGISTER DATABASE failed'
        return $script:RmanRc
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ action = 'register' } -Msg 'database registered in catalog'
    return $script:EX_OK
}

function Invoke-Resync {
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('[dry-run] Would run: rman target <alias> catalog <alias> -> RESYNC CATALOG;')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
            -Extra @{ action = 'resync' } -Msg 'preview; -Execute to resync'
        return $script:EX_OK
    }
    $out = Invoke-RmanCatalog 'RESYNC CATALOG;'
    Write-Output $out
    if ($script:RmanRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:RmanRc; action = 'resync' } -Msg 'RESYNC CATALOG failed'
        return $script:RmanRc
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ action = 'resync' } -Msg 'catalog resynced from controlfile'
    return $script:EX_OK
}

function Invoke-Purge {
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('[dry-run] Would run: RESYNC CATALOG; CROSSCHECK BACKUP; CROSSCHECK ARCHIVELOG ALL; (record reconcile only)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
            -Extra @{ action = 'purge' } -Msg 'preview; -Execute to reconcile catalog records'
        return $script:EX_OK
    }
    $out = Invoke-RmanCatalog 'RESYNC CATALOG; CROSSCHECK BACKUP; CROSSCHECK ARCHIVELOG ALL;'
    Write-Output $out
    if ($script:RmanRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:RmanRc; action = 'purge' } -Msg 'catalog reconcile failed'
        return $script:RmanRc
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ action = 'purge' } -Msg 'catalog records reconciled (no physical deletes)'
    return $script:EX_OK
}

$rcOverall = $script:EX_OK
switch ($Action) {
    'register' { $rcOverall = Invoke-Register }
    'resync'   { $rcOverall = Invoke-Resync }
    'purge'    { $rcOverall = Invoke-Purge }
    'all'      {
        $rcOverall = Invoke-Register
        if ($rcOverall -eq $script:EX_OK) { $rcOverall = Invoke-Resync }
    }
}

if ($rcOverall -ne $script:EX_OK) { exit $rcOverall }

# Postcheck (execute mode only): a RESYNC must now succeed cleanly.
if (-not $script:ODB_DRY_RUN) {
    $pcOut = Invoke-RmanCatalog 'RESYNC CATALOG;'
    if ($pcOut -match '(?i)RMAN-2000|error|not found in recovery catalog') {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_POSTCHECK } -Msg 'post-maintenance resync still reports catalog issues'
        exit $script:EX_POSTCHECK
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ check = 'catalog in sync' } -Msg 'postcheck passed'
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'catalog_maintenance_ok' -Value '1'
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
    -Extra @{ action = $Action } -Msg 'catalog maintenance complete'
exit $script:EX_OK
