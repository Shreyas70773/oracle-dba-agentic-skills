# TIER: T2 | REVERSIBLE | VM bootstrap for oracle-dba-super on Windows ; --dry-run default ; -Execute to act
#
# Behaviour-equivalent to bootstrap.sh. Prepares a Windows DB VM / host to run this library:
#   1. Verify SQLcl >= 25.2 and a JRE 17/21.
#   2. Confirm the least-privilege saved connection exists (or print the exact save command).
#   3. Register the official SQLcl MCP server with Claude Code (idempotent).
#   4. Create the canonical log directory.
#   5. (optional) Print Windows Task Scheduler import guidance for a domain.
#
# NEVER takes a database password as an argument; the operator saves it via conn -save -savepwd.
#
# Usage:
#   .\bootstrap.ps1 [-SqlclBin C:\path\to\sql.exe] [-Conn dba_ai_conn] [-RegisterMcp]
#                   [-Schedule <domain>] [-Execute]
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect/prereq).

[CmdletBinding()]
param(
    [string]$SqlclBin = $(if ($env:ODB_SQLCL_BIN) { $env:ODB_SQLCL_BIN } else { 'sql' }),
    [string]$Conn = 'dba_ai_conn',
    [switch]$RegisterMcp,
    [string]$Schedule = '',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'bootstrap'; $Task = 'vm-setup'; $Tier = 'T2'
. "$PSScriptRoot/../_common/scripts/lib.ps1"
$RootDir = (Resolve-Path "$PSScriptRoot/..").Path

function Show-Usage { Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 | ForEach-Object { $_ -replace '^#\s?','' } }
if ($Help) { Show-Usage; exit $script:EX_OK }

$argv = @(); if ($Execute) { $argv += '--execute' } elseif ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
$dry = [bool]$global:ODB_DRY_RUN
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'VM bootstrap ; --dry-run default ; -Execute to act'

$fail = 0

# ---- 1. SQLcl >= 25.2 ----
[Console]::Error.WriteLine('== [1/5] SQLcl version ==')
$sqlCmd = Get-Command $SqlclBin -ErrorAction SilentlyContinue
if ($sqlCmd) {
    $vtxt = (& $SqlclBin -V 2>&1 | Out-String)
    $m = [regex]::Match($vtxt, '(\d+)\.(\d+)')
    if ($m.Success -and ([int]$m.Groups[1].Value -gt 25 -or ([int]$m.Groups[1].Value -eq 25 -and [int]$m.Groups[2].Value -ge 2))) {
        [Console]::Error.WriteLine("  OK: SQLcl $($m.Value) ( >= 25.2 )")
    } else { [Console]::Error.WriteLine("  WARN: SQLcl $($m.Value) below 25.2 - MCP requires 25.2+. Upgrade (winget upgrade Oracle.SQLcl)."); $fail = 1 }
} else { [Console]::Error.WriteLine("  WARN: '$SqlclBin' not found. Install SQLcl 25.2+ or pass -SqlclBin."); $fail = 1 }

# ---- 2. JRE 17/21 ----
[Console]::Error.WriteLine('== [2/5] Java runtime ==')
$javaCmd = Get-Command java -ErrorAction SilentlyContinue
if ($javaCmd) {
    $jtxt = (& java -version 2>&1 | Out-String)
    $jm = [regex]::Match($jtxt, '"(\d+)')
    $jv = if ($jm.Success) { [int]$jm.Groups[1].Value } else { 0 }
    if ($jv -ge 17) { [Console]::Error.WriteLine("  OK: Java $jv ( >= 17 )") }
    else { [Console]::Error.WriteLine("  WARN: Java $jv below 17 - SQLcl MCP needs JRE 17 or 21."); $fail = 1 }
} else { [Console]::Error.WriteLine('  WARN: java not found. Install JRE 17/21 or set JAVA_HOME in the MCP config.'); $fail = 1 }

# ---- 3. Saved connection (no password handled here) ----
[Console]::Error.WriteLine("== [3/5] Saved connection '$Conn' ==")
$dbtools = Join-Path $env:USERPROFILE '.dbtools'
$found = (Test-Path $dbtools) -and @(Get-ChildItem -Recurse -ErrorAction SilentlyContinue $dbtools | Where-Object { $_.Name -match [regex]::Escape($Conn) }).Count -gt 0
if ($found) { [Console]::Error.WriteLine("  OK: a connection matching '$Conn' appears to exist in ~/.dbtools.") }
else {
    [Console]::Error.WriteLine('  ACTION REQUIRED: save the least-privilege connection yourself (password stored in the wallet):')
    [Console]::Error.WriteLine("      $SqlclBin /nolog")
    [Console]::Error.WriteLine("      SQL> conn -save $Conn -savepwd <DBA_AI_USER>/<pwd>@//<host>:1521/<service>")
    [Console]::Error.WriteLine('    Create the user least-privilege first - see knowledge/security/privilege-management.md')
}

# ---- 4. Claude Code MCP registration (idempotent) ----
[Console]::Error.WriteLine('== [4/5] Claude Code MCP registration ==')
$absSql = if ($sqlCmd) { $sqlCmd.Source } else { $SqlclBin }
if ($RegisterMcp) {
    if (Get-Command claude -ErrorAction SilentlyContinue) {
        $list = (& claude mcp list 2>&1 | Out-String)
        if ($list -match 'sqlcl') { [Console]::Error.WriteLine("  noop: MCP server 'sqlcl' already registered.") }
        elseif ($dry) { [Console]::Error.WriteLine("  [dry-run] would run: claude mcp add sqlcl `"$absSql`" -- -mcp") }
        else { & claude mcp add sqlcl "$absSql" -- -mcp; [Console]::Error.WriteLine("  OK: registered MCP server 'sqlcl'.") }
        $opsPy = Join-Path $RootDir 'mcp-server\oracle_dba_ops_mcp.py'
        if ($list -match 'oracle-dba-ops') { [Console]::Error.WriteLine("  noop: MCP server 'oracle-dba-ops' already registered.") }
        elseif ($dry) { [Console]::Error.WriteLine("  [dry-run] would run: claude mcp add oracle-dba-ops python `"$opsPy`"") }
        else { & claude mcp add oracle-dba-ops python "$opsPy"; [Console]::Error.WriteLine("  OK: registered MCP server 'oracle-dba-ops'.") }
    } else {
        [Console]::Error.WriteLine('  WARN: claude CLI not found; add both manually to .mcp.json:')
        [Console]::Error.WriteLine('    {"mcpServers":{"sqlcl":{"command":"' + $absSql + '","args":["-mcp"]},"oracle-dba-ops":{"command":"python","args":["' + (Join-Path $RootDir 'mcp-server\oracle_dba_ops_mcp.py') + '"]}}}')
    }
} else {
    [Console]::Error.WriteLine('  skipped (pass -RegisterMcp to register sqlcl + oracle-dba-ops). Commands:')
    [Console]::Error.WriteLine("    claude mcp add sqlcl `"$absSql`" -- -mcp")
    [Console]::Error.WriteLine("    claude mcp add oracle-dba-ops python `"$(Join-Path $RootDir 'mcp-server\oracle_dba_ops_mcp.py')`"")
}

# ---- 5. Canonical log directory ----
[Console]::Error.WriteLine('== [5/5] Log directory C:/ProgramData/oracle-dba/logs ==')
$logRoot = 'C:/ProgramData/oracle-dba/logs'
if (Test-Path $logRoot) { [Console]::Error.WriteLine("  noop: $logRoot exists.") }
elseif ($dry) { [Console]::Error.WriteLine("  [dry-run] would: New-Item -ItemType Directory -Force $logRoot") }
else { New-Item -ItemType Directory -Force -Path $logRoot | Out-Null; [Console]::Error.WriteLine("  OK: created $logRoot.") }

# ---- optional scheduler guidance ----
if ($Schedule) {
    [Console]::Error.WriteLine("== [+] Task Scheduler for domain '$Schedule' ==")
    $xml = Join-Path $RootDir "$Schedule/cron/task-scheduler.xml"
    if (Test-Path $xml) {
        [Console]::Error.WriteLine("  Import with: schtasks /Create /XML `"$xml`" /TN `"oracle-dba-$Schedule`"")
    } else { [Console]::Error.WriteLine("  WARN: $xml not found.") }
}

if ($dry) {
    [Console]::Error.WriteLine('[dry-run] preview complete. Re-run with -Execute (and -RegisterMcp) to apply.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ conn = $Conn } -Msg 'bootstrap preview'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ conn = $Conn; prereq_fail = $fail } -Msg 'bootstrap applied'
}
if ($fail -eq 0) { exit $script:EX_OK } else { exit $script:EX_CONNECT }
