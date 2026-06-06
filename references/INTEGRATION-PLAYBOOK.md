# Oracle DBA Skill Library — Native Integration Playbook

> **SUPER-LIBRARY NOTE:** The authoritative, source-backed SQLcl-MCP reference is now vendored at
> `knowledge/sqlcl/sqlcl-mcp-server.md` — it has the full restrict-level table (level 4 default),
> the five MCP tools (`list-connections`, `connect`, `disconnect`, `run-sql`, `run-sqlcl`),
> `DBTOOLS$MCP_LOG`, `V$SESSION` tagging, `TNS_ADMIN`/`JAVA_HOME` config, and troubleshooting.
> Read that for *wiring*; read this for the *architecture/decisions* on top of it. Version note:
> Oracle's knowledge pages use a **19c→26ai** baseline while our action automation is verified on
> **19c & 23ai** — treat version-specific items as verify-before-trust. The custom guarded
> `oracle-dba-ops` MCP described in §2/§7 is **now BUILT** at `mcp-server/oracle_dba_ops_mcp.py`
> (pure-stdlib Python; a tier-aware gateway to the action scripts; self-test 12/12 pass; register
> with `bootstrap --register-mcp`). See `mcp-server/README.md`.

How to wire this Claude Code skill library to Oracle Database 19c/23ai **natively** —
setup/wiring, runtime operation, and safety/governance. Derived from a fan-out,
adversarially-verified research pass (25 claims tested → 12 confirmed). Confidence is
flagged per section. **Verify version-specific details against your installed SQLcl
release** — this is a fast-moving area (SQLcl 25.2 Sept 2025 → 25.4/26.1).

---

## 0. TL;DR — recommended architecture

Two cooperating **stdio** MCP servers, registered with Claude Code, behind the library's
tier policy (T1 self-exec / T2 dry-run+execute / T3 runbook+approval-token):

```
                         ┌──────────────────────────────────────┐
   Claude Code  ────────▶│ 1) sqlcl  (Oracle official, sql -mcp)  │  in-DB SQL / PL-SQL
   (oracle-dba   stdio   │    run-sql, connect, list-connections  │  via dba_ai_conn
    skills)              └──────────────────────────────────────┘  (restrict level 4:
        │                                                            NO host commands)
        │                ┌──────────────────────────────────────┐
        └───────stdio───▶│ 2) oracle-dba-ops  (CUSTOM, you build) │  RMAN, Data Pump,
                         │    typed+guarded tools, tiered, logged │  dgmgrl, srvctl,
                         └──────────────────────────────────────┘  AHF/TFA, OS, recovery
```

- **In-database work** (SQL, PL/SQL, dictionary queries, DDL via SQLcl) → **Oracle's
  official SQLcl MCP Server**. It already handles connections, credential resolution, and
  audit logging.
- **Everything at the OS/host boundary** (RMAN, Data Pump binaries, `dgmgrl`, `srvctl`,
  `ahfctl`/`tfactl`, recovery, file cleanup) → a **custom guarded MCP server you build**,
  because SQLcl MCP **cannot** run host commands by design.
- **T3 destructive/recovery** stays **runbook-only behind a human approval token** — which
  matches Oracle's own published guidance ("NEVER enable auto-approve").

---

## 1. Component 1 — Oracle SQLcl MCP Server (in-database) `confidence: HIGH`

**What it is.** Oracle's official, native in-database MCP integration, embedded in SQLcl.

| Property | Detail | Source |
|---|---|---|
| Min version | **SQLcl 25.2+** (absent in 24.3 and earlier); needs **Java 17+** | Oracle 25.2 relnotes; oracle/skills repo |
| Launch | single command **`sql -mcp`** (stdio server) | Oracle docs; oracle/skills |
| Transport | **stdio only** — no HTTP/SSE/WebSocket | oracle/skills repo |
| Tools exposed | **`list-connections`, `connect`, `run-sql`** reliably present; `disconnect`, `run-sqlcl` documented. **Growing set (~monthly).** Do NOT hard-code an exact tool list. | thatjeffsmith.com (Oracle SQLcl PM); Oracle tools doc |
| Concurrency | **one active DB connection per `sql -mcp` process** | oracle/skills repo |
| Default safety | starts at **restrict level 4** = "prohibits running host commands, scripts, and other potentially sensitive operations" | Oracle restrict-levels doc (verbatim) |

**Credentials — the load-bearing rule** `confidence: HIGH`
- The MCP server resolves credentials **only** through SQLcl's pre-saved connection store
  (`~/.dbtools`). It does **NOT** accept credentials on the command line and there is **no
  supported mechanism** to pass passwords via environment variables.
- Connections **must** be saved with **`-savepwd`** or "the AI client cannot authenticate
  when calling the `connect` tool."
- Multiple named connections can be saved and switched (one active at a time) — **this is
  how the library binds the least-privilege `dba_ai_conn`** and how fleet addressing works.

```bash
# Save the least-privilege, password-saved connection the skills reference.
# (Wallet/TCPS specifics: see Open Questions §6 — verify for your setup.)
sql /nolog
SQL> conn -save dba_ai_conn -savepwd DBA_AI/<pwd>@<tns_or_ezconnect>
SQL> exit
```

**Built-in observability (satisfies "audit the agent" partially)** `confidence: HIGH`
- Populates `V$SESSION.MODULE` with the MCP client and `V$SESSION.ACTION` with the LLM name.
- Creates table **`DBTOOLS$MCP_LOG`** recording every interaction and SQL execution.
- Tags all LLM queries with a `/* LLM in use ... */` comment for log identification.
- **Caveat:** `DBTOOLS$MCP_LOG` appears tied to write-mode connections and has **no
  auto-purge** — manage retention. Treat it as a *complement* to, not a replacement for,
  Oracle Unified Auditing.

**Hard limit that defines the rest of the design** `confidence: HIGH (default), MEDIUM (exact phrasing)`
- Coverage stops at the database boundary. Restrict level 4 blocks host commands, so there
  is **no native path for RMAN, Data Pump binaries, `dgmgrl`, `srvctl`, AHF/TFA, OS files,
  or recovery**. Those require Component 2.

---

## 2. Component 2 — Custom guarded "oracle-dba-ops" MCP server (host boundary) `confidence: HIGH (pattern)`

Build a small stdio MCP server that fronts the host-level tools with a **typed, logged,
permissioned** surface. This is where the library's tier semantics actually live —
**they are NOT inherited from off-the-shelf shell MCP servers and must be custom-built.**

**Proven security pattern to follow** (validated against `shell-mcp`, OWASP MCP Top-10
MCP05:2025, Snyk, SecureFlag):
1. **Read-only allowlist on by default** → maps to **T1** (status checks, `LIST`, `REPORT`,
   `dgmgrl show configuration`, `srvctl status`). Self-executes.
2. **Write/mutating ops are explicit opt-in** → maps to **T2**, and the server must add the
   library's **`--dry-run` default** (RMAN `VALIDATE`/`PREVIEW`, `impdp ... SQLFILE=`,
   `dgmgrl VALIDATE`) requiring an explicit execute flag to act.
3. **Spawn the target binary directly with discrete arguments — no shell invoked**
   (`execFile`/`spawn` with `shell:false` + argument arrays), and **reject shell
   metacharacters** (`; && || | $() backticks > < >>`). This kills shell injection (CWE-78).
4. **Still validate the binary's own subcommands/args** per tier (argument injection is a
   residual risk even with no shell) — whitelist exactly the RMAN/Data Pump/dgmgrl
   subcommands each tier permits.
5. **T3 = runbook + approval token.** The approval-token issue/verify flow and structured
   audit logging are **your code** — no shell MCP ships them.

**One tool ≈ one guarded capability**, e.g. `rman_backup` (T2), `rman_validate` (T1),
`datapump_export` (T2), `recover_database` (T3→refuses without token, else emits runbook),
`dg_show_config` (T1), `dg_switchover` (T3). Each tool: tier, dry-run default, structured
log line, token gate.

---

## 3. Registration with Claude Code `confidence: HIGH`

Both servers register identically — stdio child process via `command` + `args`.

```bash
# Oracle official (in-DB)
claude mcp add sqlcl /path/to/sqlcl/bin/sql -- -mcp

# your custom guarded host server
claude mcp add oracle-dba-ops node /path/to/oracle-dba-ops/index.js
```

Or in `.mcp.json` (absolute paths):
```json
{
  "mcpServers": {
    "sqlcl":          { "command": "/opt/sqlcl/bin/sql", "args": ["-mcp"] },
    "oracle-dba-ops": { "command": "node", "args": ["/opt/oracle-dba-ops/index.js"] }
  }
}
```
Communication is JSON-RPC over stdin/stdout; the host launches each as a child process.

---

## 4. Runtime operation — how the skills drive this `confidence: HIGH (wiring) / MEDIUM (dry-run mapping)`

| Skill action | Routes to | Notes |
|---|---|---|
| Any SQL / PL-SQL / dictionary query / monitoring SELECT | `sqlcl` → `run-sql` via `dba_ai_conn` | T1/T2; SQLcl tags + logs it |
| RMAN backup / crosscheck / Data Pump / catalog | `oracle-dba-ops` (or the existing `.sh`/`.ps1`) | T2, dry-run default |
| Recovery / switchover / failover / drops | **runbook + approval token** (via `oracle-dba-ops` T3 gate) | never self-executes |
| OS file cleanup, log rotation, AHF/TFA collect | `oracle-dba-ops` | T1 read / T2 write |

- **Dry-run mapping** (verify per tool): RMAN → `VALIDATE` / `RESTORE ... PREVIEW`;
  Data Pump import → `SQLFILE=` (generate DDL, change nothing); Data Guard → `dgmgrl
  VALIDATE ...` before `SWITCHOVER`.
- **Fleet / multi-DB addressing:** one `sql -mcp` process = one DB session. For N
  databases, save N named connections and either switch via `connect`/`disconnect` within a
  session or run N server processes. The custom server should take a target-DB argument and
  resolve to the matching named connection / `ORACLE_SID`.

---

## 5. Safety & governance `confidence: HIGH (Oracle guidance) / LOWER where noted`

Oracle's own published guidance (advisory "should", not contractual) maps cleanly onto the
library's tier model:
- **"When you grant an LLM access to your database, it introduces significant security
  risks."** → justifies the whole guarded design.
- **Minimum permissions** — the LLM's DB user gets the absolute minimum. **No SYS/SYSTEM.**
  (`dba_ai_conn` is the least-privilege user.)
- **Avoid production access** — prefer a sanitized read-only replica or data subset;
  production use "strictly monitored." (Reflect this in INSTALL: validate on non-prod first.)
- **Audit LLM activity** — combine `DBTOOLS$MCP_LOG` + Oracle **Unified Auditing** on the
  `dba_ai_conn` user; alert on anomalies.
- **NEVER enable auto-approve; always human-review before approving.** → this is exactly the
  **T3 approval-token gate**, enforced in the MCP client + custom server, not the database.

---

## 6. Honest gaps — not yet evidenced; close before production `confidence: LOW / UNVERIFIED`

These were asked but **not** substantiated by surviving verified claims. Do not treat as
settled; they warrant a focused follow-up research pass or a lab test:

1. **Wallet / external password store / TCPS mechanics** for SQLcl named connections beyond
   `~/.dbtools` + `-savepwd` (how `cwallet.sso`/mTLS connections are saved & resolved).
2. **Oracle 23ai access-control features** to gate the LLM user — **SQL Firewall**, privilege
   analysis, **Database Vault** realms/command rules — and how they interact with Unified
   Auditing for MCP activity.
3. **Select AI / DBMS_CLOUD_AI, OCI native managed MCP servers, OEM/Cloud Control REST**
   as alternatives/complements — when to use them instead of this architecture. (Real Oracle
   sources exist — OCI managed MCP, Autonomous DB MCP, oracle/skills "Database Skills" — but
   no claim survived verification; treat as leads, not conclusions.)
4. **Concrete dry-run/approval-token implementation** inside the custom server for each
   RMAN/Data Pump/dgmgrl/srvctl operation.

---

## 7. What to build next (engineering follow-ons)

1. **`oracle-dba-ops` custom MCP server** (§2) — the single biggest unbuilt piece; turns the
   `.sh`/`.ps1` scripts + runbooks into a typed, tier-guarded, token-gated tool surface.
2. **Connection bootstrap** — save `dba_ai_conn` with `-savepwd`; create the least-privilege
   `DBA_AI` user; enable Unified Auditing on it; set `DBTOOLS$MCP_LOG` retention.
3. **Follow-up research pass** on the §6 gaps (23ai SQL Firewall/Database Vault, wallet/TCPS,
   Select AI vs MCP, dry-run mapping).

---

## Key sources (primary unless noted)
- Oracle SQLcl MCP — Using / Restrict Levels / Tools / Starting & Managing (docs.oracle.com, 25.2–25.4)
- Oracle SQLcl 25.2 release notes (oracle.com/tools/sqlcl)
- oracle/skills repo — `db/sqlcl/sqlcl-mcp-server.md` (github.com/oracle/skills)
- thatjeffsmith.com — "Getting started with our MCP Server for Oracle Database" (Oracle SQLcl PM)
- modelcontextprotocol.io — build-server / security best practices
- github.com/devrelopers/shell-mcp — guarded stdio shell MCP reference pattern
- OWASP MCP Top 10 (MCP05:2025 Command Injection); Snyk; SecureFlag — injection mitigation
- Oracle 19c security / Database Vault docs; OCI native managed MCP blog; Oracle Select AI (landscape leads)

*Generated from deep-research run wf_489645a7-4c4. Treat version-specific items as
verify-before-trust.*
