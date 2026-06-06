# oracle-dba-super — MANIFEST

A self-contained SUPER library fusing executable DBA automation with Oracle's official
source-backed knowledge. Supersedes the standalone `oracle-dba` action library by vendoring it
alongside the `oracle/skills` `db` knowledge domain (UPL-1.0 — see `NOTICE.md`).

## Layers

| Layer | Path | Nature | Inventory |
|---|---|---|---|
| **Master router** | `SKILL.md` | unified knowledge/action routing | 1 |
| **Shared harness** | `_common/` | lib.sh + lib.ps1 + conventions | connect/log/dry-run/approval/precheck/postcheck/metric |
| **Action (hands)** | 24 domain dirs | tier-gated executable | **210 `.sh` + 210 `.ps1` + 249 `.sql`** + 24 deep runbooks + cron |
| **Knowledge (brain)** | `knowledge/` | Oracle source-backed guidance | **165 `.md`** across 18 categories (vendored) |
| **Integration** | `references/INTEGRATION-PLAYBOOK.md`, `references/KNOWLEDGE-MAP.md` | architecture + bridge | 2 |
| **VM setup** | `bootstrap/` | Linux + Windows bootstrap | `bootstrap.sh`, `bootstrap.ps1`, `README.md` |
| **Host-ops MCP** | `mcp-server/` | guarded gateway MCP (BUILT) | `oracle_dba_ops_mcp.py` + `selftest.py` (12/12) + `README.md` |
| **Install/validate** | `install.sh`, `install.ps1` | npx-skills-style install + validation suite | 2 |
| **Fleet onboarding** | `fleet/` | one-command multi-VM onboarder (SSH + deploy + SQLcl conn + register both MCPs, namespaced per VM) | `onboard.py` + `inventory.example.json` + `README.md` |

## Action domains (executable, tier T1/T2/T3)

backup-and-recovery · data-guard-disaster-recovery · performance-tuning-diagnostics ·
rac-high-availability · patching-upgrades · security-encryption-auditing · provisioning-installation-configuration ·
space-storage-management · cloning-refresh-migration · monitoring-alerting · user-role-access-management ·
multitenant-cdb-pdb · goldengate-replication · job-scheduling-automation · routine-maintenance ·
flashback-technologies · networking-connectivity · capacity-planning-reporting · incident-problem-management ·
exadata-engineered-systems · advanced-features · enterprise-manager-oem-tooling · cloud-autonomous-oci ·
decommissioning-lifecycle-end

Each ships a `SKILL.md` (Scope & risk map table), `scripts/*.{sh,ps1}` (+ `checks/`), `sql/*.sql`,
`references/runbooks.md` (deep T3), `references/version-notes.md`, and `cron/`.

## Knowledge categories (vendored from oracle/skills `db/`)

agent (8) · admin (4) · appdev (16) · architecture (6) · backup-recovery (4) · containers · design (4) ·
devops (5) · features (10) · frameworks (9) · migrations (14) · monitoring (5) · ords (13) · performance (7) ·
plsql (10) · security (6) · sql-dev (6) · sqlcl (12). Entry index: `knowledge/SKILL.md`.

## Validation status

- Action scripts: `bash -n` **210/210 OK**, PowerShell parse **210/210 OK**, full `.sh`/`.ps1`
  parity. Bootstrap scripts validated on creation. Re-validate after any edit.
- Knowledge: vendored verbatim from upstream (source-backed; each page ends in `## Sources`).

## Tier policy (global)

T1 read-only self-executes · T2 reversible self-executes only with `--dry-run` default + explicit
`--execute` + logging + postcheck (max self-exec tier) · T3 destructive/recovery/HA/structural is
runbook-only + human approval token. Mirrors Oracle's guidance: least-priv user, non-prod first,
audit, never auto-approve.

## Native integration

In-DB → official SQLcl MCP (`sql -mcp`, 25.2+, conn `dba_ai_conn`). Host ops → the custom guarded
**`oracle-dba-ops` MCP** (BUILT, `mcp-server/`) — a tier-aware gateway to the action scripts. See
`references/INTEGRATION-PLAYBOOK.md`, `mcp-server/README.md`, and the authoritative
`knowledge/sqlcl/sqlcl-mcp-server.md`.

## Known gaps / follow-ons

1. ~~Custom `oracle-dba-ops` MCP server~~ — **BUILT** (`mcp-server/`, self-test 12/12, registered by `bootstrap --register-mcp`).
2. **Real-DB validation** — scripts + MCP server are syntactically/protocol validated; not yet run against a live non-prod DB (the MCP server's `run_action` will execute the real scripts there).
3. **Upstream sync** — `knowledge/` is a point-in-time vendor of `oracle/skills`; re-sync periodically (`git -C oracle-skills-upstream pull`, then re-copy `db/` → `knowledge/`).
4. **Version reconciliation** — action automation verified on 19c & 23ai; Oracle knowledge notes reference 26ai. Verify version-specific items against the running release.
