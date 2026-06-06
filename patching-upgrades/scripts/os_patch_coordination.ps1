# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# os_patch_coordination.ps1 - Coordinate the Oracle stack AROUND an OS patching /
# reboot window. Behaviour-equivalent to os_patch_coordination.sh. Does NOT patch the
# OS and does NOT reboot the host (that is TIER 3: references/runbooks.md#os-patch).
#   quiesce  -> capture a guaranteed restore point (backout anchor), then gracefully
#               stop the database + listener (srvctl if Grid-managed, else sqlplus/lsnrctl).
#   resume   -> start listener + database, then run the in-DB readiness report.
#   status   -> (T1) read-only: show DB/listener/Grid state + readiness.
#
# Mechanism: script (srvctl/lsnrctl/sqlplus startup/shutdown cannot go through SQLcl MCP).
# The read-only in-DB readiness check goes through SQLcl MCP (dba_ai_conn).
#
#   --dry-run (DEFAULT) print the exact stop/start plan; change nothing.
#   --execute           perform the quiesce/resume.
# Idempotent: stop on a down DB / start on an up DB / existing restore point => no-op.
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_DB_UNIQUE_NAME, ODB_ORACLE_SID (default $ORACLE_SID), ODB_LISTENER (default LISTENER),
#   ODB_GRP_NAME (default OS_PATCH_<UTCdate>), ODB_SRVCTL_BIN (default $ORACLE_HOME\bin\srvctl).
# 19c & 23ai: srvctl/sqlplus/lsnrctl identical. See references/version-notes.md.

param(
    [Parameter(Position = 0)][string]$Subcommand,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Args = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill  = 'patching'
$Tier   = 'T2'
$SqlDir = Join-Path $PSScriptRoot '../sql'
$RunbookOs = '.claude/skills/oracle-dba/patching-upgrades/references/runbooks.md#os-patch'

$DbUniqueName = if ($env:ODB_DB_UNIQUE_NAME) { $env:ODB_DB_UNIQUE_NAME } else { '' }
$OracleSid    = if ($env:ODB_ORACLE_SID) { $env:ODB_ORACLE_SID } elseif ($env:ORACLE_SID) { $env:ORACLE_SID } else { '' }
$Listener     = if ($env:ODB_LISTENER) { $env:ODB_LISTENER } else { 'LISTENER' }
$GrpName      = if ($env:ODB_GRP_NAME) { $env:ODB_GRP_NAME } else { "OS_PATCH_$((Get-Date).ToUniversalTime().ToString('yyyyMMdd'))" }
$SrvctlBin    = if ($env:ODB_SRVCTL_BIN) { $env:ODB_SRVCTL_BIN } elseif ($env:ORACLE_HOME) { Join-Path $env:ORACLE_HOME 'bin/srvctl.bat' } else { '' }

function Show-Usage {
    Write-Output 'Usage: os_patch_coordination.ps1 <quiesce|resume|status> [--dry-run|--execute]  (inputs via ODB_* env vars)'
}

if (-not $Subcommand -or $Subcommand -in @('-h', '--help')) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('quiesce', 'resume', 'status')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected quiesce|resume|status).")
    Show-Usage
    exit $script:EX_USAGE
}

if ($GrpName -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    [Console]::Error.WriteLine("ERROR: ODB_GRP_NAME '$GrpName' is not a valid restore point identifier.")
    Write-LogEvent -Skill $Skill -Task "os-patch-$Subcommand" -Tier $Tier -DryRun $true -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid GRP name'
    exit $script:EX_USAGE
}

function Use-Srvctl { return ($DbUniqueName -and $SrvctlBin -and (Test-Path $SrvctlBin)) }

# ============================ STATUS (T1) ===================================
if ($Subcommand -eq 'status') {
    Write-Banner -Tier 'T1' -Class 'OBSERVE' -Note 'show DB/listener/Grid state + readiness (read-only)'
    if (Use-Srvctl) {
        [Console]::Error.WriteLine("----- srvctl status database -d $DbUniqueName -----")
        (& $SrvctlBin status database -d $DbUniqueName 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        (& $SrvctlBin status listener -l $Listener 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
    } else {
        [Console]::Error.WriteLine("----- lsnrctl status $Listener -----")
        if (Get-Command lsnrctl -ErrorAction SilentlyContinue) {
            (lsnrctl status $Listener 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        } else { [Console]::Error.WriteLine('(lsnrctl not on PATH)') }
    }
    [Console]::Error.WriteLine('----- in-DB readiness (SQLcl dba_ai_conn, read-only) -----')
    Connect-Db -Skill $Skill -Task 'os-patch-status' -Sql "@$SqlDir/patch_readiness.sql" | Out-Null
    Write-LogEvent -Skill $Skill -Task 'os-patch-status' -Tier 'T1' -DryRun $false -Outcome ok -Msg 'OS-patch coordination status reported'
    exit $script:EX_OK
}

# ============================ QUIESCE / RESUME (T2) =========================
Require-DryRun -Argv $Args | Out-Null

if ($Subcommand -eq 'quiesce') {
    $Task = 'os-patch-quiesce'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'anchor restore point + graceful stop DB/listener ; --dry-run default, --execute to act'

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('[dry-run] WOULD, in order:')
        [Console]::Error.WriteLine("    1) create guaranteed restore point '$GrpName' (backout anchor; reused if present)")
        if (Use-Srvctl) {
            [Console]::Error.WriteLine("    2) $SrvctlBin stop database -d $DbUniqueName -o immediate")
            [Console]::Error.WriteLine("    3) $SrvctlBin stop listener -l $Listener")
        } else {
            [Console]::Error.WriteLine("    2) sqlplus / AS SYSDBA: SHUTDOWN IMMEDIATE  (SID=$(if($OracleSid){$OracleSid}else{'<inherited>'}))")
            [Console]::Error.WriteLine('       NOTE: this SYSDBA stop is NOT auto-executed - it requires an approval')
            [Console]::Error.WriteLine('             token (-Token / $env:ODB_APPROVAL_TOKEN) or the operator running it')
            [Console]::Error.WriteLine('             interactively per references/runbooks.md#os-patch.')
            [Console]::Error.WriteLine("    3) lsnrctl stop $Listener")
        }
        [Console]::Error.WriteLine('[dry-run] (OS patch + reboot are NOT performed here: references/runbooks.md#os-patch)')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ grp = $GrpName } -Msg 'dry-run: printed quiesce plan; changed nothing'
        exit $script:EX_OK
    }

    $alpc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ARCHIVELOG mode (for guaranteed restore point)' -ScriptBlock {
        $o = Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT log_mode FROM v$database;'
        if (($o | Out-String) -notmatch '(?i)ARCHIVELOG') { throw 'not archivelog' }
    }
    if ($alpc -ne 0) {
        [Console]::Error.WriteLine('ERROR: database not in ARCHIVELOG mode; cannot create a guaranteed restore point anchor.')
        exit $script:EX_PRECHECK
    }

    $rpSql = @"
DECLARE n NUMBER; BEGIN
  SELECT COUNT(*) INTO n FROM v`$restore_point WHERE UPPER(name)=UPPER('$GrpName');
  IF n=0 THEN EXECUTE IMMEDIATE 'CREATE RESTORE POINT "$GrpName" GUARANTEE FLASHBACK DATABASE'; END IF;
END;
/
SELECT name FROM v`$restore_point WHERE UPPER(name)=UPPER('$GrpName');
"@
    $rpOut = Connect-Db -Skill $Skill -Task $Task -Sql $rpSql
    if (($rpOut | Out-String) -notmatch [regex]::Escape($GrpName)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; grp = $GrpName } -Msg 'failed to ensure restore point anchor'
        exit $script:EX_GENERAL
    }
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'restore_point_anchored' -Value '1'

    # Grid-managed (srvctl) stop self-executes (reversible T2). The sqlplus "/ AS SYSDBA"
    # SHUTDOWN fallback is a SYSDBA full-instance stop and does NOT auto-execute; it is
    # gated by Require-ApprovalToken and routed to references/runbooks.md#os-patch.
    if (Use-Srvctl) {
        [Console]::Error.WriteLine('----- srvctl stop database/listener -----')
        (& $SrvctlBin stop database -d $DbUniqueName -o immediate 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $stopDbRc = $LASTEXITCODE
        (& $SrvctlBin stop listener -l $Listener 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $stopLsnrRc = $LASTEXITCODE
        if ($stopDbRc -ne 0 -or $stopLsnrRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db_rc = $stopDbRc; lsnr_rc = $stopLsnrRc } -Msg 'srvctl stop database/listener reported a non-zero exit; stack NOT confirmed down'
            [Console]::Error.WriteLine("ERROR: srvctl stop returned non-zero (db=$stopDbRc listener=$stopLsnrRc). Investigate before handing the host to the OS team.")
            exit $script:EX_GENERAL
        }
    } else {
        [Console]::Error.WriteLine('----- SYSDBA stop requested (no Grid/srvctl path available) -----')
        if (-not (Get-Command sqlplus -ErrorAction SilentlyContinue)) {
            [Console]::Error.WriteLine('ERROR: neither srvctl (ODB_DB_UNIQUE_NAME) nor sqlplus available to stop the DB.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'no stop mechanism available'
            exit $script:EX_GENERAL
        }
        [Console]::Error.WriteLine("The only available stop mechanism is 'sqlplus / AS SYSDBA: SHUTDOWN IMMEDIATE'.")
        [Console]::Error.WriteLine('A full-instance SHUTDOWN as SYSDBA is a service-outage operation and is NOT')
        [Console]::Error.WriteLine("auto-executed. The restore point anchor '$GrpName' has been created.")
        $tok = Require-ApprovalToken -Skill $Skill -Task $Task -RunbookPath $RunbookOs -Token $env:ODB_APPROVAL_TOKEN
        if ($tok -ne 0) {
            [Console]::Error.WriteLine("Supply the SYSDBA SHUTDOWN/STARTUP interactively per the runbook: $RunbookOs")
            exit $script:EX_APPROVAL
        }
        ("SHUTDOWN IMMEDIATE`nEXIT`n" | sqlplus -S -L / as sysdba 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $stopDbRc = $LASTEXITCODE
        if (Get-Command lsnrctl -ErrorAction SilentlyContinue) { (lsnrctl stop $Listener 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ } }
        if ($stopDbRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db_rc = $stopDbRc } -Msg 'sqlplus SHUTDOWN IMMEDIATE reported a non-zero exit; stack NOT confirmed down'
            [Console]::Error.WriteLine("ERROR: SHUTDOWN IMMEDIATE returned non-zero ($stopDbRc) - active sessions may be blocking. DB NOT confirmed down.")
            exit $script:EX_GENERAL
        }
    }

    # Postcheck: confirm the instance is actually DOWN before handing off to the OS team.
    # A failed connect / non-OPEN state is the success signal; a still-OPEN DB is a failure.
    $qpc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'instance DOWN (not reachable as OPEN) after quiesce' -ScriptBlock {
        try { $o = Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT open_mode FROM v$database;' }
        catch { return }   # connect failed => instance down => pass
        if (($o | Out-String) -match '(?i)READ WRITE|READ ONLY') { throw 'db still OPEN' }
    }
    if ($qpc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; grp = $GrpName } -Msg 'quiesce postcheck failed: database still OPEN/reachable; do NOT hand the host to the OS team'
        [Console]::Error.WriteLine('ERROR: database still appears OPEN after the stop step. Do NOT reboot the host. Investigate.')
        exit $script:EX_POSTCHECK
    }

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ grp = $GrpName } -Msg 'stack quiesced for OS patch window (restore point anchored; DB+listener stopped and verified DOWN)'
    [Console]::Error.WriteLine('================================================================')
    [Console]::Error.WriteLine(' QUIESCE complete. Hand off to the OS team for patch + reboot.')
    [Console]::Error.WriteLine(" Backout anchor: guaranteed restore point '$GrpName'.")
    [Console]::Error.WriteLine(' After OS work, run:  os_patch_coordination.ps1 resume --execute')
    [Console]::Error.WriteLine('================================================================')
    exit $script:EX_OK
}

if ($Subcommand -eq 'resume') {
    $Task = 'os-patch-resume'
    Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'start listener + database, verify health ; --dry-run default, --execute to act'

    if ($script:ODB_DRY_RUN) {
        [Console]::Error.WriteLine('[dry-run] WOULD, in order:')
        if (Use-Srvctl) {
            [Console]::Error.WriteLine("    1) $SrvctlBin start listener -l $Listener")
            [Console]::Error.WriteLine("    2) $SrvctlBin start database -d $DbUniqueName")
        } else {
            [Console]::Error.WriteLine("    1) lsnrctl start $Listener")
            [Console]::Error.WriteLine("    2) sqlplus / AS SYSDBA: STARTUP  (SID=$(if($OracleSid){$OracleSid}else{'<inherited>'}))")
            [Console]::Error.WriteLine('       NOTE: this SYSDBA startup is NOT auto-executed - it requires an approval')
            [Console]::Error.WriteLine('             token (-Token / $env:ODB_APPROVAL_TOKEN) or the operator running it')
            [Console]::Error.WriteLine('             interactively per references/runbooks.md#os-patch.')
        }
        [Console]::Error.WriteLine('    3) run in-DB readiness report (sql/patch_readiness.sql) to confirm health')
        [Console]::Error.WriteLine("[dry-run] NOTE: the guaranteed restore point '$GrpName' is NOT dropped here")
        [Console]::Error.WriteLine('          (dropping it is a separate, deliberate step once the patch is signed off).')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ grp = $GrpName } -Msg 'dry-run: printed resume plan; changed nothing'
        exit $script:EX_OK
    }

    # Grid-managed (srvctl) start self-executes (reversible T2). The sqlplus "/ AS SYSDBA"
    # STARTUP fallback is a SYSDBA operation and does NOT auto-execute; it is gated by
    # Require-ApprovalToken and routed to references/runbooks.md#os-patch.
    if (Use-Srvctl) {
        [Console]::Error.WriteLine('----- srvctl start listener/database -----')
        (& $SrvctlBin start listener -l $Listener 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $startLsnrRc = $LASTEXITCODE
        (& $SrvctlBin start database -d $DbUniqueName 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $startDbRc = $LASTEXITCODE
        if ($startDbRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db_rc = $startDbRc; lsnr_rc = $startLsnrRc } -Msg 'srvctl start database reported a non-zero exit'
            [Console]::Error.WriteLine("ERROR: srvctl start database returned non-zero ($startDbRc).")
            exit $script:EX_GENERAL
        }
    } else {
        [Console]::Error.WriteLine('----- SYSDBA STARTUP requested (no Grid/srvctl path available) -----')
        if (-not (Get-Command sqlplus -ErrorAction SilentlyContinue)) {
            [Console]::Error.WriteLine('ERROR: neither srvctl nor sqlplus available to start the DB.')
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'no start mechanism available'
            exit $script:EX_GENERAL
        }
        [Console]::Error.WriteLine("The only available start mechanism is 'sqlplus / AS SYSDBA: STARTUP'.")
        [Console]::Error.WriteLine('A SYSDBA STARTUP is not auto-executed; it requires an approval token or the')
        [Console]::Error.WriteLine('operator supplying it interactively per the runbook.')
        $tok = Require-ApprovalToken -Skill $Skill -Task $Task -RunbookPath $RunbookOs -Token $env:ODB_APPROVAL_TOKEN
        if ($tok -ne 0) {
            [Console]::Error.WriteLine("Supply the SYSDBA STARTUP interactively per the runbook: $RunbookOs")
            exit $script:EX_APPROVAL
        }
        if (Get-Command lsnrctl -ErrorAction SilentlyContinue) { (lsnrctl start $Listener 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ } }
        ("STARTUP`nALTER PLUGGABLE DATABASE ALL OPEN;`nEXIT`n" | sqlplus -S -L / as sysdba 2>&1 | Out-String) | Invoke-OdbRedact | ForEach-Object { Write-Output $_ }
        $startDbRc = $LASTEXITCODE
        if ($startDbRc -ne 0) {
            Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; db_rc = $startDbRc } -Msg 'sqlplus STARTUP reported a non-zero exit'
            [Console]::Error.WriteLine("ERROR: STARTUP returned non-zero ($startDbRc).")
            exit $script:EX_GENERAL
        }
    }

    $rpc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'database OPEN READ WRITE after resume' -ScriptBlock {
        $o = Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT open_mode FROM v$database;'
        if (($o | Out-String) -notmatch '(?i)READ WRITE') { throw 'db not open' }
    }
    if ($rpc -ne 0) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'database did not reopen READ WRITE after resume'
        exit $script:EX_POSTCHECK
    }
    [Console]::Error.WriteLine('----- post-resume readiness report -----')
    Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/patch_readiness.sql" | Out-Null

    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ grp = $GrpName } -Msg 'stack resumed after OS patch window; DB OPEN and verified'
    [Console]::Error.WriteLine("RESUME complete. Once the patch is signed off, drop the restore point '$GrpName'")
    [Console]::Error.WriteLine("via backup-and-recovery/scripts/restore_point.ps1 drop --name $GrpName --confirm-drop --execute")
    exit $script:EX_OK
}
