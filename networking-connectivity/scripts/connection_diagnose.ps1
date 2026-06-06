# TIER: T1 | OBSERVE | layered ORA-12xxx connection-error triage (read-only)
#
# Connection error diagnosis (L2 task, T1 because it only OBSERVES) for Oracle 19c &
# 23ai, EE, single_instance / Data Guard. Behaviour-equivalent to
# connection_diagnose.sh. Host operation -> mechanism "script"; the in-DB layer runs
# sql\connection_diagnostics.sql via the wallet-backed saved connection dba_ai_conn.
#
# Localises the most common client-side ORA-12xxx failures by probing each layer
# from the outside in and correlating with in-database facts:
#   ORA-12541 no listener ; ORA-12560 protocol adapter (local svc/SID) ;
#   ORA-12514 unknown SERVICE ; ORA-12505 unknown SID ;
#   ORA-12516/12519/12520 no handler ; ORA-12170 timeout ; TNS-03505 cannot resolve.
#
# Layers:
#   1. tnsping <alias>                 alias resolution + listener reachability
#   2. lsnrctl status [<listener>]     what the listener advertises (READY vs UNKNOWN)
#   3. raw TCP to resolved host:port   firewall/route isolation (optional -Tcp)
#   4. in-DB facts via dba_ai_conn     service_names / instance_name / limits / blocked services
#
# Secrets: none for layers 1-3; layer 4 uses dba_ai_conn (wallet). NEVER plaintext.
#
# Usage:
#   .\connection_diagnose.ps1 -Alias ORCLPDB1
#   .\connection_diagnose.ps1 -Alias ORCLPDB1 -Listener LISTENER -Tcp
#   .\connection_diagnose.ps1 -Alias ORCLPDB1 -NoIndb
#
# Exit codes: see _common conventions. Findings do NOT fail the run (it is a report);
# only an internal error (bad args, missing SQL) is non-zero.

[CmdletBinding()]
param(
    [string]$Alias,
    [string]$Listener,
    [switch]$Tcp,
    [switch]$NoIndb,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Skill = 'networking'
$Task  = 'conn-diag'
$Tier  = 'T1'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Join-Path $PSScriptRoot '..\sql') 'connection_diagnostics.sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 44 |
        ForEach-Object { $_ -replace '^#\s?', '' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

if (-not $Listener) { $Listener = if ($env:ODB_LISTENER) { $env:ODB_LISTENER } else { 'LISTENER' } }

if ($Alias -and ($Alias -notmatch '^[A-Za-z0-9_.$#-]{1,128}$')) {
    [Console]::Error.WriteLine("ERROR: -Alias '$Alias' looks invalid.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid alias'
    exit $script:EX_USAGE
}
if ($Listener -notmatch '^[A-Za-z][A-Za-z0-9_]{0,62}$') {
    [Console]::Error.WriteLine("ERROR: -Listener '$Listener' is not a valid listener name.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid listener name'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'layered ORA-12xxx triage (read-only)'
$findings = 0

# ---- Layer 1: tnsping ----
$tpOut = ''
if ($Alias) {
    if (Get-Command tnsping -ErrorAction SilentlyContinue) {
        [Console]::Error.WriteLine("===== Layer 1: tnsping $Alias =====")
        $tpOut = (& tnsping $Alias 2>&1 | Out-String)
        Write-Output $tpOut
        if ($tpOut -match 'OK') {
            Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key tnsping_ok -Value 1
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ alias = $Alias } -Msg 'tnsping resolved and reached the listener'
        } else {
            Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key tnsping_ok -Value 0
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'tnsping_failed'; alias = $Alias } -Msg 'tnsping failed: alias unresolved (TNS-03505) or listener unreachable (ORA-12541/12170)'
            $findings++
        }
    } else {
        [Console]::Error.WriteLine('WARN: tnsping not on PATH (set ORACLE_HOME\bin); skipping Layer 1.')
    }
}

# ---- Layer 2: lsnrctl status ----
if (Get-Command lsnrctl -ErrorAction SilentlyContinue) {
    [Console]::Error.WriteLine("===== Layer 2: lsnrctl status $Listener =====")
    $lsOut = (& lsnrctl status $Listener 2>&1 | Out-String)
    $lsRc  = $LASTEXITCODE
    Write-Output $lsOut
    if ($lsRc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'listener_down'; listener = $Listener } -Msg "listener '$Listener' not answering (ORA-12541): start it (listener_restart.ps1)"
        $findings++
    } else {
        if ($Alias -and ($lsOut -notmatch '(?i)Service "|Instance "')) {
            [Console]::Error.WriteLine('(note: listener up but advertises no services - dynamic registration may be missing)')
        }
        if ($lsOut -match '(?i)status UNKNOWN') {
            [Console]::Error.WriteLine('(note: a service shows UNKNOWN -> STATIC registration; PMON has not (dynamically) registered it)')
        }
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ listener = $Listener } -Msg 'listener status captured'
    }
} else {
    [Console]::Error.WriteLine('WARN: lsnrctl not on PATH; skipping Layer 2.')
}

# ---- Layer 3: optional raw TCP probe ----
if ($Tcp -and $tpOut) {
    $h = if ($tpOut -match '(?i)HOST\s*=\s*([^)]+)') { $Matches[1].Trim() } else { $null }
    $p = if ($tpOut -match '(?i)PORT\s*=\s*(\d+)')   { [int]$Matches[1] }    else { $null }
    if ($h -and $p) {
        [Console]::Error.WriteLine("===== Layer 3: TCP probe ${h}:${p} =====")
        $ok = $false
        try { $ok = (Test-NetConnection -ComputerName $h -Port $p -WarningAction SilentlyContinue).TcpTestSucceeded } catch { $ok = $false }
        if ($ok) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ host = $h; port = $p } -Msg 'TCP endpoint reachable'
        } else {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'tcp_unreachable'; host = $h; port = $p } -Msg 'TCP endpoint NOT reachable (firewall/route/ORA-12170)'
            $findings++
        }
    } else {
        [Console]::Error.WriteLine('WARN: could not parse HOST/PORT from tnsping output for the TCP probe.')
    }
}

# ---- Layer 4: in-DB facts via dba_ai_conn ----
if (-not $NoIndb) {
    if (-not (Test-Path -LiteralPath $SqlFile)) {
        [Console]::Error.WriteLine("WARN: $SqlFile missing; skipping in-DB layer.")
    } else {
        [Console]::Error.WriteLine('===== Layer 4: in-DB diagnostics via dba_ai_conn =====')
        $indb = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile" | Out-String)
        $rc   = $LASTEXITCODE
        Write-Output $indb
        if ($rc -ne 0 -or $indb -match '(?i)ORA-|SP2-') {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'db_unreachable'; conn = 'dba_ai_conn' } -Msg 'dba_ai_conn could not query the DB (auth/service/listener side) - correlate with Layers 1-3'
            $findings++
        } else {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ conn = 'dba_ai_conn' } -Msg 'in-DB connection diagnostics collected'
        }
    }
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = $findings } -Msg 'connection diagnosis complete WITH findings (review notes above; see references/runbooks.md for deep cases)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = 0 } -Msg 'connection diagnosis complete; no obvious failures at any layer'
}
exit $script:EX_OK
