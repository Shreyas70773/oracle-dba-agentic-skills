# TIER: T1/T2 | OBSERVE+REVERSIBLE | assess=T1 read-only ; add=T2 (--dry-run default ; --execute to act)
#
# Standby Redo Log (SRL) management for Oracle 19c & 23ai, EE, Data Guard.
# Behaviour-equivalent to standby_redo_management.sh.
#
# DG best practice: SRL groups per thread = (online redo groups per thread) + 1,
# each SRL member size = the LARGEST online redo log (exact match).
#
# Subcommands:
#   assess                         (T1) report SRL vs online-log layout, runs immediately.
#   add -Group N -Thread T -Bytes B -Member PATH
#                                  (T2) add ONE standby redo log group. Idempotent:
#                                  group already present -> no-op. --dry-run default.
#
# In-DB DDL runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials.
#
# Usage:
#   .\standby_redo_management.ps1 assess
#   .\standby_redo_management.ps1 add -Group 21 -Thread 1 -Bytes 209715200 -Member +REDO [--execute]
#   .\standby_redo_management.ps1 add -Group 21 -Thread 1 -Bytes 209715200 `
#       -Member C:/oradata/STBY/srl21.log [--execute]
#
# Exit codes: see _common conventions.

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [int]$Group,
    [int]$Thread = 1,
    [long]$Bytes,
    [string]$Member,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'data-guard'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('assess','add')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected assess|add).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

# Reject any unknown remaining argument (parity with the .sh unknown-argument guard).
foreach ($a in $Rest) {
    if ($a -ne '--execute' -and $a -ne '--dry-run') {
        [Console]::Error.WriteLine("ERROR: unknown argument '$a'")
        Show-Usage
        exit $script:EX_USAGE
    }
}

# ============================ ASSESS (T1) ==================================
if ($Subcommand -eq 'assess') {
    $Tier = 'T1'
    Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'assess standby redo log layout (read-only)'
    if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task 'srl-assess' -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
        exit $script:EX_CONNECT
    }
    $rc = Connect-Db -Skill $Skill -Task 'srl-assess' -Sql "@$SqlDir/standby_redo_assess.sql"
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task 'srl-assess' -Tier $Tier -DryRun $false -Outcome ok -Msg 'standby redo log layout reported'
    exit $script:EX_OK
}

# ============================ ADD (T2) =====================================
$Tier = 'T2'
$Task = 'srl-add'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'add standby redo log group ; --dry-run default ; --execute to act'

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# ---- validate args ----
if (-not $Group -or $Group -le 0) {
    [Console]::Error.WriteLine("ERROR: -Group is required and must be a positive integer for 'add'.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Group'
    exit $script:EX_USAGE
}
if (-not $Thread -or $Thread -le 0) {
    [Console]::Error.WriteLine("ERROR: -Thread must be a positive integer.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid -Thread'
    exit $script:EX_USAGE
}
if (-not $Bytes -or $Bytes -le 0) {
    [Console]::Error.WriteLine("ERROR: -Bytes is required and must be a positive integer for 'add'.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid -Bytes'
    exit $script:EX_USAGE
}
if (-not $Member) {
    [Console]::Error.WriteLine("ERROR: -Member is required for 'add' (e.g. +REDO for ASM/OMF, or a full path).")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Member'
    exit $script:EX_USAGE
}
if ($Member -match '.+/.+@' -or $Member -match '(?i)password=') {
    [Console]::Error.WriteLine("ERROR: -Member looks like it contains a credential; pass a file path or ASM disk group only.")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext-looking member rejected'
    exit $script:EX_SECRET
}

$defines = "SRL_GROUP=$Group`nDEFINE SRL_THREAD=$Thread`nDEFINE SRL_BYTES=$Bytes`nDEFINE SRL_MEMBER=$Member"

# ---- DRY-RUN path ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would run on dba_ai_conn -----')
    if ($Member.Substring(0,1) -eq '+') {
        [Console]::Error.WriteLine("ALTER DATABASE ADD STANDBY LOGFILE THREAD $Thread GROUP $Group SIZE $Bytes;")
    } else {
        [Console]::Error.WriteLine("ALTER DATABASE ADD STANDBY LOGFILE THREAD $Thread GROUP $Group ('$Member') SIZE $Bytes;")
    }
    [Console]::Error.WriteLine("(idempotent: if group $Group already exists as a standby log, the action is a no-op)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ group = $Group; thread = $Thread; bytes = $Bytes } -Msg 'dry-run preview; --execute to add standby redo log'
    exit $script:EX_OK
}

# ---- EXECUTE path ----
# Precheck: SRL size must match the largest online redo log size exactly.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'SRL size matches largest online redo log' -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/standby_redo_assess.sql" | Out-String)
    $m = [regex]::Match($out, 'KEYVAL online_max_mb=(\d+)')
    if (-not $m.Success) { throw 'could not read online_max_mb' }
    $onlineMb = [int]$m.Groups[1].Value
    $wantMb = [int]($Bytes / 1048576)
    if ($onlineMb -ne $wantMb) { throw "SRL size $wantMb MB does not match online redo $onlineMb MB" }
}
if ($rc -ne $script:EX_OK) {
    [Console]::Error.WriteLine("ERROR: -Bytes does not match the largest online redo log size. SRLs MUST match exactly")
    [Console]::Error.WriteLine("       or transport silently ignores them. Run 'assess' to see online_max_mb.")
    exit $script:EX_PRECHECK
}

$rc = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE $defines`n@$SqlDir/standby_redo_add.sql"
if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; group = $Group } -Msg 'add standby redo log failed'
    exit $script:EX_GENERAL
}

$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "standby redo log group $Group present" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM v`$standby_log WHERE group# = $Group;" | Out-String)
    if ($out -notmatch '(^|\s)1(\s|$)') { throw 'standby redo log group not present after add' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'srl_group_added' -Value "$Group"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ group = $Group; thread = $Thread } -Msg 'standby redo log ensured'
exit $script:EX_OK
