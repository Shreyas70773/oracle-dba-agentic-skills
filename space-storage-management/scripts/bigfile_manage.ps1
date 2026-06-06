# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; resize/autoextend=T2 (--dry-run default ; --execute)
#
# bigfile_manage.ps1 - Manage a BIGFILE tablespace's single datafile via the SQLcl
# saved connection dba_ai_conn (wallet). Behaviour-equivalent to bigfile_manage.sh.
# In-DB DDL lives in sql/bigfile_manage.sql.
#
# Subcommands:
#   info       (T1) print the bigfile's size/autoextend. Read-only, runs now.
#   resize     (T2) GROW the bigfile to an absolute size (-Size 80G). GROW-ONLY:
#                   target <= current -> NOOP. Shrinking is T3 (runbooks.md#datafile-segment-shrink).
#   autoextend (T2) set AUTOEXTEND ON NEXT <-Next> MAXSIZE <-Max>.
#
# Idempotent: resize to same/lower size = NOOP; identical autoextend = NOOP.
# Refuses if the tablespace is not bigfile. --dry-run default for resize/autoextend.
#
# Args: -Name NAME ; -Size 80G ; -Next 1G ; -Max 200G|UNLIMITED ; --execute|--dry-run
# Secrets: wallet only. Stable across Oracle 19c & 23ai EE.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Name,
    [string]$Size,
    [string]$Next,
    [string]$Max,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill  = 'storage'
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 26 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('info','resize','autoextend')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected info|resize|autoextend).")
    Show-Usage; exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Name {
    param([string]$Tier)
    if (-not $Name) {
        [Console]::Error.WriteLine('ERROR: -Name is required.')
        Write-LogEvent -Skill $Skill -Task "bf-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Name'
        exit $script:EX_USAGE
    }
    if ($Name -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
        [Console]::Error.WriteLine("ERROR: -Name '$Name' is not a valid identifier.")
        Write-LogEvent -Skill $Skill -Task "bf-$Subcommand" -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid tablespace name'
        exit $script:EX_USAGE
    }
}
function Test-SizeStr {
    param([string]$V, [bool]$AllowUnlimited = $false)
    if ($AllowUnlimited -and $V -and $V.ToUpper() -eq 'UNLIMITED') { return $true }
    return ($V -match '^[0-9]+[KMGTkmgt]$')
}

# ============================ INFO (T1) ====================================
if ($Subcommand -eq 'info') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'bigfile info (read-only)'
    Test-Name -Tier $Tier
    $defines = "DEFINE TS_NAME=$Name`nDEFINE BF_OP=INFO`nDEFINE BF_SIZE=0`nDEFINE AE_NEXT=0`nDEFINE AE_MAX=0"
    $rc = Connect-Db -Skill $Skill -Task 'bf-info' -Sql "$defines`n@$SqlDir/bigfile_manage.sql"
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'bf-info' -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name } -Msg 'bigfile info reported'
    exit $script:EX_OK
}

# ============================ RESIZE / AUTOEXTEND (T2) =====================
$Tier = 'T2'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Test-Name -Tier $Tier

$BfOp = ''; $BfSize = '0'; $AeNext = '0'; $AeMax = '0'
if ($Subcommand -eq 'resize') {
    $Task = 'bf-resize'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'GROW bigfile tablespace ; --dry-run default ; --execute to act'
    if (-not (Test-SizeStr -V $Size)) {
        [Console]::Error.WriteLine('ERROR: -Size (e.g. 80G) is required for resize.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid/missing -Size'
        exit $script:EX_USAGE
    }
    $BfOp = 'RESIZE'; $BfSize = $Size
} else {
    $Task = 'bf-autoextend'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'set bigfile autoextend ; --dry-run default ; --execute to act'
    if (-not (Test-SizeStr -V $Next) -or -not (Test-SizeStr -V $Max -AllowUnlimited $true)) {
        [Console]::Error.WriteLine('ERROR: -Next (e.g. 1G) and -Max (e.g. 200G|UNLIMITED) are required for autoextend.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid/missing -Next/-Max'
        exit $script:EX_USAGE
    }
    $BfOp = 'AUTOEXTEND'; $AeNext = $Next; $AeMax = $Max
}

$defines = "DEFINE TS_NAME=$Name`nDEFINE BF_OP=$BfOp`nDEFINE BF_SIZE=$BfSize`nDEFINE AE_NEXT=$AeNext`nDEFINE AE_MAX=$AeMax"

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    if ($BfOp -eq 'RESIZE') {
        [Console]::Error.WriteLine("----- [dry-run] would GROW bigfile '$Name' to $BfSize (no-op if already >=) -----")
    } else {
        [Console]::Error.WriteLine("----- [dry-run] would set autoextend on '$Name' NEXT $AeNext MAXSIZE $AeMax -----")
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ name = $Name; op = $BfOp } -Msg 'dry-run preview; --execute to act'
    exit $script:EX_OK
}

# ---- precheck: tablespace exists and IS bigfile ----
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "$Name exists and is bigfile" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT bigfile FROM dba_tablespaces WHERE tablespace_name=UPPER('$Name');" | Out-String)
    if ($out -notmatch '(?i)YES') { throw 'not a bigfile tablespace or not found' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

# ---- act ----
$rc = Connect-Db -Skill $Skill -Task $Task -Sql "$defines`n@$SqlDir/bigfile_manage.sql"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; name = $Name; op = $BfOp } -Msg "bigfile $BfOp failed"
    exit $script:EX_GENERAL
}

# ---- postcheck ----
if ($BfOp -eq 'AUTOEXTEND') {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "autoextend ON for $Name" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT autoextensible FROM dba_data_files WHERE tablespace_name=UPPER('$Name');" | Out-String)
        if ($out -notmatch '(?i)YES') { throw 'autoextend not ON after apply' }
    }
} else {
    $rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "bigfile $Name present after resize" -ScriptBlock {
        $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_data_files WHERE tablespace_name=UPPER('$Name');" | Out-String)
        if ($out -notmatch '(^|\s)1(\s|$)') { throw 'unexpected datafile count for bigfile' }
    }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key "bigfile_$($BfOp.ToLower())" -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ name = $Name; op = $BfOp } -Msg "bigfile $BfOp applied and verified"
exit $script:EX_OK
