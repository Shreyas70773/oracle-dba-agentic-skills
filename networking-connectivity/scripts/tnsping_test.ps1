# TIER: T1 | OBSERVE | tnsping + optional connect smoke test (read-only)
#
# Connectivity test for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to tnsping_test.sh. Host operation -> mechanism "script".
# Read-only: probes reachability/resolution only; changes nothing -> T1, self-exec.
#
# Layered probe (each layer localises the failure):
#   1. tnsping <alias>     -> listener endpoint reachable & alias resolvable?
#   2. (optional) TCP      -> can we open host:port (firewall/route)?
#   3. (optional) connect  -> does a real login via dba_ai_conn succeed (auth + service)?
#
# The DB-connect layer uses the wallet-backed saved connection dba_ai_conn via
# Connect-Db (NEVER plaintext). tnsping/TCP need no credentials. First responder for
# ORA-12541 / ORA-12514 / ORA-12505 / ORA-12170 / TNS-03505.
#
# Usage:
#   .\tnsping_test.ps1 -Alias ORCLPDB1 -Count 3
#   .\tnsping_test.ps1 -Alias ORCLPDB1 -Tcp
#   .\tnsping_test.ps1 -Connect
#   .\tnsping_test.ps1 -Alias ORCLPDB1 -Tcp -Connect
#
# Exit codes: see _common conventions (0 = all requested probes passed).

[CmdletBinding()]
param(
    [string]$Alias,
    [int]$Count = 3,
    [switch]$Tcp,
    [switch]$Connect,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'networking'
$Task  = 'tnsping'
$Tier  = 'T1'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 32 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if ($Alias -and ($Alias -notmatch '^[A-Za-z0-9_.$#-]{1,128}$')) {
    [Console]::Error.WriteLine("ERROR: -Alias '$Alias' looks invalid (or contains forbidden characters).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid alias'
    exit $script:EX_USAGE
}
if (-not $Alias -and -not $Connect) {
    [Console]::Error.WriteLine('ERROR: provide -Alias for tnsping, and/or -Connect for a DB smoke test.')
    Show-Usage; exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'tnsping/TCP/connect probe (read-only)'
$OverallRc = $script:EX_OK

# ---- Layer 1: tnsping ----
if ($Alias) {
    if (-not (Get-Command tnsping -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('WARN: tnsping not on PATH (set ORACLE_HOME\bin); skipping tnsping layer.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; alias = $Alias } -Msg 'tnsping binary not found'
        $OverallRc = $script:EX_GENERAL
    } else {
        [Console]::Error.WriteLine("----- tnsping $Alias ($Count) -----")
        $tpOut = (& tnsping $Alias $Count 2>&1 | Out-String)
        Write-Output $tpOut
        if ($tpOut -match 'OK') {
            $est = if ($tpOut -match 'OK \(\d+ msec\)') { $Matches[0] } else { 'OK' }
            Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key tnsping_ok -Value 1
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ alias = $Alias; result = $est } -Msg 'tnsping resolved and reached the listener'
        } else {
            Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key tnsping_ok -Value 0
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; alias = $Alias } -Msg 'tnsping failed (alias unresolved or listener unreachable)'
            $OverallRc = $script:EX_GENERAL
        }

        # ---- Layer 2: optional raw TCP probe ----
        if ($Tcp) {
            $h = if ($tpOut -match '(?i)HOST\s*=\s*([^)]+)') { $Matches[1].Trim() } else { $null }
            $p = if ($tpOut -match '(?i)PORT\s*=\s*(\d+)')   { [int]$Matches[1] }    else { $null }
            if ($h -and $p) {
                [Console]::Error.WriteLine("----- TCP probe ${h}:${p} -----")
                $ok = $false
                try { $ok = (Test-NetConnection -ComputerName $h -Port $p -WarningAction SilentlyContinue).TcpTestSucceeded } catch { $ok = $false }
                if ($ok) {
                    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ alias = $Alias; host = $h; port = $p } -Msg 'TCP endpoint reachable'
                } else {
                    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; alias = $Alias; host = $h; port = $p } -Msg 'TCP endpoint NOT reachable (firewall/route/listener down)'
                    $OverallRc = $script:EX_GENERAL
                }
            } else {
                [Console]::Error.WriteLine('WARN: could not parse HOST/PORT from tnsping output for the TCP probe.')
            }
        }
    }
}

# ---- Layer 3: optional DB connect smoke test via dba_ai_conn (wallet) ----
if ($Connect) {
    [Console]::Error.WriteLine('----- DB connect smoke test via dba_ai_conn -----')
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT 'CONNECT_OK ' || instance_name AS probe FROM v`$instance;" | Out-String)
    if ($out -match 'CONNECT_OK') {
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key db_connect_ok -Value 1
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ conn = 'dba_ai_conn' } -Msg 'DB connect succeeded (auth + service resolution OK)'
    } else {
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key db_connect_ok -Value 0
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT; conn = 'dba_ai_conn' } -Msg 'DB connect FAILED (see connection_diagnose.ps1 for ORA-12xxx triage)'
        if ($OverallRc -eq $script:EX_OK) { $OverallRc = $script:EX_CONNECT }
    }
}

if ($OverallRc -eq $script:EX_OK) { [Console]::Error.WriteLine('All requested connectivity probes passed.') }
exit $OverallRc
