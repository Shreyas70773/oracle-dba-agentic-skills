# Networking & Connectivity - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the networking-connectivity skill — the listener
lifecycle, `listener.ora` / `tnsnames.ora` / `sqlnet.ora` / `cman.ora`, static and
dynamic service registration, connectivity testing, ORA-12xxx diagnosis, and the
Tier-3 CMAN / SDU-buffer tuning runbooks. All scripts and SQL in this skill are
written to run on BOTH releases; where behaviour differs the wrapper either branches
or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **Oracle Net config-file syntax is version-neutral.** Every `listener.ora`,
  `tnsnames.ora`, `sqlnet.ora`, and `cman.ora` construct this skill writes runs
  unchanged on 19c and 23ai; no version branching is needed in the file-edit family.
- **Host tools are version-neutral**: `lsnrctl`, `tnsping`, `srvctl`, `cmctl`, `adrci`
  take the same subcommands/flags this skill uses on both releases.
- **Dynamic registration** (`ALTER SYSTEM REGISTER`, `service_names`,
  `local_listener`/`remote_listener`, PMON/LREG) is identical; LREG (the Listener
  Registration process, split out from PMON in 12.2) owns registration on both.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; it operates
  against whatever container `dba_ai_conn` selects. Service registration and the
  diagnostic views below behave the same in a CDB root or a PDB.
- **23ai default-listener security posture is tighter** (see below); the *commands*
  are unchanged but you may need to explicitly allow what 19c allowed implicitly.

## Listener & service registration

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `lsnrctl status / start / stop / reload` | Supported | Supported | Same `listener_restart.*`; no branch. |
| `listener.ora` `DESCRIPTION_LIST` / `SID_LIST_<lsnr>` (static) | Supported | Supported | Same `listener_create_config.*` block writer. |
| Static service shows `status UNKNOWN` in `lsnrctl status` | Yes | Yes | Same detection in `connection_diagnose.*`. |
| Dynamic registration via `local_listener` / `remote_listener` + `ALTER SYSTEM REGISTER` | Supported (LREG) | Supported (LREG) | Same `force_service_registration.sql`; no branch. |
| `V$ACTIVE_SERVICES`, `DBA_SERVICES`, `V$DISPATCHER`, `V$INSTANCE`, `V$PARAMETER`, `V$RESOURCE_LIMIT` | Present | Present | Same `service_registration_status.sql` / `connection_diagnostics.sql`. |
| `srvctl` management of Grid/Restart listeners | Supported | Supported | `ODB_USE_SRVCTL=1` / `-Srvctl` path is identical. |
| `COST` (Class of Secure Transports) / valid-node-checking (`tcp.validnode_checking`, `tcp.invited_nodes`) | Supported; often not enforced by default | Supported; 23ai pushes secure-by-default and may ship tighter `sqlnet.ora` | Skill does not change COST/valnode automatically; if a connect that worked on 19c is refused on 23ai, check `sqlnet.ora` invited-nodes (note in CMAN/diag flow). |

## tnsnames.ora / sqlnet.ora / naming

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `tnsnames.ora` `DESCRIPTION` / `ADDRESS` / `CONNECT_DATA(SERVICE_NAME)` | Supported | Supported | Same `tnsnames_maintenance.*` block writer; `tnsping` validates on both. |
| EZConnect / EZConnect Plus (`host:port/service?param=...`) | EZConnect; EZConnect Plus from 19c | EZConnect Plus enhanced (more URL params) | Skill writes full descriptors (portable); EZConnect remains a client-side convenience on both. |
| `sqlnet.ora` `NAMES.DIRECTORY_PATH`, `DEFAULT_SDU_SIZE`, `SEND_/RECV_BUF_SIZE`, `SQLNET.EXPIRE_TIME`, `SQLNET.INBOUND_CONNECT_TIMEOUT` | Supported | Supported | Same knobs in the `#network-tuning` runbook; no branch. |
| Max SDU | 2 MB (2097152) | 2 MB (2097152) | Same ceiling; same `DEFAULT_SDU_SIZE`/per-descriptor `SDU` syntax. |
| Default `sqlnet.ora` strictness (TLS/encryption negotiation, deprecated cipher removal) | Looser defaults | 23ai removes older/weak algorithms and tightens negotiation defaults | If an old client/cipher worked on 19c but fails on 23ai, that is expected hardening — adjust `SQLNET.*` negotiation knobs deliberately (deep tuning runbook), do not weaken blindly. |

## Diagnostics views (ORA-12xxx triage)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `V$INSTANCE` (status, logins), `V$PARAMETER` (service_names, local_listener, ...) | Present | Present | Same `connection_diagnostics.sql`. |
| `V$RESOURCE_LIMIT` (processes/sessions) for ORA-12516/12519/12520 / ORA-00018/00020 | Present | Present | Same saturation check. |
| `V$ACTIVE_SERVICES.blocked` | Present | Present | Same "service accepting connections?" check. |
| `V$DIAG_PROBLEM` (incident/problem metadata for TNS errors) | Present (ADR) | Present (ADR) | Same recent-error sample; full text still in the host alert/listener log via `adrci`. |
| `V$SESSION_CONNECT_INFO.network_service_banner` (negotiated SDU/transport) | Present | Present | Used in the `#network-tuning` verification query. |
| `FETCH FIRST n ROWS ONLY` row-limit syntax | Supported (12c+) | Supported | Used throughout; no rownum fallback needed. |

## Connection Manager (CMAN)

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| `cman.ora` `CONFIGURATION` / `RULE_LIST` / `PARAMETER_LIST` | Supported | Supported | Same structure in `#cman-setup`; no branch. |
| `cmctl` subcommands (`startup`, `shutdown`, `reload`, `show status/services/connections/rules`, `administer`) | Supported | Supported | Same operator commands on both. |
| Rule-based ACL (SRC/DST/SRV ACCEPT/REJECT), session multiplexing | Supported | Supported | Same default-deny pattern recommended. |
| CMAN logs/traces in ADR (`diag/netcman/...`) | Yes | Yes | Same `adrci` / log path guidance. |
| Secure-transport defaults at the proxy | Standard | Tighter defaults consistent with 23ai hardening | If clients that traversed CMAN on 19c are refused on 23ai-era components, review transport/cipher negotiation deliberately. |

## Deprecations / desupport relevant to networking (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** No script assumes non-CDB; all in-DB
  work targets the container `dba_ai_conn` selects.
- **Weak/legacy network encryption algorithms** continue to be removed across releases;
  23ai defaults are stricter. The skill never *weakens* `sqlnet.ora`; algorithm changes
  are a deliberate, operator-driven decision in the deep-tuning runbook.
- **Pre-`SERVICE_NAME` `SID`-only connect data** still works for static registration on
  both, but `SERVICE_NAME` is the portable, preferred form this skill writes.
- No deprecated `V$` / `DBA_*` views or removed parameters from the 19c->23ai jump are
  used by this skill; all queries target objects present in both.

## General

- All `V$` / `DBA_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used here are
  present and behave identically on both releases.
- All `*.ora` syntax this skill emits (`listener.ora`, `tnsnames.ora`, `sqlnet.ora`,
  `cman.ora`) is accepted unchanged on 19c and 23ai.
- Any future per-version branch should be added to the relevant wrapper and noted here,
  per `_common/references/conventions.md` section 11.
