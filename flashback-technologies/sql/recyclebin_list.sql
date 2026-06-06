-- recyclebin_list.sql
-- TIER: T1 | OBSERVE | list dropped objects available for Flashback Drop (read-only)
-- Run via: connect_db flashback fb-drop-list "@sql/recyclebin_list.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. No DML/DDL.
--
-- Shows what is recoverable WITHOUT a restore: objects sitting in the recyclebin after a
-- DROP TABLE (recyclebin must be ON, which is the default). Each row is a candidate for
-- FLASHBACK TABLE ... TO BEFORE DROP. Optional filter by original name via FB_TABLE
-- (DEFINE FB_TABLE = ALL to list everything).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT FAILURE

DEFINE FB_TABLE = "&FB_TABLE"

PROMPT === Recyclebin status (must be ON for Flashback Drop) ===
COLUMN parameter FORMAT A20
COLUMN value     FORMAT A20
SELECT 'recyclebin' AS parameter, value
FROM   v$parameter
WHERE  name = 'recyclebin';

PROMPT
PROMPT === Recyclebin contents (DBA_RECYCLEBIN) — newest droptime last to flashback first ===
COLUMN owner          FORMAT A18
COLUMN original_name  FORMAT A30
COLUMN object_name    FORMAT A32 HEADING 'RECYCLE_OBJECT'
COLUMN type           FORMAT A12
COLUMN droptime       FORMAT A20
COLUMN can_undrop     FORMAT A3  HEADING 'UND'
SELECT owner,
       original_name,
       object_name,
       type,
       droptime,
       can_undrop
FROM   dba_recyclebin
WHERE  type = 'TABLE'
  AND  ('&FB_TABLE' = 'ALL' OR UPPER(original_name) = UPPER('&FB_TABLE'))
ORDER  BY droptime;

PROMPT
PROMPT === Machine-parseable count ===
SET HEADING OFF
SELECT 'KEYVAL recyclebin_table_count=' || TO_CHAR(COUNT(*))
FROM   dba_recyclebin
WHERE  type = 'TABLE'
  AND  ('&FB_TABLE' = 'ALL' OR UPPER(original_name) = UPPER('&FB_TABLE'));
SET HEADING ON

PROMPT === recyclebin_list.sql complete ===
