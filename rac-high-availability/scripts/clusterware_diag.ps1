# TIER: T1 | OBSERVE | read-only Grid Infrastructure / Clusterware status collector ; no changes
#
# clusterware_diag.ps1 - One-shot, read-only health snapshot of the Oracle Grid
# Infrastructure (Clusterware) stack for RAC troubleshooting. Behaviour-equivalent
# to clusterware_diag.sh. Runs crsctl/srvctl/olsnodes/ocrcheck STATUS commands only
# (no mutating verbs) and writes a timestamped report.
#
# Why a script and not SQLcl MCP: the GI stack is a HOST-level toolset. SQLcl MCP
# restrict level 4 permits no host commands, so this MUST run as a guarded .ps1
# (mechanism "script"). A future "oracle-dba-ops" guarded MCP would front these.
#
# Read-only by construction: every command is a status/query/check verb. There is
# no -Execute path because nothing here mutates state. Safe to re-run.
#
# Secrets: none needed. crsctl/srvctl use OS authentication. NEVER pass DB creds.
#
# Usage:
#   .\clusterware_diag.ps1 [-Out DIR] [-GridHome PATH]

[CmdletBinding()]
param(
    [string]$Out,
    [string]$GridHome,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'rac'
$Task  = 'clusterware-diag'
$Tier  = 'T1'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if (-not $GridHome) {
    if ($env:GRID_HOME)   { $GridHome = $env:GRID_HOME }
    elseif ($env:ORACLE_HOME) { $GridHome = $env:ORACLE_HOME }
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only Clusterware status snapshot (no changes)'

if (-not $Out) { $Out = Join-Path $script:ODB_LOG_ROOT $Skill }
if (-not (Test-Path $Out)) { New-Item -ItemType Directory -Force -Path $Out | Out-Null }
$stamp  = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$report = Join-Path $Out "clusterware_diag_$stamp.txt"

function Find-Bin {
    param([string]$Name)
    if ($GridHome) {
        $p = Join-Path (Join-Path $GridHome 'bin') "$Name.bat"
        if (Test-Path $p) { return $p }
        $p2 = Join-Path (Join-Path $GridHome 'bin') "$Name.exe"
        if (Test-Path $p2) { return $p2 }
    }
    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

$Crsctl   = Find-Bin 'crsctl'
$Srvctl   = Find-Bin 'srvctl'
$Olsnodes = Find-Bin 'olsnodes'
$Ocrcheck = Find-Bin 'ocrcheck'
$Cluvfy   = Find-Bin 'cluvfy'

if (-not $Crsctl) {
    [Console]::Error.WriteLine("ERROR: crsctl not found (set -GridHome or ORACLE_HOME). This host may not run Grid Infrastructure.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg 'crsctl not found; not a GI host or wrong GridHome'
    exit $script:EX_PRECHECK
}

# Run a read-only command, append (redacted) output to the report. Never fatal:
# a partial snapshot is still useful, so we record per-command exit and continue.
function Invoke-Section {
    param([string]$Title, [string]$Exe, [string[]]$CmdArgs)
    Add-Content -LiteralPath $report -Value ''
    Add-Content -LiteralPath $report -Value '=================================================================='
    Add-Content -LiteralPath $report -Value "## $Title"
    Add-Content -LiteralPath $report -Value "## cmd: $Exe $($CmdArgs -join ' ')"
    Add-Content -LiteralPath $report -Value '=================================================================='
    $rc = 0
    try {
        $out = & $Exe @CmdArgs 2>&1
        $rc  = $LASTEXITCODE
        ($out | Out-String) | Invoke-OdbRedact | ForEach-Object {
            Add-Content -LiteralPath $report -Value $_
        }
    } catch {
        Add-Content -LiteralPath $report -Value "## ERROR: $($_.Exception.Message)"
        $rc = 1
    }
    Add-Content -LiteralPath $report -Value "## (exit=$rc)"
}

@(
    "Oracle Clusterware diagnostic snapshot",
    "generated: $stamp (UTC)",
    "host: $env:COMPUTERNAME",
    "grid_home: $(if ($GridHome) { $GridHome } else { '<unset>' })"
) | Set-Content -LiteralPath $report -Encoding utf8

# ---- Cluster-wide CRS state ------------------------------------------------
Invoke-Section -Title 'CRS stack status (this node)' -Exe $Crsctl -CmdArgs @('check','crs')
Invoke-Section -Title 'Cluster-wide CRS check'       -Exe $Crsctl -CmdArgs @('check','cluster')
Invoke-Section -Title 'CRS active version'           -Exe $Crsctl -CmdArgs @('query','crs','activeversion')
Invoke-Section -Title 'CRS softwareversion'          -Exe $Crsctl -CmdArgs @('query','crs','softwareversion')
Invoke-Section -Title 'CSS vote disk(s)'             -Exe $Crsctl -CmdArgs @('query','css','votedisk')

# ---- Resource state --------------------------------------------------------
Invoke-Section -Title 'All cluster resources (-t)'   -Exe $Crsctl -CmdArgs @('status','resource','-t')
Invoke-Section -Title 'Cluster resources init -t'    -Exe $Crsctl -CmdArgs @('status','resource','-t','-init')

# ---- Node membership -------------------------------------------------------
if ($Olsnodes) { Invoke-Section -Title 'Cluster nodes (olsnodes -n -i -s -t)' -Exe $Olsnodes -CmdArgs @('-n','-i','-s','-t') }

# ---- OCR health ------------------------------------------------------------
if ($Ocrcheck) { Invoke-Section -Title 'OCR check (summary)' -Exe $Ocrcheck -CmdArgs @() }

# ---- srvctl topology -------------------------------------------------------
if ($Srvctl) {
    Invoke-Section -Title 'srvctl status scan'          -Exe $Srvctl -CmdArgs @('status','scan')
    Invoke-Section -Title 'srvctl status scan_listener' -Exe $Srvctl -CmdArgs @('status','scan_listener')
    Invoke-Section -Title 'srvctl status nodeapps'      -Exe $Srvctl -CmdArgs @('status','nodeapps')
    Invoke-Section -Title 'srvctl status asm -detail'   -Exe $Srvctl -CmdArgs @('status','asm','-detail')
    try {
        $dbs = & $Srvctl config database 2>$null
        foreach ($db in $dbs) {
            if (-not $db) { continue }
            Invoke-Section -Title "srvctl status database -d $db" -Exe $Srvctl -CmdArgs @('status','database','-d',$db)
            Invoke-Section -Title "srvctl status service -d $db"  -Exe $Srvctl -CmdArgs @('status','service','-d',$db)
        }
    } catch { }
}

# ---- Optional cluvfy health stage (read-only) ------------------------------
if ($Cluvfy) {
    Invoke-Section -Title 'cluvfy comp healthcheck (summary)' -Exe $Cluvfy -CmdArgs @('comp','healthcheck','-collect','cluster','-bestpractice')
}

Add-Content -LiteralPath $report -Value ''
Add-Content -LiteralPath $report -Value '## snapshot complete'

[Console]::Error.WriteLine("Clusterware snapshot written to: $report")
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'clusterware_snapshot_written' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ report = $report } -Msg 'read-only clusterware diagnostic snapshot collected'
exit $script:EX_OK
