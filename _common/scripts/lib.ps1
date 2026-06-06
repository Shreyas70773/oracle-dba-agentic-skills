# TIER: T1 | OBSERVE | shared helper library (no standalone action) ; dot-sourced by every oracle-dba skill
#
# oracle-dba-common shared helpers (Windows / PowerShell).
# Dot-source this from a domain skill script:
#     . "$PSScriptRoot/../../_common/scripts/lib.ps1"
#
# Behaviour-equivalent to lib.sh. Same function names and contracts:
#   Connect-Db / connect_db
#   Write-LogEvent / log_event
#   Require-DryRun / require_dry_run
#   Require-ApprovalToken / require_approval_token
#   Invoke-Precheck / precheck ; Invoke-Postcheck / postcheck
#   Emit-Metric / emit_metric
#
# NEVER pass plaintext credentials. Secrets resolve from the Oracle Wallet via the
# saved SQLcl connection 'dba_ai_conn' only.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# Named exit codes (mirror SKILL.md section 4 and lib.sh).
# ---------------------------------------------------------------------------
$script:EX_OK            = 0
$script:EX_GENERAL       = 1
$script:EX_USAGE         = 2
$script:EX_PRECHECK      = 3
$script:EX_CONNECT       = 4
$script:EX_DRYRUN_GUARD  = 5
$script:EX_APPROVAL      = 6
$script:EX_POSTCHECK     = 7
$script:EX_SECRET        = 8

# ---------------------------------------------------------------------------
# Connection + secret constants. ONLY sanctioned values.
# ---------------------------------------------------------------------------
$script:ODB_CONN_NAME = 'dba_ai_conn'                       # SQLcl saved named connection
$script:ODB_SQLCL_BIN = if ($env:ODB_SQLCL_BIN) { $env:ODB_SQLCL_BIN } else { 'sql' }
$script:ODB_LOG_ROOT  = 'C:/ProgramData/oracle-dba/logs'

# Global dry-run state (default ON for T2+).
$script:ODB_DRY_RUN = $true

# ---------------------------------------------------------------------------
# Internal: ISO-8601 UTC timestamp
# ---------------------------------------------------------------------------
function script:Get-OdbTs { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

# ---------------------------------------------------------------------------
# Internal: redact credential-looking text before logging/echoing.
# ---------------------------------------------------------------------------
function script:Invoke-OdbRedact {
    param([Parameter(ValueFromPipeline = $true)][string]$Text)
    process {
        if ($null -eq $Text) { return }
        $t = [regex]::Replace($Text, '([A-Za-z0-9_]+)/[^ @"]+@', '$1/<REDACTED>@')
        $t = [regex]::Replace($t, '(?i)((password|passwd|pwd|secret|token|identified by)\s*[=:]?\s*)[^ "]+', '$1<REDACTED>')
        $t
    }
}

# ---------------------------------------------------------------------------
# Internal: refuse obvious plaintext-secret arguments. Throws -> caller maps to EX_SECRET.
# ---------------------------------------------------------------------------
function script:Assert-NoPlaintextSecret {
    param([string[]]$Args)
    foreach ($a in $Args) {
        if ($null -eq $a) { continue }
        if ($a -match '.+/.+@' -or $a -match '(?i)(password|passwd)=' -or $a -match '(?i)identified by ') {
            throw "plaintext-credential pattern detected in argument; secrets must come from the Oracle Wallet."
        }
    }
}

# ---------------------------------------------------------------------------
# Write-LogEvent -Skill -Task -Tier -DryRun -Outcome [-Extra @{k=v}] [-Msg]
# One structured key=value line to the canonical Windows log path + stderr.
# Auto-creates the log dir (idempotent). Redacts secrets. Never throws.
# ---------------------------------------------------------------------------
function Write-LogEvent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Skill,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][ValidateSet('T1', 'T2', 'T3')][string]$Tier,
        [Parameter(Mandatory)][bool]$DryRun,
        [Parameter(Mandatory)][ValidateSet('ok', 'noop', 'fail', 'blocked')][string]$Outcome,
        [hashtable]$Extra,
        [string]$Msg
    )
    try {
        $logDir  = Join-Path $script:ODB_LOG_ROOT $Skill
        $logFile = Join-Path $logDir "$Skill.log"
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }

        $line = "ts=$(Get-OdbTs) skill=$Skill task=$Task tier=$Tier dry_run=$($DryRun.ToString().ToLower()) outcome=$Outcome"
        if ($Extra) { foreach ($k in $Extra.Keys) { $line += " $k=$($Extra[$k])" } }
        if ($Msg)   { $line += " msg=`"$Msg`"" }
        $line = $line | Invoke-OdbRedact

        [Console]::Error.WriteLine($line)
        Add-Content -LiteralPath $logFile -Value $line -Encoding utf8
    } catch {
        # Logging must never fail the caller.
        [Console]::Error.WriteLine("log_event warning: $($_.Exception.Message)")
    }
}
Set-Alias -Name log_event -Value Write-LogEvent -Scope Global

# ---------------------------------------------------------------------------
# Emit-Metric -Skill -Task -Tier -DryRun -Key -Value
# ---------------------------------------------------------------------------
function Emit-Metric {
    param(
        [Parameter(Mandatory)][string]$Skill,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][ValidateSet('T1', 'T2', 'T3')][string]$Tier,
        [Parameter(Mandatory)][bool]$DryRun,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$Value
    )
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $DryRun -Outcome ok `
        -Extra @{ metric = $Key; value = $Value } -Msg 'metric emitted'
}
Set-Alias -Name emit_metric -Value Emit-Metric -Scope Global

# ---------------------------------------------------------------------------
# Write-Banner -Tier -Class -Note   (runtime risk-tier banner to stderr)
# ---------------------------------------------------------------------------
function Write-Banner {
    param([Parameter(Mandatory)][string]$Tier, [Parameter(Mandatory)][string]$Class, [string]$Note = '')
    [Console]::Error.WriteLine("# TIER: $Tier | $Class | $Note")
}
Set-Alias -Name print_banner -Value Write-Banner -Scope Global

# ---------------------------------------------------------------------------
# Connect-Db -Skill -Task -Sql [-ExtraArgs @(...)]
# Opens a SQLcl session via the SAVED NAMED CONNECTION dba_ai_conn ONLY.
# Credentials resolve from the Oracle Wallet through that connection — never passed.
# Returns SQLcl output; sets $LASTEXITCODE-style return via emitted exit code.
# Throws on connect failure mapped to EX_CONNECT (caller should exit with it).
#
#   Connect-Db -Skill backup -Task status-check -Sql 'SELECT status FROM v$instance;'
#   Connect-Db -Skill backup -Task run          -Sql '@rman_status.sql'
# ---------------------------------------------------------------------------
function Connect-Db {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Skill,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][string]$Sql,
        [string[]]$ExtraArgs = @()
    )

    try {
        Assert-NoPlaintextSecret -Args (@($Sql) + $ExtraArgs)
    } catch {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_SECRET } -Msg 'refused: plaintext secret in connect_db'
        return $script:EX_SECRET
    }

    if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_CONNECT } -Msg "sqlcl binary '$($script:ODB_SQLCL_BIN)' not found"
        return $script:EX_CONNECT
    }

    # -name dba_ai_conn -> wallet-backed saved connection; no user/pass on argv.
    # -S quiet, -L no reconnect loop (fail fast). SQL piped on stdin with EXIT.
    $sqlInput = "$Sql`nEXIT`n"
    $argList  = @('-S', '-L', '-name', $script:ODB_CONN_NAME) + $ExtraArgs

    $out = $sqlInput | & $script:ODB_SQLCL_BIN @argList 2>&1
    $rc  = $LASTEXITCODE

    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }

    if ($rc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $false -Outcome fail `
            -Extra @{ code = $script:EX_CONNECT; conn = $script:ODB_CONN_NAME } -Msg "sqlcl exited $rc"
        return $script:EX_CONNECT
    }
    return $script:EX_OK
}
Set-Alias -Name connect_db -Value Connect-Db -Scope Global

# ---------------------------------------------------------------------------
# Require-DryRun $args
# Enforces T2+ contract: --dry-run is DEFAULT; --execute required to act.
# Sets global $ODB_DRY_RUN. Returns EX_OK in both modes (caller inspects state).
# ---------------------------------------------------------------------------
function Require-DryRun {
    param([string[]]$Argv = @())
    $script:ODB_DRY_RUN = $true
    foreach ($a in $Argv) {
        switch ($a) {
            '--execute' { $script:ODB_DRY_RUN = $false }
            '--dry-run' { $script:ODB_DRY_RUN = $true }
        }
    }
    $global:ODB_DRY_RUN = $script:ODB_DRY_RUN
    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('[dry-run] DEFAULT preview mode. No changes will be made. Pass --execute to act.')
    } else {
        [Console]::Error.WriteLine('[execute] --execute supplied: changes WILL be made.')
    }
    return $script:EX_OK
}
Set-Alias -Name require_dry_run -Value Require-DryRun -Scope Global

# ---------------------------------------------------------------------------
# Block-DryRun -Skill -Task -Tier
# Use in an action path when dry-run is on and you must STOP before a real mutating
# step. Logs blocked and returns EX_DRYRUN_GUARD.
# ---------------------------------------------------------------------------
function Block-DryRun {
    param([Parameter(Mandatory)][string]$Skill, [Parameter(Mandatory)][string]$Task,
          [Parameter(Mandatory)][ValidateSet('T1', 'T2', 'T3')][string]$Tier)
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome blocked `
        -Extra @{ code = $script:EX_DRYRUN_GUARD } -Msg 'dry-run guard: --execute required to act'
    return $script:EX_DRYRUN_GUARD
}
Set-Alias -Name guard_blocked_dry_run -Value Block-DryRun -Scope Global

# ---------------------------------------------------------------------------
# Require-ApprovalToken -Skill -Task -RunbookPath [-Token]
# T3 GATE. Never self-executes destructive/recovery/HA/structural actions.
# Operator must supply a non-empty, non-placeholder token/ticket via -Token or
# env ODB_APPROVAL_TOKEN, matching ODB_APPROVAL_PATTERN (default ticket-id-like).
# Otherwise prints the runbook pointer and returns EX_APPROVAL.
# ---------------------------------------------------------------------------
function Require-ApprovalToken {
    param(
        [Parameter(Mandatory)][string]$Skill,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][string]$RunbookPath,
        [string]$Token
    )
    if (-not $Token) { $Token = $env:ODB_APPROVAL_TOKEN }
    $pattern = if ($env:ODB_APPROVAL_PATTERN) { $env:ODB_APPROVAL_PATTERN } else { '^[A-Za-z0-9._-]{4,}$' }
    $placeholders = @('', 'CHANGE_ME', 'TODO', 'placeholder', 'none', 'None', 'NONE')

    if ($placeholders -contains $Token -or -not $Token) {
        Write-RunbookPointer -RunbookPath $RunbookPath
        Write-LogEvent -Skill $Skill -Task $Task -Tier T3 -DryRun $true -Outcome blocked `
            -Extra @{ code = $script:EX_APPROVAL } -Msg "T3 blocked: no valid approval token; runbook: $RunbookPath"
        return $script:EX_APPROVAL
    }

    if ($Token -notmatch $pattern) {
        Write-RunbookPointer -RunbookPath $RunbookPath
        Write-LogEvent -Skill $Skill -Task $Task -Tier T3 -DryRun $true -Outcome blocked `
            -Extra @{ code = $script:EX_APPROVAL } -Msg "T3 blocked: approval token failed validation; runbook: $RunbookPath"
        return $script:EX_APPROVAL
    }

    # Token accepted. NEVER log the token value.
    Write-LogEvent -Skill $Skill -Task $Task -Tier T3 -DryRun $false -Outcome ok `
        -Extra @{ approval = 'accepted' } -Msg 'T3 approval token accepted; proceeding under operator authority'
    return $script:EX_OK
}
Set-Alias -Name require_approval_token -Value Require-ApprovalToken -Scope Global

function script:Write-RunbookPointer {
    param([Parameter(Mandatory)][string]$RunbookPath)
    $msg = @"

================================================================================
  TIER-3 ACTION BLOCKED - NO AUTO-EXECUTION
  This action is destructive / recovery / HA / structural and will NOT run
  automatically. Follow the runbook below and supply an approval token/ticket
  (-Token <TICKET> or `$env:ODB_APPROVAL_TOKEN=<TICKET>) only after pre-flight checks.

    RUNBOOK: $RunbookPath

  The runbook PRINTS exact, copy-pasteable commands for a human operator.
================================================================================
"@
    [Console]::Error.WriteLine($msg)
}

# ---------------------------------------------------------------------------
# Invoke-Precheck -Skill -Task -Tier -Description -ScriptBlock {...}
# Runs a read-only guard. On failure logs EX_PRECHECK and returns it (caller aborts).
# ---------------------------------------------------------------------------
function Invoke-Precheck {
    param(
        [Parameter(Mandatory)][string]$Skill,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][ValidateSet('T1', 'T2', 'T3')][string]$Tier,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock
    )
    $ok = $true
    try { & $ScriptBlock | Out-Null; if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { $ok = $false } }
    catch { $ok = $false }
    if (-not $ok) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_PRECHECK; check = $Description } -Msg 'precheck failed'
        return $script:EX_PRECHECK
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
        -Extra @{ check = $Description } -Msg 'precheck passed'
    return $script:EX_OK
}
Set-Alias -Name precheck -Value Invoke-Precheck -Scope Global

# ---------------------------------------------------------------------------
# Invoke-Postcheck -Skill -Task -Tier -Description -ScriptBlock {...}
# Verifies the action achieved its goal. On failure logs EX_POSTCHECK and returns it.
# ---------------------------------------------------------------------------
function Invoke-Postcheck {
    param(
        [Parameter(Mandatory)][string]$Skill,
        [Parameter(Mandatory)][string]$Task,
        [Parameter(Mandatory)][ValidateSet('T1', 'T2', 'T3')][string]$Tier,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock
    )
    $ok = $true
    try { & $ScriptBlock | Out-Null; if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { $ok = $false } }
    catch { $ok = $false }
    if (-not $ok) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
            -Extra @{ code = $script:EX_POSTCHECK; check = $Description } -Msg 'postcheck failed'
        return $script:EX_POSTCHECK
    }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
        -Extra @{ check = $Description } -Msg 'postcheck passed'
    return $script:EX_OK
}
Set-Alias -Name postcheck -Value Invoke-Postcheck -Scope Global
