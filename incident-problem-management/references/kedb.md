# Known Error DB (KEDB) — Oracle DBA Incident & Problem Management

Read by `scripts/ora_error_diagnose.{sh,ps1}` (it prints the entry whose anchor matches
the diagnosed ORA code). One entry per ORA code, anchored `<a id="ora-<code>">`.
Maintain entries with `scripts/kedb_document.{sh,ps1}` (T2, `--dry-run` default) — do
not hand-edit unless you keep the anchor format intact. Seeded with the most common
incident-driving codes; grow it from each closed problem record. 19c and 23ai.

<a id="ora-01555"></a>
### ORA-01555 — snapshot too old
- **Cause:** Undo overwritten before a long-running query finished reading consistent images — undo tablespace too small / UNDO_RETENTION too low relative to query duration and concurrent DML; sometimes LOB undo / fetch-across-commit.
- **Recommended action:** Right-size the undo tablespace and raise UNDO_RETENTION to cover the longest query; for guaranteed retention use `RETENTION GUARANTEE` (watch space). Tune or break up the long query; avoid fetch-across-commit. Verify with `V$UNDOSTAT` (MAXQUERYLEN, TUNED_UNDORETENTION).
- **Related SR / MOS note:** none
- **Last updated (UTC):** 2026-06-05T00:00:00Z

<a id="ora-04031"></a>
### ORA-04031 — unable to allocate shared memory
- **Cause:** Shared pool / large pool fragmentation or undersize; excessive hard parsing from literal SQL; oversized PL/SQL or too many open cursors; in 19c+ often the result cache or a specific subpool.
- **Recommended action:** Identify the failing pool from the ORA-04031 args + `V$SGASTAT`. Short term: `ALTER SYSTEM FLUSH SHARED_POOL` (relief, not a fix). Durable: enable/raise Automatic Shared Memory Management (SGA_TARGET) or grow SHARED_POOL_SIZE; fix literal SQL with bind variables / CURSOR_SHARING. Collect an incident package (it is also an internal-style error) before raising an SR.
- **Related SR / MOS note:** none
- **Last updated (UTC):** 2026-06-05T00:00:00Z

<a id="ora-00060"></a>
### ORA-00060 — deadlock detected while waiting for resource
- **Cause:** Two or more sessions each hold a lock the other needs (classic row/TX deadlock), or unindexed foreign keys causing TM-lock escalation, or bitmap-index DML contention. Oracle kills one statement and writes a deadlock graph to the alert log / trace.
- **Recommended action:** This is normally an APPLICATION DESIGN issue, not a DBA fix — read the deadlock graph trace to find the two SQLs/objects, then have the app access rows in a consistent order and add the missing indexes on foreign-key columns. Use `scripts/hang_deadlock_analyze.sh` for the live blocking tree; recent ORA-00060s are summarised there.
- **Related SR / MOS note:** none
- **Last updated (UTC):** 2026-06-05T00:00:00Z

<a id="ora-00600"></a>
### ORA-00600 — internal error code (generic kernel exception)
- **Cause:** An Oracle kernel internal consistency check failed. The first `[argument]` after ORA-00600 identifies the internal check. Often a bug; can also be triggered by corruption, a known defect at a given patch level, or a specific SQL/feature interaction.
- **Recommended action:** L3 / Oracle-Support task — do NOT attempt a code-level fix. Capture the FIRST occurrence trace + incident package (`scripts/collect_diagnostics.sh`), search MOS for the first argument, and open an SR (`scripts/sr_log.sh`). Follow `references/runbooks.md#ora-600-7445`. Never restart blindly to "clear" it.
- **Related SR / MOS note:** none
- **Last updated (UTC):** 2026-06-05T00:00:00Z

<a id="ora-07445"></a>
### ORA-07445 — exception encountered: core dump (OS exception in a server process)
- **Cause:** A server process received an OS-level exception (e.g. SIGSEGV) and dumped core. The function name + signal in the message identify where. Frequently a bug or memory/stack corruption; sometimes OS/library or hardware.
- **Recommended action:** L3 / Oracle-Support task. Collect the trace + core + incident package via `scripts/collect_diagnostics.sh`, identify the failing function/signal, search MOS, and open an SR with `scripts/sr_log.sh`. Follow `references/runbooks.md#ora-600-7445`.
- **Related SR / MOS note:** none
- **Last updated (UTC):** 2026-06-05T00:00:00Z
