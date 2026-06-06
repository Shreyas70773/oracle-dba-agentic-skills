# TIER: T1 | OBSERVE | read-only secure-destruction readiness + evidence snapshot
#
# Secure data destruction readiness (L3 task; the read-only ASSESSMENT half is T1
# here, the actual DESTRUCTION - crypto-erase / OS wipe / media shred - is T3 ->
# references\runbooks.md#secure-destruction). For Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to
# destruction_readiness.sh.
#
# What it does:
#   * Runs sql/destruction_readiness.sql through the SQLcl saved connection
#     dba_ai_conn (wallet): TDE keystore status, encrypted vs unencrypted
#     tablespaces (crypto-erase viability), datafile paths to wipe. NEVER prints
#     key material and NEVER destroys anything.
#   * Pure read-only: no DML/DDL, no -Execute. Emits KEYVAL + a metric.
#
# Usage:
#   .\destruction_readiness.ps1 [-Help]
#
# Exit codes: 0 ok, 4 connect.

[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'destruction-readiness'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../../sql'

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only secure-destruction readiness ; destroys nothing'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 19 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

# Connect-Db signals failure via its RETURN VALUE (last pipeline element), not
# $LASTEXITCODE. Capture the whole stream, split off the trailing rc, keep the text.
$res = @(Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/destruction_readiness.sql")
$rc  = if ($res.Count -gt 0) { $res[-1] } else { $script:EX_CONNECT }
$out = if ($res.Count -gt 1) { ($res[0..($res.Count - 2)] | Out-String) } else { '' }
Write-Output $out

if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "destruction readiness report failed (rc=$rc)"
    exit $script:EX_CONNECT
}

$ce = 'UNKNOWN'
$m = [regex]::Match($out, '(?m)^KEYVAL crypto_erase_viable=([A-Za-z]+)')
if ($m.Success) {
    $ce = $m.Groups[1].Value
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'crypto_erase_viable' -Value $ce
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ crypto_erase_viable = $ce } -Msg 'secure-destruction readiness assessed'
exit $script:EX_OK
