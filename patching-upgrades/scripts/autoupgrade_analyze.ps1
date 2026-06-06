# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# autoupgrade_analyze.ps1 - Drive Oracle AutoUpgrade (autoupgrade.jar) in SAFE modes only:
# ANALYZE (read-only) and FIXUPS (reversible). Behaviour-equivalent to autoupgrade_analyze.sh.
# Generates/refreshes the AutoUpgrade config from env. The DESTRUCTIVE DEPLOY/UPGRADE phase
# is TIER 3: this script REFUSES it, prints the runbook pointer, exits EX_APPROVAL.
# Run the upgrade itself from references/runbooks.md#autoupgrade.
#
#   --dry-run (DEFAULT)  print config + the exact java -jar autoupgrade.jar command.
#   --execute            run autoupgrade.jar in -mode analyze (read-only) or fixups (reversible).
#   --mode analyze|fixups   (default analyze). deploy/upgrade rejected (T3).
#
# Tunables (env; NEVER credentials - AutoUpgrade uses OS/wallet auth):
#   ODB_AU_JAR, ODB_AU_JAVA, ODB_AU_SID (req), ODB_AU_SOURCE_HOME (req),
#   ODB_AU_TARGET_HOME (req), ODB_AU_TARGET_VER (23), ODB_AU_CONFIG, ODB_AU_LOGDIR.
# 19c -> 23ai: always use the TARGET (newer) home's autoupgrade.jar.

param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @())

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'patching'
$Task  = 'autoupgrade-analyze'
$Tier  = 'T2'
$Runbook = '.claude/skills/oracle-dba/patching-upgrades/references/runbooks.md#autoupgrade'

$Mode = 'analyze'

$AuSid        = if ($env:ODB_AU_SID) { $env:ODB_AU_SID } else { '' }
$AuSourceHome = if ($env:ODB_AU_SOURCE_HOME) { $env:ODB_AU_SOURCE_HOME } else { '' }
$AuTargetHome = if ($env:ODB_AU_TARGET_HOME) { $env:ODB_AU_TARGET_HOME } else { '' }
$AuTargetVer  = if ($env:ODB_AU_TARGET_VER) { $env:ODB_AU_TARGET_VER } else { '23' }
$AuConfig     = if ($env:ODB_AU_CONFIG) { $env:ODB_AU_CONFIG } else { (Join-Path $env:TEMP ("odb_autoupgrade_" + $(if ($AuSid) { $AuSid } else { 'db' }) + '.cfg')) }
$AuLogDir     = if ($env:ODB_AU_LOGDIR) { $env:ODB_AU_LOGDIR } else { 'C:/ProgramData/oracle-dba/logs/patching/autoupgrade' }
$AuJar        = if ($env:ODB_AU_JAR) { $env:ODB_AU_JAR } else { (Join-Path $(if ($AuTargetHome) { $AuTargetHome } else { $env:ORACLE_HOME }) 'rdbms/admin/autoupgrade.jar') }
$AuJava       = if ($env:ODB_AU_JAVA) { $env:ODB_AU_JAVA } else { '' }

function Show-Usage {
    Write-Output @"
Usage: autoupgrade_analyze.ps1 [--mode analyze|fixups] [--dry-run|--execute]
  --mode analyze   (default) read-only pre-upgrade checks.
  --mode fixups    apply REVERSIBLE pre-upgrade fixups.
  deploy/upgrade   REJECTED here (TIER 3). Use: $Runbook
  --dry-run        DEFAULT: print config + command, change nothing.
  --execute        run the chosen safe mode for real.
Config from ODB_AU_* env. Never pass credentials.
"@
}

for ($i = 0; $i -lt $Args.Count; $i++) {
    switch ($Args[$i]) {
        '--mode'  {
            # Validate the --mode value explicitly so a trailing/empty --mode produces a
            # documented EX_USAGE via Write-LogEvent (behaviour-equivalent to the .sh),
            # rather than silently leaving $Mode empty -> mis-rejected as T3.
            if ($i + 1 -ge $Args.Count -or [string]::IsNullOrEmpty($Args[$i + 1])) {
                Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg '--mode requires a value (analyze|fixups)'
                [Console]::Error.WriteLine('ERROR: --mode requires a value (analyze|fixups).')
                Show-Usage
                exit $script:EX_USAGE
            }
            $Mode = $Args[$i + 1]; $i++
        }
        '--help'  { Show-Usage; exit $script:EX_OK }
        '-h'      { Show-Usage; exit $script:EX_OK }
    }
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'AutoUpgrade analyze/fixups only ; deploy is T3 ; --dry-run default'
Require-DryRun -Argv $Args | Out-Null

if ($Mode -ne 'analyze' -and $Mode -ne 'fixups') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier T3 -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_APPROVAL; mode = $Mode } -Msg "mode '$Mode' is TIER 3 (irreversible upgrade); use the runbook"
    Require-ApprovalToken -Skill $Skill -Task 'autoupgrade-deploy' -RunbookPath $Runbook -Token $env:ODB_APPROVAL_TOKEN | Out-Null
    [Console]::Error.WriteLine("Refusing AutoUpgrade -mode $Mode (TIER 3). Run the upgrade from: $Runbook")
    exit $script:EX_APPROVAL
}

$missing = @()
if (-not $AuSid)        { $missing += 'ODB_AU_SID' }
if (-not $AuSourceHome) { $missing += 'ODB_AU_SOURCE_HOME' }
if (-not $AuTargetHome) { $missing += 'ODB_AU_TARGET_HOME' }
if ($missing.Count -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg "missing required env: $($missing -join ' ')"
    Show-Usage
    exit $script:EX_USAGE
}

if (-not $AuJava) {
    $cand = Join-Path $AuTargetHome 'jdk/bin/java.exe'
    if (-not (Test-Path $cand)) { $cand = Join-Path $AuTargetHome 'jdk/bin/java' }
    if (Test-Path $cand) { $AuJava = $cand } else { $AuJava = 'java' }
}

function New-AuConfig {
    $dir = Split-Path -Parent $AuConfig
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if (-not (Test-Path $AuLogDir)) { New-Item -ItemType Directory -Force -Path $AuLogDir | Out-Null }
    $content = @"
# Generated by autoupgrade_analyze.ps1 ($(Get-OdbTs)) - safe to regenerate.
global.autoupg_log_dir=$AuLogDir
upg1.source_home=$AuSourceHome
upg1.target_home=$AuTargetHome
upg1.sid=$AuSid
upg1.target_version=$AuTargetVer
upg1.timezone_upg=yes
upg1.restoration=yes
"@
    Set-Content -LiteralPath $AuConfig -Value $content -Encoding utf8
}

function Get-AuCmd { return "$AuJava -jar $AuJar -config $AuConfig -mode $Mode" }

# ---- main -------------------------------------------------------------------
if (-not (Test-Path $AuJar)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK; jar = $AuJar } -Msg 'autoupgrade.jar not found (use the TARGET home jar)'
    exit $script:EX_PRECHECK
}
if (-not (Get-Command $AuJava -ErrorAction SilentlyContinue) -and -not (Test-Path $AuJava)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_PRECHECK; java = $AuJava } -Msg 'java not found for AutoUpgrade'
    exit $script:EX_PRECHECK
}

New-AuConfig
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
    -Extra @{ mode = $Mode; sid = $AuSid; target_ver = $AuTargetVer; config = $AuConfig } -Msg 'AutoUpgrade config generated'

$cmd = Get-AuCmd

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("[dry-run] AutoUpgrade config ($AuConfig):")
    Get-Content -LiteralPath $AuConfig | ForEach-Object { [Console]::Error.WriteLine("    $_") }
    [Console]::Error.WriteLine("[dry-run] Would run (mode=$Mode; NOT an upgrade):")
    [Console]::Error.WriteLine("    $cmd")
    if ($Mode -eq 'fixups') {
        [Console]::Error.WriteLine('[dry-run] NOTE: fixups applies REVERSIBLE pre-upgrade fixes; re-run with --execute to apply.')
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ mode = $Mode } -Msg 'dry-run: printed config + command; changed nothing'
    exit $script:EX_OK
}

[Console]::Error.WriteLine("[execute] Running AutoUpgrade -mode $Mode (this is NOT the upgrade itself) ...")
$out = & $AuJava -jar $AuJar -config $AuConfig -mode $Mode -noconsole 2>&1
$rc = $LASTEXITCODE
($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; mode = $Mode; rc = $rc } -Msg "AutoUpgrade -mode $Mode exited $rc (review $AuLogDir)"
    exit $script:EX_GENERAL
}

$pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "AutoUpgrade $Mode completed without ERROR/FATAL" -ScriptBlock {
    if (-not (Test-Path $AuLogDir)) { throw 'no AutoUpgrade log dir' }
    $bad = Get-ChildItem -Path $AuLogDir -Recurse -Filter 'status.json' -ErrorAction SilentlyContinue |
        Select-String -Pattern 'FATAL|\[ERROR\]' -ErrorAction SilentlyContinue
    if ($bad) { throw 'AutoUpgrade reported ERROR/FATAL' }
}
if ($pc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; mode = $Mode } -Msg "AutoUpgrade reported errors; inspect $AuLogDir before proceeding"
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key "autoupgrade_${Mode}_ok" -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ mode = $Mode } -Msg "AutoUpgrade -mode $Mode completed; review checklist before the T3 deploy runbook"
[Console]::Error.WriteLine('')
[Console]::Error.WriteLine("NEXT: the actual upgrade (-mode deploy) is TIER 3. Proceed only via: $Runbook")
exit $script:EX_OK
