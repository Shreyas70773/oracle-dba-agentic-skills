# User, Role & Access Management - version notes (19c vs 23ai)

Scope: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)** Enterprise
Edition that matter to this skill — user/account lifecycle, schemas, roles, system/object
privilege grants, profiles & password policy, periodic access review, and the Tier-3
directory-integration runbooks (proxy auth, CMU, EUS) and drop-user / privileged-grant.
All SQL/DDL in this skill is written to run on BOTH releases; where behaviour differs the
wrapper branches or the operator follows the per-version note. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **Core DDL is version-neutral.** `CREATE/ALTER/DROP USER`, `CREATE/DROP ROLE`,
  `GRANT/REVOKE` (system/object/role, `WITH ADMIN`/`GRANT OPTION`), `CREATE/ALTER PROFILE`,
  `ALTER USER ... ACCOUNT LOCK/UNLOCK | PASSWORD EXPIRE`, and `ALTER USER ... GRANT/REVOKE
  CONNECT THROUGH` all run **unchanged** on 19c and 23ai. No branching in the scripts.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; all work targets
  whatever container `dba_ai_conn` selects (CDB root or a PDB). Proxy relationships and
  local users are **container-local**; set `CON_NAME`/`ALTER SESSION SET CONTAINER` first.
- **23ai default-account hardening.** 23ai ships stricter default password/profile
  behaviour and more secure defaults; this skill keeps **wallet/external/global** auth
  (no plaintext) and a custom verify function that does not depend on release-specific
  built-ins, so it is portable.
- **23ai adds capabilities this skill does NOT depend on** (schema-level privileges,
  schema-only / NO AUTHENTICATION accounts, developer roles, gradual password rollover).
  They are noted below as optional; the portable forms are used so both releases work.
- **CMU is the strategic centralised-user model; EUS remains supported.** New builds
  prefer CMU (§2 of runbooks); existing OID/OUD estates keep EUS (§3).

## Users & accounts

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE USER ... IDENTIFIED EXTERNALLY / GLOBALLY AS '<name>'` | Supported | Supported | `create_user.sql` / `create_schema.sql` use the portable wallet/external/global clause; never a plaintext password. |
| Schema-only (no-auth) accounts `IDENTIFIED NO AUTHENTICATION` | 18c+/19c supported | Supported | Optional; this skill uses `IDENTIFIED EXTERNALLY` for portability across both. |
| `ACCOUNT LOCK/UNLOCK`, `PASSWORD EXPIRE` | Supported | Supported | `lock_unlock_account.sql`, `reset_password.sql`, `expired_account_remediate.sql` identical. |
| `ORACLE_MAINTAINED` column (protect system accounts) | 12c+ present | Present | Guard refuses SYS/SYSTEM/SYSAUX/DBSNMP/XS$NULL and `ORACLE_MAINTAINED='Y'`. |
| `DBA_USERS.LAST_LOGIN` (dormancy review) | 12c+ present | Present | `access_review.sql` uses it; on Data Guard it is primary-side — run reviews on the PRIMARY. |
| `DBA_USERS_WITH_DEFPWD` (default-password accounts) | Present | Present | Surfaced as a critical recertification finding. |
| Gradual password rollover (`PASSWORD_ROLLOVER_TIME`) | 19c (from 19.12 RU) | Supported (broader) | Not required by the skill; available where patched. Note in a runbook if used for app cutovers. |
| Account status strings (`OPEN`, `LOCKED`, `EXPIRED`, `EXPIRED & LOCKED`, `LOCKED(TIMED)`) | Same wording | Same wording | Idempotency/postcheck regexes (`%LOCKED%`, `EXPIRED`) work on both. |

## Roles & privileges

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE ROLE`, `GRANT role/sys/obj`, `WITH ADMIN OPTION`, `WITH GRANT OPTION` | Supported | Supported | `create_role.sql`, `grant_privilege.sql`, `revoke_privilege.sql`, `grant_access.sql` identical. |
| `DBA_SYS_PRIVS` / `DBA_ROLE_PRIVS` / `DBA_TAB_PRIVS` (idempotency + review) | Present | Present | Same existence checks make grants idempotent; same review queries. |
| `COMMON` column on privilege views (CDB common vs local grants) | Present (12c+) | Present | `privilege_review.sql` surfaces it; this skill grants LOCAL by default. |
| Schema-level privileges (`GRANT SELECT ANY TABLE ON SCHEMA <s> ...`) | Not present | **New in 23ai** | Out of scope for the portable scripts; if requested, use a runbook. Reduces need for broad ANY privileges on 23ai. |
| `READ` / `SELECT` object privilege distinction | Supported | Supported | Either may be requested via `grant_privilege.sh --kind obj`. |
| High-risk blocklist (DBA/ALL PRIVILEGES/GRANT ANY*/SYS*/BECOME USER/ALTER SYSTEM/...) | Applies | Applies (plus `PDB_DBA`) | `grant_access.sql` / `create_role.sql` refuse these on both; routed to `#privileged-grant`. |
| Administrative privileges (`SYSDBA/SYSOPER/SYSBACKUP/SYSDG/SYSKM`) via password file | Supported | Supported (+`SYSRAC`) | Granted via password file, NOT plain GRANT; `#privileged-grant` covers it; `V$PWFILE_USERS` on both. |

## Profiles & password policy

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE/ALTER PROFILE ... LIMIT` (FAILED_LOGIN_ATTEMPTS, PASSWORD_LIFE_TIME, REUSE_*, LOCK_TIME, GRACE_TIME, SESSIONS_PER_USER) | Supported | Supported | `profile_apply.sql` sets each only if it differs (idempotent). |
| `INACTIVE_ACCOUNT_TIME` resource | 12.1+ present | Present | Settable via `--inactive-account-time`; left untouched if not supplied. |
| `PASSWORD_VERIFY_FUNCTION` on a profile | Supported | Supported | Attached via `profile_manage.sh --password-verify-func`. |
| Bundled verify functions (`ORA12C_*`, `ORA12C_STRONG_*`) | Present | Present (plus hardened defaults) | This skill installs its OWN portable function (`password_verify_function.sql`) that uses only generic SQL/PLSQL, so it compiles identically on both and does not rely on a release-specific built-in. |
| 23ai default profile / password hardening | n/a | Stricter defaults | The custom verify function enforces length + char classes + history regardless of release defaults; choose built-in vs custom per site policy. |
| `DBA_PROFILES` (`resource_type='PASSWORD'`) for list/postcheck | Present | Present | `profile_list.sql` identical. |

## Directory integration (Tier-3 runbooks)

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| Proxy auth `ALTER USER ... GRANT/REVOKE CONNECT THROUGH [WITH ROLE \| WITH NO ROLES \| AUTHENTICATED USING PASSWORD]` | Supported | Supported | Identical syntax; container-local. `PROXY_USERS` / `DBA_PROXIES` views present on both. |
| `SYS_CONTEXT('USERENV','PROXY_USER' / 'SESSION_USER')` (verify identity split) | Supported | Supported | Same verification query. |
| Centrally Managed Users (CMU) with Active Directory | Supported (18c+; broadly used) | Supported (recommended; broader AD topologies, tighter defaults) | `IDENTIFIED GLOBALLY AS '<DN>'`, `LDAP_DIRECTORY_ACCESS`, `ldap.ora`/wallet identical in shape; confirm group-mapping object names per release. New deployments prefer CMU. |
| Enterprise User Security (EUS) with OID/OUD | Supported | **Supported but legacy** — Oracle steers new builds to CMU | EUS DDL (`IDENTIFIED GLOBALLY`, `CREATE ROLE ... IDENTIFIED GLOBALLY`) unchanged; keep for existing OID/OUD estates. |
| `LDAP_DIRECTORY_ACCESS` (`NONE`/`PASSWORD`/`SSL`) | Present | Present | Read-only review checks it; runbook sets it `AS SYSDBA`. |
| `authentication_type='GLOBAL'` on `DBA_USERS`/`DBA_ROLES` (verify mappings) | Present | Present | Same review/verify queries (`centrally_managed_users_review.sql`, `enterprise_user_security_review.sql`). |
| Host-local files (`sqlnet.ora`, `ldap.ora`, directory/CMU wallet) | Not redo-shipped | Not redo-shipped | On Data Guard, replicate to **every** primary/standby host by hand on BOTH releases. |

## Multitenant & Data Guard notes (both releases)

- **Container scope**: users, roles, profiles, proxy relationships, and grants are
  evaluated in the connected container. Set the PDB (`ALTER SESSION SET CONTAINER=<PDB>`)
  before acting; 23ai is CDB-only so there is always a CDB root + PDBs.
- **Common vs local**: `C##`-prefixed common users/roles live at the CDB root and apply to
  all PDBs; this skill creates **LOCAL** users/roles by default (no `C##`/`CONTAINER=ALL`).
- **Redo replication**: all user/role/profile DDL and GRANT/REVOKE are redo-logged and
  reach physical standbys automatically — run on the **PRIMARY** only. Password-file
  changes (SYS* grants) replicate via the password file, not redo.

## Deprecations / desupport relevant to this skill (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** No script assumes non-CDB.
- **EUS is legacy** (still supported); prefer **CMU** for new centralised-user builds.
- No deprecated `V$`/`DBA_*`/`PROXY_USERS`/`DBA_PROXIES` views or removed columns used by
  this skill from the 19c->23ai jump; all queries target objects present in both.

## General

- All `V$`/`DBA_*` objects and the `REGEXP_LIKE` / `NVL` / `TO_CHAR` constructs used here
  are present and behave identically on both releases.
- Secrets (passwords, directory binds, wallet passwords) are wallet/keystore-resident on
  BOTH releases; this skill never writes plaintext. License-sensitive features are avoided.
- Any future per-version branch should be added to the relevant wrapper/SQL and noted here,
  per `_common/references/conventions.md` section 11.
