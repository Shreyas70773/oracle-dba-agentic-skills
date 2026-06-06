# Patching & Upgrades — version notes (Oracle 19c vs 23ai)

Per `_common/references/conventions.md` section 11, this file records every 19c-vs-23ai
behavioural delta the scripts and SQL in this skill rely on. The scripts/SQL are written
to run on **both** Enterprise Edition releases (single_instance and Data Guard, on-prem);
where a construct differs, the delta is documented here and/or branched in the runbook.

The cross-references below ("cited by") name the script/SQL that depends on the delta.

---

## 1. OPatch version (23ai ships a newer OPatch)

- 19c and 23ai use **identical OPatch verbs** for the analyze/prereq flow
  (`lsinventory`, `version`, `checkActive`, `prereq CheckConflictAgainstOHWithDetail`,
  `prereq CheckSystemSpace`, `prereq CheckPatchApplicableOnCurrentPlatform`,
  `util checkInstallStatus`). The scripts therefore do not branch on version for verbs.
- The **OPatch utility version differs**: 23ai ships a newer OPatch (12.2.0.1.4x+) than a
  stock 19c home. Always run the patch's required minimum OPatch in the home you are
  patching; an RU's README states the minimum. Update OPatch in-place
  (`unzip -o p6880880_*.zip -d $ORACLE_HOME`) before `opatch prereq`.
- `opatchauto` (GI / RAC, root-run) likewise ships per-home; use the OPatch under the
  home being patched, not a different home's.
- Cited by: `scripts/opatch_prereq_check.sh` / `.ps1` (header notes "23ai ships a newer
  OPatch"); runbooks `#ru-apply`, `#gi-patch`.

## 2. AutoUpgrade mode matrix + "use the TARGET home's jar" rule

- The mode progression is the same on both releases:
  `analyze` (read-only checks) -> `fixups` (reversible pre-fixes) -> `deploy`
  (the full, irreversible upgrade: prefixups + upgrade + postfixups + postchecks).
  `upgrade` runs only the DB-upgrade phase of a previously-prepared job.
- **Rule the code enforces:** always run `autoupgrade.jar` from the **TARGET (newer)
  home** — the 23ai home — even when the source is 19c. The jar in the target home knows
  how to upgrade from older releases; an older jar does not know the newer target.
- 23ai ships a substantially newer `autoupgrade.jar`; keep it current
  (`java -jar autoupgrade.jar -version`; refresh from My Oracle Support if stale).
- In this skill, `analyze`/`fixups` are the only self-executing (T2) modes;
  `deploy`/`upgrade` are **T3, runbook-only** (`#autoupgrade`, `#upgrade-19c-23ai`).
- Cited by: `scripts/autoupgrade_analyze.sh` / `.ps1` (headers: "use the TARGET home's
  jar"; "analyze/fixups/deploy mode matrix"); runbooks `#autoupgrade`, `#upgrade-19c-23ai`.

## 3. datapatch / OJVM unified flow

- `datapatch -verbose`, `datapatch -prereq`, and `datapatch -rollback <id> -verbose`
  flags are **identical** on 19c and 23ai. The scripts do not branch on version.
- **OJVM reporting:** in 19c the OJVM patch was historically a distinct apply with its own
  pre/post steps; in **23ai datapatch reports OJVM through the unified SQL-patch flow**,
  so a single `datapatch -verbose` reconciles RU + OJVM and they surface together in
  `dba_registry_sqlpatch`. Do not expect a separate OJVM line item on 23ai.
- `dba_registry_sqlpatch` and `cdb_registry_sqlpatch` exist and behave the same on both
  (per-container rows under a CDB; `status='SUCCESS'` for clean applies). Both releases
  support `WITH_PDBS` reconciliation across CDB$ROOT + all PDBs.
- Cited by: `scripts/datapatch_apply.sh` / `.ps1` (header: "23ai reports OJVM via the
  unified flow"); `sql/datapatch_verify.sql`, `sql/post_change_verify.sql`; runbooks
  `#ru-apply`, `#patch-rollback`.

## 4. DBMS_DST parity

- `DBMS_DST.BEGIN_PREPARE`, `FIND_AFFECTED_TABLES`, `END_PREPARE`, `BEGIN_UPGRADE`,
  `UPGRADE_DATABASE`, `END_UPGRADE`, and the `DATABASE_PROPERTIES.DST_UPGRADE_STATE`
  property behave **identically** on 19c and 23ai. The analysis tables
  `sys.dst$affected_tables` / `sys.dst$error_table` are populated the same way.
- The **bundled time-zone file version differs by release and by patch level**: a newer
  home (23ai, or a 19c home with a recent RU) ships a higher max DST version. The wrapper
  DEFINEs `TARGET_DST` from the highest version available in the running home, so the
  PREPARE analysis automatically targets the correct version on each release.
- `v$timezone_file.version` is the current in-DB DST version on both releases; the target
  must be `>=` source. AutoUpgrade can adjust TZ during `deploy` (`upg1.timezone_upg=yes`).
- Cited by: `sql/dst_prepare.sql`, `sql/dst_status.sql`,
  `scripts/dst_prepare.sh` / `.ps1`; runbook `#dst-apply`.

## 5. Deprecated / removed parameters surfaced by upgrade_readiness.sql

- `sql/upgrade_readiness.sql` flags non-default underscore params plus known upgrade snags
  (`event`, `utl_file_dir`, `sec_case_sensitive_logon`). Notable deltas going 19c -> 23ai:
  - **`utl_file_dir`** — already desupported in 12.2+; must be unset before upgrading
    (use DIRECTORY objects). Surfaced as a blocker by AutoUpgrade analyze.
  - **`sec_case_sensitive_logon`** — desupported; case-sensitive passwords are mandatory.
  - Legacy `_` (underscore) params set on the source are frequently removed/renamed; clear
    them unless My Oracle Support directs otherwise for the target.
  - 23ai removes/deprecates additional legacy features (e.g. traditional auditing is fully
    superseded by Unified Auditing; old optimizer/_params). Treat AutoUpgrade
    `analyze`/`fixups` output as authoritative; `upgrade_readiness.sql` is a complementary
    dictionary snapshot, not a replacement for it.
- Cited by: `sql/upgrade_readiness.sql`; runbooks `#autoupgrade`, `#upgrade-19c-23ai`.

## 6. View / function availability confirmed on both releases

These are used by the SQL/scripts and are confirmed present and behaviour-compatible on
19c and 23ai EE:

| Object | Used by | Notes |
|--------|---------|-------|
| `v$instance.version_full` | `upgrade_readiness.sql`, `post_change_verify.sql` | full 5-part version on both (preferred over `version`). |
| `v$instance.version` | `patch_readiness.sql` | legacy 4-part; still present on 23ai. |
| `dba_registry_sqlpatch` / `cdb_registry_sqlpatch` | `datapatch_verify.sql`, `post_change_verify.sql` | per-PDB rows under a CDB on both. |
| `dba_registry` / `cdb_registry` | `upgrade_readiness.sql`, `post_change_verify.sql` | component status `VALID` / `OPTION OFF` semantics identical. |
| `dba_registry_history` | `upgrade_readiness.sql` | prior patch/upgrade actions on both. |
| `v$timezone_file` | `upgrade_readiness.sql`, `dst_prepare.sql`, `post_change_verify.sql` | current DST version on both. |
| `v$restore_point` (`guarantee_flashback_database`) | `patch_readiness.sql`, `os_patch_coordination`, `datapatch_apply` | guaranteed restore point anchor on both. |
| `v$dataguard_stats`, `v$managed_standby`, `v$archive_gap`, `v$archived_log` | `dg_patch_readiness.sql` | DG readiness columns identical on both. |

## 7. Grid Infrastructure / RAC patch tooling

- `opatchauto apply -oh <GI_HOME>` and `rootcrs.pl -prepatch/-postpatch` exist on both
  19c and 23ai GI; verbs are identical. The OPatch/opatchauto **binary version** differs
  per release (see §1) — use the one in the GI home being patched.
- `rhpctl` (Fleet Patching & Provisioning) verbs (`add/move/delete workingcopy`,
  `query image`) are present on both; 23ai adds newer image types but the verbs the
  runbook uses are stable.
- Cited by: runbooks `#gi-patch`, `#rolling-patch-rac`, `#fpp`.
