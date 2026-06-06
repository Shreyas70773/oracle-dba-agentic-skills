# Oracle DBA - Networking & Connectivity: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (STRUCTURAL / DESIGN-LEVEL networking).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs CMAN setup or deep network tuning. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not edit `cman.ora`/`sqlnet.ora`/`listener.ora`,
> do not bounce a production listener, do not change SDU on a live config.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA`**. The operator supplies any privileged connection
  **interactively** — never the default, never auto.
- **Host tools** (`lsnrctl`, `cmctl`, `srvctl`, `tnsping`, `adrci`) use **OS / wallet
  authentication only**. NEVER put credentials on a command line. `cman.ora`,
  `sqlnet.ora`, `listener.ora`, `tnsnames.ora` hold connect descriptors and tuning
  knobs, **never passwords**.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<CMAN_HOST>` are values you
  substitute, not secrets.
- **Back up before every edit.** Every `*.ora` change in this file is preceded by a
  timestamped copy so it is reversible:
  - Linux:   `cp -p $TNS_ADMIN/sqlnet.ora $TNS_ADMIN/sqlnet.ora.$(date -u +%Y%m%dT%H%M%SZ).bak`
  - Windows: `Copy-Item $env:TNS_ADMIN\sqlnet.ora "$env:TNS_ADMIN\sqlnet.ora.$((Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')).bak"`
- **Logging**: when an operator drives one of these from a wrapper, log each
  significant event with `log_event networking <task> T3 false <outcome> ...`.
  Canonical log paths:
  - Linux:   `/var/log/oracle-dba/networking/networking.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/networking/networking.log`
- **Approval gate (every section).** Before any change, the operator passes a real
  change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token networking <task-id> \
    ".claude/skills/oracle-dba/networking-connectivity/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill networking -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/networking-connectivity/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are called
  out inline and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance window confirmed; stakeholders told connections may blip.
2. [ ] **Current state captured**: copy the relevant `*.ora` files (`cman.ora`,
       `sqlnet.ora`, `listener.ora`, `tnsnames.ora`) to timestamped `.bak`; record
       `lsnrctl status`, `cmctl show all` (if CMAN), and the current
       `service_names`/`local_listener`/`remote_listener` parameters.
3. [ ] **Right environment**: triple-check `ORACLE_HOME`, `TNS_ADMIN`, `ORACLE_SID`,
       host, and which listener/CMAN you are touching. Editing the wrong `TNS_ADMIN`
       (multiple homes / Grid vs RDBMS home) is the classic mistake.
4. [ ] **Blast radius understood**: a listener/CMAN bounce drops *new* connection
       acceptance briefly; SDU/buffer changes only take effect on *new* connections;
       a `sqlnet.ora` typo can break *all* connectivity. Have the rollback (restore
       `.bak` + reload) open in front of you.
5. [ ] **Grid/Restart awareness**: if Oracle Restart or Grid Infrastructure manages the
       listener, use `srvctl` (not raw `lsnrctl`) so CRS does not fight you.
6. [ ] **Baseline measurement** (tuning only): capture a *before* throughput/latency
       number so you can prove the change helped (and roll back if it didn't).
7. [ ] **Communication + rollback plan** ready and reviewed.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Connection Manager (CMAN) setup | [`#cman-setup`](#cman-setup) | `cman.ora`, `cmctl`, proxy/firewall/multiplex/ACL |
| 2 | Network performance / SDU / buffer tuning | [`#network-tuning`](#network-tuning) | SDU, SEND/RECV buffers (BDP), timeouts, dead-connection detection |

---

<a id="cman-setup"></a>
## 1. Connection Manager (CMAN) setup — TIER 3

**Anchor:** `#cman-setup` · **task-id:** `cman-setup`

### When it applies
Stand up an **Oracle Connection Manager (CMAN)** proxy/gateway in front of one or more
databases to provide: a single firewall ingress point (proxy + TCP/IP access control),
**session multiplexing/concentration** (many client sessions over fewer connections to
the DB), and protocol/connection filtering. Common for DMZ ingress, multi-tenant
consolidation, and reducing the connection footprint of large app tiers.
> CMAN is a **separate Oracle Net component** (part of the client/Oracle Net or a
> dedicated CMAN install), configured by `cman.ora` and controlled by `cmctl`. It is
> independent of the database listener — it forwards to the DB's listener/service.

### Pre-flight checklist (in addition to the universal list)
- [ ] CMAN software installed on the gateway host; `cmctl` on `PATH` (`$ORACLE_HOME/bin`).
- [ ] You know the **CMAN host alias/name** (`<CMAN_NAME>`), the **CMAN listen
      host:port** (`<CMAN_HOST>:<CMAN_PORT>`, often 1521 or a dedicated port), and the
      **target DB listener** endpoint(s) and service name(s) it will forward to.
- [ ] **Firewall rules**: clients can reach `<CMAN_HOST>:<CMAN_PORT>`; CMAN host can
      reach the DB listener host:port.
- [ ] **Access-control policy** decided: which source subnets/services are
      allowed/denied (CMAN rule-based ACL). Default-deny is the safer posture.
- [ ] **High availability** decided: single CMAN is a SPOF; plan a second CMAN +
      client-side address-list failover or a load balancer if this is on the critical path.
- [ ] Approval token in hand. Gate with `require_approval_token networking cman-setup ...#cman-setup`.

### Configure `cman.ora` (on the CMAN/gateway host, in its `TNS_ADMIN`)
> 19c and 23ai: **identical `cman.ora` structure.** Back up first (see header).
> Substitute `<CMAN_NAME>`, `<CMAN_HOST>`, `<CMAN_PORT>`, target subnets/services.

```ini
# $TNS_ADMIN/cman.ora  (gateway host)
CMAN_<CMAN_NAME> =
  (CONFIGURATION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = <CMAN_HOST>)(PORT = <CMAN_PORT>))
    (RULE_LIST =
      # Allow app subnet to the intended service; default-deny everything else.
      (RULE =
        (SRC = 10.10.0.0/24)(DST = <DB_LISTENER_HOST>)(SRV = <SERVICE_NAME>)
        (ACTION = ACCEPT)
        (ACTION_LIST = (AUT = ON)(MCT = 120)(MIT = 30))
      )
      (RULE =
        (SRC = *)(DST = *)(SRV = cmon)(ACTION = ACCEPT)   # local admin (cmctl)
      )
      (RULE = (SRC = *)(DST = *)(SRV = *)(ACTION = REJECT))  # default deny
    )
    (PARAMETER_LIST =
      (MAX_CONNECTIONS = 1024)        # per gateway process
      (IDLE_TIMEOUT = 0)              # 0 = no idle timeout (set per policy)
      (INBOUND_CONNECT_TIMEOUT = 60)
      (SESSION_TIMEOUT = 0)
      (MAX_GATEWAY_PROCESSES = 16)
      (MIN_GATEWAY_PROCESSES = 2)
      (LOG_LEVEL = SUPPORT)           # ADMIN|SUPPORT|USER|OFF; SUPPORT for bring-up, lower later
      (TRACE_LEVEL = OFF)             # set USER/ADMIN/SUPPORT only while debugging
      (ASO_AUTHENTICATION_FILTER = OFF)
    )
  )
```

> **Session multiplexing/concentration** is the default proxy behaviour; `MAX_CONNECTIONS`
> and `MAX_GATEWAY_PROCESSES` bound the fan-in. For pure *firewall* use you can keep
> rules tight and route 1:1.

### Start and verify CMAN with `cmctl` (host, OS auth)
```bash
# Linux (bash). Set TNS_ADMIN to the dir holding the cman.ora above.
export TNS_ADMIN=/u01/app/oracle/network/admin
cmctl
  administer cman_<CMAN_NAME>
  startup
  show status
  show services
  show all
  show parameters
  exit
# or one-shot:
cmctl startup -c cman_<CMAN_NAME>
cmctl show status -c cman_<CMAN_NAME>
```
```powershell
# Windows (PowerShell)
$env:TNS_ADMIN = 'C:\app\oracle\network\admin'
cmctl startup -c cman_<CMAN_NAME>
cmctl show status -c cman_<CMAN_NAME>
cmctl show services -c cman_<CMAN_NAME>
```

### Point clients at CMAN (client `tnsnames.ora`)
A client connects to CMAN, which forwards to the DB service. Prefer a
`(SOURCE_ROUTE = YES)` address list so the hop is explicit:
```ini
APP_VIA_CMAN =
  (DESCRIPTION =
    (SOURCE_ROUTE = YES)
    (ADDRESS = (PROTOCOL = TCP)(HOST = <CMAN_HOST>)(PORT = <CMAN_PORT>))   # hop 1: CMAN
    (ADDRESS = (PROTOCOL = TCP)(HOST = <DB_LISTENER_HOST>)(PORT = 1521))   # hop 2: DB listener
    (CONNECT_DATA = (SERVICE_NAME = <SERVICE_NAME>))
  )
```
> For the simple proxy case (no source route) clients point at
> `<CMAN_HOST>:<CMAN_PORT>` with the target `SERVICE_NAME`; CMAN resolves the route
> from its rules. A single-hop alias can be added with the T2 helper
> `scripts/tnsnames_maintenance.sh add --alias APP_VIA_CMAN ...`; multi-hop
> SOURCE_ROUTE descriptors are edited by hand and validated here.

### Verification
```bash
# From a client host:
tnsping APP_VIA_CMAN            # expect OK via the CMAN hop

# On the CMAN host:
cmctl show status -c cman_<CMAN_NAME>          # STATE = RUNNING; gateways registered
cmctl show connections -c cman_<CMAN_NAME>     # active proxied connections appear
cmctl show rules -c cman_<CMAN_NAME>           # ACL loaded as intended
# CMAN logs/traces live in ADR under diag/netcman/...  (adrci> show alert)
```
- [ ] A test client connects **through** CMAN and reaches the right service.
- [ ] A client from a **denied** subnet/service is **rejected** (proves default-deny).
- [ ] `log_event networking cman-setup T3 false ok ...` recorded.

### Rollback / abort guidance
- **Stop CMAN**: `cmctl shutdown -c cman_<CMAN_NAME>` (clients fail over to a direct
  address only if their descriptor lists one — coordinate first).
- **Revert config**: restore the `cman.ora.<ts>.bak`, then `cmctl reload -c
  cman_<CMAN_NAME>` (reloads rules/params without a full restart) or `shutdown`/`startup`.
- **Client side**: restore the `tnsnames.ora.<ts>.bak` so clients go direct again.
- If bring-up fails: set `(LOG_LEVEL = SUPPORT)(TRACE_LEVEL = SUPPORT)` in `cman.ora`,
  `cmctl reload`, reproduce, read the CMAN log/trace under ADR (`diag/netcman/...`),
  then lower the levels again. Do **not** leave SUPPORT tracing on in production.

---

<a id="network-tuning"></a>
## 2. Network performance / SDU / buffer tuning — TIER 3

**Anchor:** `#network-tuning` · **task-id:** `network-tuning`

### When it applies
Improve Oracle Net throughput/latency for **bulk data movement** (Data Pump over
network links, large result sets, replication, cross-DC traffic, Data Guard redo
transport) on high-latency or high-bandwidth paths. The main knobs:
- **SDU (Session Data Unit)** — the Oracle Net packet payload size. Larger SDU = fewer
  round trips for big transfers. Default is 8192 bytes; max **2 MB (2097152)** on 19c
  and 23ai. Effective SDU is the **min of both endpoints'** SDU, so set it on **both**
  client and server side.
- **SEND_BUF_SIZE / RECV_BUF_SIZE** — TCP socket buffers. For high bandwidth-delay
  product (BDP) links these must be raised to keep the pipe full:
  `BDP = bandwidth(bytes/s) * round-trip-latency(s)`. Set buffers about equal to BDP
  (and ensure the **OS** TCP autotuning / max socket buffer allows it).
- **Timeouts / liveness**: `SQLNET.INBOUND_CONNECT_TIMEOUT`,
  `SQLNET.RECV_TIMEOUT`/`SEND_TIMEOUT`, `SQLNET.EXPIRE_TIME` (dead-connection detection).
> Tuning is **iterative and judgement-based**: change ONE knob, measure, keep or
> revert. This is why it is T3, not an automated script.

### Pre-flight checklist (in addition to the universal list)
- [ ] **Baseline captured**: a representative transfer time / throughput number
      (e.g. a fixed Data Pump or `SELECT` over the link) BEFORE any change.
- [ ] **BDP computed** for the path: measure latency (`ping`/`tnsping`) and known
      bandwidth; `BDP = BW_bytes_per_sec * RTT_seconds`. This sizes the buffers.
- [ ] **OS limits checked**: Linux `net.core.rmem_max` / `wmem_max` /
      `net.ipv4.tcp_rmem` / `tcp_wmem` must be >= the Oracle Net buffer you request, or
      the OS silently caps it. Windows: TCP autotuning enabled
      (`netsh int tcp set global autotuninglevel=normal`).
- [ ] **Both endpoints** identified — SDU and buffers must be set on **client and
      server** side to take effect (effective value = min of the two).
- [ ] **Change applies to NEW connections only** — existing sessions keep old values;
      plan a reconnect/bounce of the workload.
- [ ] Approval token. Gate: `require_approval_token networking network-tuning ...#network-tuning`.

### Where each knob lives (back up each file first — see header)
| Knob | Server side | Client side |
|------|-------------|-------------|
| SDU (default for all) | `sqlnet.ora`: `DEFAULT_SDU_SIZE = 65535` | `sqlnet.ora`: `DEFAULT_SDU_SIZE = 65535` |
| SDU (per service, server) | `listener.ora`: `(SID_DESC=(SDU=65535)(SID_NAME=...))` | — |
| SDU (per descriptor, client) | — | `tnsnames.ora`: `(DESCRIPTION=(SDU=65535)...)` |
| Socket buffers (per descriptor) | `listener.ora` `(ADDRESS=...(SEND_BUF_SIZE=)(RECV_BUF_SIZE=))` | `tnsnames.ora` `(DESCRIPTION=(SEND_BUF_SIZE=)(RECV_BUF_SIZE=)...)` |
| Socket buffers (global) | `sqlnet.ora`: `SEND_BUF_SIZE=` / `RECV_BUF_SIZE=` | `sqlnet.ora`: `SEND_BUF_SIZE=` / `RECV_BUF_SIZE=` |
| Dead-connection detection | `sqlnet.ora`: `SQLNET.EXPIRE_TIME = 10` | — |
| Inbound connect timeout | `sqlnet.ora`: `SQLNET.INBOUND_CONNECT_TIMEOUT = 60` (also `listener.ora` `INBOUND_CONNECT_TIMEOUT_<LSNR>`) | — |

### Example edits (19c & 23ai — identical syntax)

Server `sqlnet.ora` (global defaults):
```ini
DEFAULT_SDU_SIZE = 65535
SEND_BUF_SIZE = 1048576      # ~1 MB; size to your BDP, and raise OS wmem_max to match
RECV_BUF_SIZE = 1048576
SQLNET.EXPIRE_TIME = 10      # minutes; dead-connection detection probe
SQLNET.INBOUND_CONNECT_TIMEOUT = 60
```

Server `listener.ora` per-endpoint buffers (apply via the T2 wrapper backup+reload):
```ini
LISTENER =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = <HOST>)(PORT = 1521)
               (SEND_BUF_SIZE = 1048576)(RECV_BUF_SIZE = 1048576))
  )
```

Client `tnsnames.ora` descriptor (SDU + buffers for a bulk-transfer alias):
```ini
BULK_LOAD =
  (DESCRIPTION =
    (SDU = 65535)
    (SEND_BUF_SIZE = 1048576)
    (RECV_BUF_SIZE = 1048576)
    (ADDRESS = (PROTOCOL = TCP)(HOST = <DB_HOST>)(PORT = 1521))
    (CONNECT_DATA = (SERVICE_NAME = <SERVICE_NAME>))
  )
```

OS prerequisites (must allow the buffer you set):
```bash
# Linux: raise max socket buffers (persist in /etc/sysctl.conf), then sysctl -p
sysctl -w net.core.rmem_max=4194304
sysctl -w net.core.wmem_max=4194304
sysctl -w net.ipv4.tcp_rmem='4096 1048576 4194304'
sysctl -w net.ipv4.tcp_wmem='4096 1048576 4194304'
```
```powershell
# Windows: ensure TCP receive-window autotuning is enabled
netsh int tcp set global autotuninglevel=normal
netsh int tcp show global
```

### Apply (NEW connections only)
- `sqlnet.ora` / `tnsnames.ora` changes are read on the **next** connection — no
  restart needed; reconnect the workload.
- `listener.ora` `ADDRESS`-level buffer changes need a listener **reload**:
  `scripts/listener_restart.sh reload --listener <LSNR> --execute` (T2; least
  disruptive) — or `srvctl` if Grid-managed.
- `SQLNET.EXPIRE_TIME` change is picked up by the listener/server for new connections.

### Verification
```sql
-- via dba_ai_conn (read-only): negotiated transport attributes for current sessions
-- (19c & 23ai). V$SESSION_CONNECT_INFO carries the negotiated SDU and the TCP banner.
SELECT s.sid, s.username, ci.network_service_banner
FROM   v$session s
JOIN   v$session_connect_info ci ON ci.sid = s.sid
WHERE  ci.network_service_banner LIKE '%TCP%'
FETCH FIRST 20 ROWS ONLY;
```
```bash
# 1) Re-run the SAME baseline transfer and compare throughput / elapsed.
# 2) tnsping shows the descriptor resolves; lsnrctl status shows the listener up.
```
- [ ] Measured throughput improved (or, if not, the change is reverted — see below).
- [ ] No connection regressions; `lsnrctl status` healthy; no new ORA-12xxx in logs.
- [ ] `log_event networking network-tuning T3 false ok metric=throughput_mb_s value=<n> ...`.

### Rollback / abort guidance
- Each knob is reversible: restore the relevant `*.ora.<ts>.bak`, then reconnect the
  workload (and `listener_restart.sh reload` if `listener.ora` changed). SDU/buffers
  affect only new connections, so rollback is a reconnect away.
- **Change ONE knob at a time** and keep the baseline number; if a change does not
  measurably help (or hurts), revert it before trying the next. Oversized buffers
  waste memory and oversized SDU on a low-latency LAN gives little benefit — bigger is
  not always better.
- If connectivity breaks after a `sqlnet.ora` edit (typo): restore the `.bak`
  immediately; a malformed `sqlnet.ora` can block **all** new connections on that host.
- Leave Net tracing **OFF** in production; enable only transiently for diagnosis and revert.
