# Knowledge ↔ Action Map

The bridge between the **action** domains (executable, tier-gated) and the vendored Oracle
**knowledge** base (`knowledge/`, source-backed guidance). Read the knowledge page(s) to
understand *how/why*, then execute via the action domain under the tier policy.

## Universal — load for EVERY changing operation

These agent-safety pages apply to all 24 action domains and back the `_common` harness:

- `knowledge/agent/destructive-op-guards.md` — pre-flight before DROP/TRUNCATE/DELETE (deps, FKs, grants, locks, DDL snapshot)
- `knowledge/agent/idempotency-patterns.md` — MERGE, CREATE OR REPLACE, existence checks, migration tracking (mirrors our `--dry-run`/no-op idempotency)
- `knowledge/agent/safe-dml-patterns.md` — SAVEPOINT, count-before-delete, dry-run previews
- `knowledge/agent/schema-discovery.md` — inspecting ALL_DEPENDENCIES/ALL_CONSTRAINTS/etc.
- `knowledge/agent/ora-error-catalog.md` — handling ORA- errors
- `knowledge/agent/intent-disambiguation.md`, `nl-to-sql-patterns.md`, `client-identification.md`
- Integration: `knowledge/sqlcl/sqlcl-mcp-server.md` (authoritative MCP wiring, restrict levels, tools, logging)

## Per-domain mapping

| Action domain | Primary knowledge pages |
|---|---|
| `provisioning-installation-configuration/` | `architecture/multitenant.md`, `architecture/rac-concepts.md`, `design/tablespace-design.md`, `design/data-modeling.md`, `admin/user-management.md`, `features/database-links.md`, `sqlcl/sqlcl-basics.md` |
| `user-role-access-management/` | `security/privilege-management.md`, `admin/user-management.md`, `security/row-level-security.md`, `agent/destructive-op-guards.md` (DROP USER) |
| `monitoring-alerting/` | `monitoring/alert-log-analysis.md`, `monitoring/health-monitor.md`, `monitoring/adrci-usage.md`, `monitoring/top-sql-queries.md`, `monitoring/space-management.md`, `performance/ash-analysis.md` |
| `space-storage-management/` | `monitoring/space-management.md`, `design/tablespace-design.md`, `design/partitioning-strategy.md`, `admin/undo-management.md` |
| `backup-and-recovery/` | `backup-recovery/rman-basics.md`, `backup-recovery/rman-overview.md`, `backup-recovery/autonomous-recovery-service.md`, `backup-recovery/cloud-protect.md` |
| `performance-tuning-diagnostics/` | `performance/explain-plan.md`, `performance/awr-reports.md`, `performance/ash-analysis.md`, `performance/wait-events.md`, `performance/optimizer-stats.md`, `performance/index-strategy.md`, `performance/memory-tuning.md`, `sql-dev/sql-tuning.md`, `plsql/plsql-performance.md` |
| `patching-upgrades/` | `devops/online-operations.md`, `devops/edition-based-redefinition.md`, `architecture/rac-concepts.md`, `migrations/migration-assessment.md` |
| `rac-high-availability/` | `architecture/rac-concepts.md`, `architecture/dataguard.md` |
| `data-guard-disaster-recovery/` | `architecture/dataguard.md`, `admin/dataguard.md`, `admin/redo-log-management.md` |
| `goldengate-replication/` | `features/materialized-views.md`, `features/database-links.md`, `features/advanced-queuing.md` |
| `cloning-refresh-migration/` | `migrations/migration-assessment.md`, `migrations/oracle-migration-tools.md`, `migrations/migration-cutover-strategy.md`, `migrations/migration-data-validation.md`, `migrations/migrate-*.md`, `architecture/multitenant.md`, `security/data-masking.md` |
| `multitenant-cdb-pdb/` | `architecture/multitenant.md` |
| `job-scheduling-automation/` | `features/dbms-scheduler.md`, `sqlcl/sqlcl-scheduler-daemon.md`, `sqlcl/sqlcl-background-jobs.md` |
| `routine-maintenance/` | `performance/optimizer-stats.md`, `features/materialized-views.md`, `design/partitioning-strategy.md`, `agent/idempotency-patterns.md` |
| `security-encryption-auditing/` | `security/auditing.md`, `security/encryption.md`, `security/data-masking.md`, `security/network-security.md`, `security/privilege-management.md`, `security/row-level-security.md`, `plsql/plsql-security.md` |
| `networking-connectivity/` | `security/network-security.md`, `appdev/connection-pooling.md` |
| `flashback-technologies/` | `agent/destructive-op-guards.md`, `admin/undo-management.md` |
| `capacity-planning-reporting/` | `monitoring/space-management.md`, `performance/awr-reports.md`, `sqlcl/sqlcl-awr.md` |
| `incident-problem-management/` | `agent/ora-error-catalog.md`, `monitoring/adrci-usage.md`, `monitoring/alert-log-analysis.md`, `monitoring/health-monitor.md`, `performance/wait-events.md` |
| `exadata-engineered-systems/` | `architecture/exadata-features.md`, `architecture/inmemory-column-store.md` |
| `advanced-features/` | `architecture/inmemory-column-store.md`, `design/partitioning-strategy.md`, `features/vector-search.md`, `features/dbms-vector.md`, `features/select-ai.md`, `features/ai-profiles.md`, `appdev/sql-property-graph.md` |
| `enterprise-manager-oem-tooling/` | `monitoring/top-sql-queries.md`, `monitoring/health-monitor.md`, `sqlcl/sqlcl-basics.md` |
| `cloud-autonomous-oci/` | `architecture/oracle-cloud-oci.md`, `features/select-ai.md`, `features/ai-profiles.md`, `backup-recovery/autonomous-recovery-service.md`, `backup-recovery/cloud-protect.md` |
| `decommissioning-lifecycle-end/` | `agent/destructive-op-guards.md`, `security/data-masking.md`, `security/encryption.md` |

## Knowledge-only areas (no action domain — pure dev/guidance)

These have no executable counterpart; they extend the library's reach for developers/agents:

- `knowledge/appdev/` — JDBC, node-oracledb, python-oracledb, .NET, Go, MLE/JS-in-DB, JSON/XML, spatial, Text, property graph, transactions, locking, sequences, pooling
- `knowledge/frameworks/` — SQLAlchemy, Django, Pandas, Spring JPA, MyBatis, TypeORM, Sequelize, Dapper, GORM
- `knowledge/plsql/` — package design, error handling, performance, collections, cursors, debugging, code quality, compiler options
- `knowledge/sql-dev/` — SQL patterns, tuning, dynamic SQL, injection avoidance, best practices
- `knowledge/ords/` — ORDS architecture, install, REST design, auth, monitoring
- `knowledge/containers/` — OCR database container images and selection
- `knowledge/devops/` — schema migrations, online ops, edition-based redefinition, testing, SQL version control
- `knowledge/features/` — AQ, scheduler, MViews, DBLinks, APEX, vector search, SELECT AI, virtual columns
- `knowledge/sqlcl/` — full SQLcl toolbelt (Liquibase, DIFF, data loading, scripting, CI/CD, formatting, DDL gen)
