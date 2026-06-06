# Install + validate oracle-dba-super (npx-skills style) on Windows.
#
#   .\install.ps1 [-Dest DIR] [-RegisterMcp] [-ValidateOnly] [-Execute]
#
# Validation suite (no Oracle DB required): PowerShell-parse every action .ps1, the MCP self-test,
# and structural checks (24 domains, knowledge vendored, NOTICE present).
[CmdletBinding()]
param(
    [string]$Dest = (Join-Path $env:USERPROFILE '.claude\skills\oracle-dba-super'),
    [switch]$RegisterMcp,
    [switch]$ValidateOnly,
    [switch]$Execute
)
$ErrorActionPreference = 'Stop'
$Src = $PSScriptRoot
$py = (Get-Command python -ErrorAction SilentlyContinue) ; if (-not $py) { $py = Get-Command py -ErrorAction SilentlyContinue }

if (-not $ValidateOnly -and $Src -ne $Dest) {
    Write-Output "== installing -> $Dest =="
    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    Copy-Item -Recurse -Force "$Src\*" $Dest
    $Tree = $Dest
} else { $Tree = $Src }

Write-Output "== validating $Tree =="
$rc = 0

Write-Output "-- PowerShell parse (action .ps1) --"
$ps1 = Get-ChildItem -Path $Tree -Recurse -Filter *.ps1 -File | Where-Object { $_.FullName -notmatch '\\knowledge\\' }
$t=0;$f=0
foreach ($x in $ps1) { $t++; $e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile($x.FullName,[ref]$null,[ref]$e); if ($e -and $e.Count) { $f++; Write-Output "  FAIL $($x.Name): $($e[0].Message)" } }
Write-Output ("  parse: {0}/{1} OK" -f ($t-$f),$t); if ($f -gt 0) { $rc = 1 }

Write-Output "-- MCP self-test --"
if ($py) { & $py.Source (Join-Path $Tree 'mcp-server\selftest.py'); if ($LASTEXITCODE -ne 0) { $rc = 1 } }
else { Write-Output "  SKIP: no python found (MCP server needs python at runtime)"; $rc = 1 }

Write-Output "-- structure --"
$ndom = (Get-ChildItem -Path $Tree -Directory | Where-Object { $_.Name -notin @('_common','knowledge','references','bootstrap','mcp-server') -and (Test-Path (Join-Path $_.FullName 'SKILL.md')) }).Count
if ($ndom -ge 24) { Write-Output "  OK: $ndom action domains" } else { Write-Output "  FAIL: only $ndom domains"; $rc = 1 }
$kn = (Get-ChildItem -Path (Join-Path $Tree 'knowledge') -Recurse -Filter *.md -ErrorAction SilentlyContinue).Count
if ($kn -ge 100) { Write-Output "  OK: knowledge vendored ($kn md)" } else { Write-Output "  FAIL: knowledge missing"; $rc = 1 }
if ((Test-Path (Join-Path $Tree 'NOTICE.md')) -and (Test-Path (Join-Path $Tree 'knowledge\UPL-LICENSE.txt'))) { Write-Output "  OK: UPL NOTICE + license present" } else { Write-Output "  FAIL: NOTICE/license missing"; $rc = 1 }

if ($RegisterMcp) {
    Write-Output "== register MCP servers (bootstrap) =="
    $bs = Join-Path $Tree 'bootstrap\bootstrap.ps1'
    if ($Execute) { & $bs -RegisterMcp -Execute } else { & $bs -RegisterMcp }
}

Write-Output ""
if ($rc -eq 0) { Write-Output "RESULT: PASS" } else { Write-Output "RESULT: FAIL" }
exit $rc
