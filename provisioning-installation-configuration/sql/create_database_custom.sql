-- TIER: T2 | REVERSIBLE | manual CREATE DATABASE (multitenant CDB) bootstrap template
-- Run AS SYSDBA on the freshly-started (NOMOUNT) target instance by the wrapper
-- create_database_custom.sh/.ps1 (mechanism: script). This CANNOT run through the
-- SQLcl MCP / dba_ai_conn: the database does not exist yet, so there is no
-- dba_ai_conn to connect to. The wrapper starts the instance NOMOUNT from a pfile
-- and connects with SYSDBA via OS authentication ("/ as sysdba") — never plaintext
-- credentials. SYS/SYSTEM passwords are resolved from the Oracle Wallet by the
-- wrapper and injected as &SYS_PWD / &SYSTEM_PWD DEFINEs at runtime (never stored
-- in this file, argv, or env).
--
-- Caller DEFINEs before running (wrapper substitutes validated values):
--   DEFINE DB_NAME      = <db_name>                 -- e.g. ORCL   (== DB_NAME init param)
--   DEFINE SYS_PWD      = <wallet-resolved>         -- injected from wallet at runtime only
--   DEFINE SYSTEM_PWD   = <wallet-resolved>         -- injected from wallet at runtime only
--   DEFINE DATA_DEST    = <datafile dir or +DG>     -- e.g. /u02/oradata  or  +DATA
--   DEFINE REDO_DEST    = <redo dir or +DG>         -- e.g. /u03/oradata  or  +RECO
--   DEFINE CHARSET      = <db character set>        -- e.g. AL32UTF8
--   DEFINE NCHARSET     = <national char set>       -- e.g. AL16UTF16
--
-- This template creates a MULTITENANT (CDB) database with PDB$SEED, because 23ai is
-- CDB-only and 19c is CDB-by-default. After CREATE DATABASE the wrapper runs the
-- standard catalog/catproc/pupbld scripts (see create_database_custom.sh). This
-- file is intentionally the CREATE DATABASE statement + minimal redo/undo only;
-- the wrapper orchestrates catalog build + verification.
--
-- Reversible: a newly-created DB can be removed (shutdown abort + drop database /
-- remove files) — but DROP DATABASE is DESTRUCTIVE (T3) and lives in
-- runbooks.md#drop-database, never automated here.
-- Identical CREATE DATABASE syntax on 19c and 23ai (ENABLE PLUGGABLE DATABASE is
-- mandatory; 23ai rejects non-CDB). See version-notes.md.

WHENEVER SQLERROR EXIT SQL.SQLCODE
SET ECHO ON

CREATE DATABASE "&DB_NAME"
  USER SYS IDENTIFIED BY "&SYS_PWD"
  USER SYSTEM IDENTIFIED BY "&SYSTEM_PWD"
  LOGFILE GROUP 1 ('&REDO_DEST/redo01.log') SIZE 512M BLOCKSIZE 512,
          GROUP 2 ('&REDO_DEST/redo02.log') SIZE 512M BLOCKSIZE 512,
          GROUP 3 ('&REDO_DEST/redo03.log') SIZE 512M BLOCKSIZE 512
  MAXLOGFILES 16
  MAXLOGMEMBERS 3
  MAXDATAFILES 1024
  CHARACTER SET &CHARSET
  NATIONAL CHARACTER SET &NCHARSET
  EXTENT MANAGEMENT LOCAL
  DATAFILE '&DATA_DEST/system01.dbf' SIZE 1024M REUSE
     AUTOEXTEND ON NEXT 64M MAXSIZE UNLIMITED
  SYSAUX DATAFILE '&DATA_DEST/sysaux01.dbf' SIZE 1024M REUSE
     AUTOEXTEND ON NEXT 64M MAXSIZE UNLIMITED
  DEFAULT TABLESPACE users
     DATAFILE '&DATA_DEST/users01.dbf' SIZE 256M REUSE
     AUTOEXTEND ON NEXT 16M MAXSIZE UNLIMITED
  DEFAULT TEMPORARY TABLESPACE temp
     TEMPFILE '&DATA_DEST/temp01.dbf' SIZE 512M REUSE
     AUTOEXTEND ON NEXT 64M MAXSIZE UNLIMITED
  UNDO TABLESPACE undotbs1
     DATAFILE '&DATA_DEST/undotbs01.dbf' SIZE 1024M REUSE
     AUTOEXTEND ON NEXT 64M MAXSIZE UNLIMITED
  ENABLE PLUGGABLE DATABASE
     SEED FILE_NAME_CONVERT = ('&DATA_DEST', '&DATA_DEST/pdbseed')
  LOCAL UNDO ON;

-- After this statement the wrapper runs (as the oracle/grid owner, NOT here):
--   @?/rdbms/admin/catalog.sql
--   @?/rdbms/admin/catproc.sql
--   @?/rdbms/admin/catcon.pl ... (for the multitenant catalog build)
--   @?/sqlplus/admin/pupbld.sql  (as SYSTEM)
-- The wrapper then creates an spfile and restarts; verification uses cdb_verify.sql.

PROMPT === CREATE DATABASE statement issued; run catalog scripts next (see wrapper) ===
