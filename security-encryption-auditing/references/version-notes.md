# Security, Encryption & Auditing - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the security-encryption-auditing skill — auditing
(Unified + traditional), security baseline / CIS hardening, sensitive-data discovery,
privilege analysis, CVE/patch level, and the encryption/security-architecture family
(TDE, wallet/keystore, key rotation, network encryption, Data Redaction, VPD, Database
Vault, AVDF). All SQL / PL-SQL in this skill is written to run on BOTH releases; where
behaviour differs the wrapper either branches or the operator follows the per-version
note below. Per `_common/references/conventions.md` section 11, record any new
per-version branch here.

## At-a-glance summary

- **Unified Auditing exists on both; the migration default differs.** 19c is typically
  *mixed-mode* (legacy `audit_trail` + Unified) on a fresh install; 23ai leans fully
  Unified and **traditional auditing is deprecated/removed-by-default**. Every audit
  query here reads `UNIFIED_AUDIT_TRAIL` / `AUDIT_UNIFIED_*` (present on both) and the
  KEYVAL `unified_auditing=TRUE|FALSE` line tells the operator which mode is live.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; it operates
  against whatever container `dba_ai_conn` selects. TDE keystore scope (CDB root vs PDB,
  united vs isolated keystore mode) is identical in concept on both; 23ai is CDB-only.
- **`ADMINISTER KEY MANAGEMENT` is the TDE DDL on both releases.** The `SYSKM`
  administrative privilege and the keystore lifecycle (CREATE, OPEN, SET KEY, rotate,
  MERGE, migrate to OKV/HSM) are the same family; 23ai adds conveniences but the 19c
  syntax remains valid. Runbooks give the exact per-release commands.
- **Privilege Analysis is usable in EE without an extra option** since 12c on both 19c
  and 23ai (it required Database Vault option only pre-12c). `DBMS_PRIVILEGE_CAPTURE`
  and the `DBA_USED_*` / `DBA_UNUSED_*` views are present and identical on both.
- **CVE / patch tooling is host-level on both.** `DBA_REGISTRY_SQLPATCH`, `datapatch`,
  and OPatch behave the same; 23ai continues the Release Update (RU) model. Applying a
  patch is structural/T3 on both releases.

## Auditing (Unified + Standard)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `UNIFIED_AUDIT_TRAIL`, `AUDIT_UNIFIED_POLICIES`, `AUDIT_UNIFIED_ENABLED_POLICIES` | Present | Present | Same queries in `audit_report.sql` / `unified_audit_status.sql`; no branch. |
| `V$OPTION 'Unified Auditing'` flag (pure vs mixed mode) | Often FALSE (mixed) on upgrade | Typically TRUE | Reported as KEYVAL; report works in either mode (also reads legacy where relevant). |
| Predefined policies `ORA_SECURECONFIG`, `ORA_LOGON_FAILURES`, `ORA_ACCOUNT_MGMT`, `ORA_DATABASE_PARAMETER` | Shipped | Shipped | `configure_unified_audit` enables/disables these (or any defined policy) the same way. |
| `AUDIT POLICY` / `NOAUDIT POLICY` DDL | Supported | Supported | Identical; reversible inverses underpin the T2 wrapper. |
| Traditional auditing (`audit_trail`, `DBA_AUDIT_TRAIL`, `AUD$`) | Supported (deprecated) | Deprecated; off by default / being removed | Skill reads it best-effort but standardises on Unified; never relies on legacy-only views. |
| `DBMS_AUDIT_MGMT.CLEAN_AUDIT_TRAIL` + `SET_LAST_ARCHIVE_TIMESTAMP` | Supported | Supported | `audit_purge.sql` uses the supported API on both; `AUDIT_TRAIL_UNIFIED/AUD_STD/OS/ALL` constants exist on both. |
| `DBA_AUDIT_MGMT_LAST_ARCH_TS` (housekeeping status) | Present | Present | Same status query in `audit_report.sql`. |

## Security baseline / CIS hardening & sensitive-data discovery

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `V$PARAMETER` security params (`sec_*`, `sql92_security`, `remote_os_authent`, `o7_dictionary_accessibility`, `audit_sys_operations`, ...) | Present | Present (some legacy defaults tightened) | Same allow-list in `baseline_param_apply.sql`; ALTER SYSTEM identical. 23ai already defaults several to the hardened value -> wrapper no-ops. |
| `DBA_USERS_WITH_DEFPWD` (default-password accounts) | Present | Present | Same control; 23ai ships fewer default-password accounts. |
| `DBA_PROFILES` PASSWORD limits (lockout/lifetime/verify fn) | Present | Present; 23ai default profile is stricter | Same query; PASS/FAIL scoring is value-based, not version-based. |
| `authentication_type` EXTERNAL/NONE; password verifier strength | Present | 23ai removes weak verifiers (10G); gradual password rollover GA | Reported; verifier-strength remediation is operator-driven (runbook). |
| `DBA_TAB_COLUMNS` for name-pattern PII discovery | Present | Present | Same metadata-only scan; reads no data, so no PII exposure on either. |
| `REDACTION_COLUMNS`, `DBA_TSDP_PROTECTION` | Present | Present | Same discovery of already-protected columns. |
| Schema-only / read-only / immutable-table style hardening features | n/a | New in 23ai | Out of scope for the assess scripts; note in runbooks if relevant to a baseline. |

## Privilege analysis

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_PRIVILEGE_CAPTURE.CREATE/ENABLE/DISABLE/GENERATE_RESULT` | Supported (EE, no extra option since 12c) | Supported | Same `privilege_capture_manage.sql`; `G_DATABASE` capture type on both. |
| `DBA_PRIV_CAPTURES`, `DBA_USED_SYSPRIVS/OBJPRIVS`, `DBA_UNUSED_SYSPRIVS/OBJPRIVS` | Present | Present | Same report queries; no branch. |
| Capture context types (DATABASE / ROLE / CONTEXT) | Supported | Supported | Wrapper uses whole-DB; runbook covers role/context-scoped captures. |

## Encryption / TDE / wallet / key rotation (Tier-3 runbooks)

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| `ADMINISTER KEY MANAGEMENT CREATE/OPEN/CLOSE KEYSTORE` | Supported | Supported | Same DDL; 23ai keeps software keystore + auto-login + OKV/HSM. |
| `... SET KEY` (set/rotate master key), `... CREATE KEY ... USE KEY` | Supported | Supported | Each SET KEY creates a NEW master key (key rotation is forward-only). |
| Keystore type column `WALLET_TYPE` in `V$ENCRYPTION_WALLET` (PASSWORD / AUTOLOGIN / LOCAL_AUTOLOGIN / OKV / HSM) | Present | Present | Same status query in `encryption_status.sql`. |
| `WALLET_ROOT` + `TDE_CONFIGURATION` parameters (replaces `sqlnet.ora ENCRYPTION_WALLET_LOCATION`) | Supported (recommended 19c) | Supported (standard in 23ai) | Runbook prefers `WALLET_ROOT`/`TDE_CONFIGURATION`; legacy `sqlnet.ora` location noted for older 19c configs. |
| `ENCRYPT TABLESPACE` / `... ENCRYPTION ONLINE` (online TS encryption) | Supported (12.2+) | Supported | Same online-encrypt path; AES256 default. |
| `V$ENCRYPTION_KEYS`, `V$ENCRYPTED_TABLESPACES`, `DBA_ENCRYPTED_COLUMNS` | Present | Present | Same metadata-only reporting (never key material). |
| Data Guard + TDE: keystore must be present on every standby; key changes must reach standbys | Required | Required | Runbook covers copying keystore / `ADMINISTER KEY MANAGEMENT` on standby; coordinate role transitions with the HA skill. |

## Network encryption / Data Redaction / VPD / Database Vault / AVDF (Tier-3)

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| Native network encryption (`SQLNET.ENCRYPTION_*`, `CRYPTO_CHECKSUM_*` in sqlnet.ora) | Supported | Supported; weak algorithms (DES/3DES/MD5/RC4) removed/discouraged | Runbook specifies AES256 + SHA256/384; avoid removed weak algos on 23ai. |
| TLS / TCPS (wallet certs, `TCPS` listener endpoint) | Supported | Supported | Same wallet/cert + listener.ora/sqlnet.ora steps; restart listener (host op). |
| Data Redaction `DBMS_REDACT.ADD_POLICY/ALTER_POLICY/DROP_POLICY` (Advanced Security Option) | Supported (ASO) | Supported (ASO) | Same API; ASO license required on both. ADD is one-shot; ALTER/DROP reverse. |
| Virtual Private Database `DBMS_RLS.ADD_POLICY/DROP_POLICY` (EE, no extra option) | Supported | Supported | Same API on both; DROP_POLICY reverses ADD_POLICY. |
| Database Vault (`DVSYS`, `CONFIGURE_DV`, realms/command rules) | Supported (DV option) | Supported (DV option); 23ai operational refinements | Enabling DV restructures the privilege model and needs a DV owner/account-manager; structural. |
| Audit Vault & Database Firewall (AVDF) | Separate appliance + agents | Newer AVDF release supports 23ai targets | Multi-host appliance + agent deployment; entirely operator-driven; defer to AVDF docs/runbook. |

## CVE / Critical Patch Update

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBA_REGISTRY_SQLPATCH`, `DBA_REGISTRY`, `PRODUCT_COMPONENT_VERSION` | Present | Present | Same `patch_level_report.sql`; no branch. |
| `opatch lsinventory`, `datapatch -verbose` | Supported | Supported | Assess uses `opatch lsinventory` (read-only); apply (`opatch apply` + `datapatch`) is host-level + structural -> T3 runbook `#cve-patch`. |
| Release Update (RU) / Release Update Revision (RUR) model | Quarterly RUs | Same RU model | Operator compares applied RU vs latest Oracle CPU advisory; the skill only reports. |

## Deprecations / desupport relevant to security (19c -> 23ai)

- **Traditional auditing is deprecated and off-by-default in 23ai** — standardise on
  Unified Auditing. This skill reads Unified first and treats legacy as best-effort.
- **non-CDB desupported in 23ai** — all work targets the container `dba_ai_conn` selects.
- **Weak network crypto (DES/3DES/MD5/RC4) and weak password verifiers (10G) removed in
  23ai** — runbooks specify AES256 + SHA-2 and gradual password rollover.
- **`sqlnet.ora ENCRYPTION_WALLET_LOCATION` for TDE is legacy** — prefer `WALLET_ROOT` +
  `TDE_CONFIGURATION` (recommended on 19c, standard on 23ai).
- No deprecated `V$` / `DBA_*` views or removed parameters from the 19c->23ai jump are
  relied on by this skill's self-executing scripts; all queries target objects present
  in both. Any future per-version branch is added to the relevant wrapper and noted here.

## General

- All `V$` / `DBA_*` / audit / redaction / encryption views and `FETCH FIRST n ROWS
  ONLY` row-limiting used here are present and behave identically on both releases.
- Advanced Security Option (TDE beyond basic, Data Redaction) and the Database Vault
  option carry the same licensing rule on both releases; the self-executing scripts use
  only license-neutral reporting/configuration. License-bearing build-out is runbook-only.
