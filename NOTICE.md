# NOTICE — Third-Party Attribution

This SUPER skill library is a **Larger Work** that combines original automation with vendored
third-party content.

## Vendored: Oracle Skills (`knowledge/`)

The entire `knowledge/` subtree is vendored, largely verbatim, from Oracle's official skills
repository:

- **Source:** https://github.com/oracle/skills (the `db/` domain)
- **Copyright:** Copyright (c) 2025 Oracle and/or its affiliates.
- **License:** The Universal Permissive License (UPL), Version 1.0 — full text in
  `knowledge/UPL-LICENSE.txt`.

Per the UPL, this notice and the license text are retained. Oracle's content is used here for
agent guidance (knowledge layer); any local edits are derivative works permitted under the UPL.
Oracle does not endorse this Larger Work.

## Original: action layer + glue

Everything outside `knowledge/` — the 24 executable DBA domain skills, the `_common/` harness,
`bootstrap/`, `references/INTEGRATION-PLAYBOOK.md`, `references/KNOWLEDGE-MAP.md`, the master
`SKILL.md`, `MANIFEST.md`, and `INSTALL.md` — is original to this project and may be relicensed
by its owner. It builds on, but does not modify, Oracle's distributed binaries (SQLcl, RMAN, etc.).

## Trademarks

Oracle, Oracle Database, SQLcl, RMAN, Data Guard, GoldenGate, Exadata, Autonomous Database, and
related marks are trademarks or registered trademarks of Oracle and/or its affiliates. Used here
for identification only.
