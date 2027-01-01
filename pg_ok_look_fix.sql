-- ============================================================================
-- pg_ok_look_fix.sql - a read-only health check for a PostgreSQL database
--
-- Run:   psql -X -f pg_ok_look_fix.sql "<connection>" > result.txt
--        (e.g. "<connection>" = "postgresql://user@host:5432/dbname")
--
-- What it does: SELECT only, inside BEGIN TRANSACTION READ ONLY with a short
-- statement_timeout and lock_timeout. No extensions, no superuser, no writes.
-- It never selects data from user tables. It never prints password hashes or
-- client IP addresses. Query text of other sessions is only printed if you
-- pass -v show_queries=1.
--
-- Roles: works as a plain role; for full visibility grant pg_monitor:
--        GRANT pg_monitor TO my_user;
--        Without it, checks that need other sessions' details say so clearly.
--
-- Tested on PostgreSQL 12 to 19 (see README). Version-dependent catalogs are handled with
-- \if branches derived from server_version_num.
--
-- Optional psql variables (defaults shown; override on the command line):
--   -v show_queries=1              add query text of flagged long/idle sessions
--   -v active_tx_minutes=30        active transaction/query age -> LOOK
--   -v idle_tx_minutes=5           idle-in-transaction age -> LOOK
--   -v idle_tx_fix_minutes=60      idle-in-transaction age -> FIX
--   -v prepared_tx_minutes=60      prepared transaction age -> LOOK
--   -v prepared_tx_fix_minutes=1440 prepared transaction age -> FIX (24 h)
--   -v slot_warn_mb=512            inactive slot retaining WAL -> LOOK
--   -v slot_fix_mb=5120            inactive slot retaining WAL -> FIX
--   -v unused_index_mb=50          index size considered "large" for unused
--   -v fk_index_min_mb=10          child table size considered "big" for FK
--   -v autovac_dead_min=10000      dead rows considered a backlog
--   -v temp_file_mb=100            temp file bytes -> LOOK
--   -v large_db_gb=4               database size where default shared_buffers
--                                  of 128 MB looks too small
--
-- Version information source used for check 01:
--   https://www.postgresql.org/support/versioning/ (checked 2026-12-23)
-- ============================================================================

\set QUIET 1
\pset format unaligned
\pset tuples_only on
\pset pager off
\set ON_ERROR_ROLLBACK on

-- Default thresholds; each has a reason and a documentation link next to the
-- check that uses it below.
\if :{?show_queries}
\else
\set show_queries 0
\endif
\if :show_queries
\set qon true
\else
\set qon false
\endif

\if :{?active_tx_minutes}
\else
\set active_tx_minutes 30
\endif
\if :{?idle_tx_minutes}
\else
\set idle_tx_minutes 5
\endif
\if :{?idle_tx_fix_minutes}
\else
\set idle_tx_fix_minutes 60
\endif
\if :{?prepared_tx_minutes}
\else
\set prepared_tx_minutes 60
\endif
\if :{?prepared_tx_fix_minutes}
\else
\set prepared_tx_fix_minutes 1440
\endif
\if :{?slot_warn_mb}
\else
\set slot_warn_mb 512
\endif
\if :{?slot_fix_mb}
\else
\set slot_fix_mb 5120
\endif
\if :{?unused_index_mb}
\else
\set unused_index_mb 50
\endif
\if :{?fk_index_min_mb}
\else
\set fk_index_min_mb 10
\endif
\if :{?autovac_dead_min}
\else
\set autovac_dead_min 10000
\endif
\if :{?temp_file_mb}
\else
\set temp_file_mb 100
\endif
\if :{?large_db_gb}
\else
\set large_db_gb 4
\endif

BEGIN TRANSACTION READ ONLY;
SET LOCAL statement_timeout = '10s';
SET LOCAL lock_timeout = '2s';
-- names in this file only ever mean PostgreSQL's own functions and operators,
-- never something with the same name that somebody created in this database
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL standard_conforming_strings = on;

-- Capabilities and server version (no superuser needed, no catalog table read,
-- so a lock on a catalog view cannot break the whole run).
SELECT 'its statistics began (date not recorded, server started '
         || to_char(pg_postmaster_start_time(), 'YYYY-MM-DD') || ')' AS no_reset,
       CASE WHEN current_setting('is_superuser') = 'on'
              OR pg_has_role(current_user, 'pg_monitor', 'USAGE')
              OR pg_has_role(current_user, 'pg_read_all_stats', 'USAGE')
            THEN 'true' ELSE 'false' END AS can_see_all,
       CASE WHEN current_setting('is_superuser') = 'on' THEN 'true' ELSE 'false' END AS is_super,
       current_setting('server_version_num')::int AS sv,
       CASE WHEN current_setting('server_version_num')::int >= 170000 THEN 'true' ELSE 'false' END AS sv_ge17,
       CASE WHEN current_setting('server_version_num')::int >= 160000 THEN 'true' ELSE 'false' END AS sv_ge16,
       CASE WHEN current_setting('server_version_num')::int >= 150000 THEN 'true' ELSE 'false' END AS sv_ge15,
       CASE WHEN current_setting('server_version_num')::int >= 140000 THEN 'true' ELSE 'false' END AS sv_ge14,
       CASE WHEN current_setting('server_version_num')::int >= 180000 THEN 'true' ELSE 'false' END AS sv_ge18
\gset

-- A limit that is empty, negative or not a number would give wrong lines: stop here.
SELECT string_agg(format('%s=%s', name, val), ', ') AS bad_options FROM (VALUES
  ('active_tx_minutes', :'active_tx_minutes'),
  ('idle_tx_minutes', :'idle_tx_minutes'),
  ('idle_tx_fix_minutes', :'idle_tx_fix_minutes'),
  ('prepared_tx_minutes', :'prepared_tx_minutes'),
  ('prepared_tx_fix_minutes', :'prepared_tx_fix_minutes'),
  ('slot_warn_mb', :'slot_warn_mb'),
  ('slot_fix_mb', :'slot_fix_mb'),
  ('unused_index_mb', :'unused_index_mb'),
  ('fk_index_min_mb', :'fk_index_min_mb'),
  ('autovac_dead_min', :'autovac_dead_min'),
  ('temp_file_mb', :'temp_file_mb'),
  ('large_db_gb', :'large_db_gb')
) o(name, val) WHERE val !~ CASE WHEN name IN ('prepared_tx_minutes', 'prepared_tx_fix_minutes', 'large_db_gb')
                              THEN '^[0-9]{1,9}([.][0-9]+)?$' ELSE '^[0-9]{1,9}$' END
\gset
\if :{?bad_options}
\echo 'Stopped: an option needs a whole number from 0 to 999999999. You gave' :bad_options
\quit
\endif

-- ============================================================================
-- HEADER
-- ============================================================================
SELECT string_agg(line, E'\n' ORDER BY ord) FROM (VALUES
 (1,  '==============================================================================='),
 (2,  ' PostgreSQL check: OK, LOOK, FIX - read-only, safe to run during normal operation'),
 (3,  format(' database: %s    role: %s    server: PostgreSQL %s    mode: %s',
             regexp_replace(current_database(), '[[:cntrl:]]', ' ', 'g'),
             regexp_replace(current_user, '[[:cntrl:]]', ' ', 'g'), current_setting('server_version'),
             CASE WHEN pg_is_in_recovery() THEN 'standby (in recovery)' ELSE 'primary' END)),
 (4,  format(' run at: %s    release list used: postgresql.org/support/versioning, checked 2026-12-23',
             to_char(now(), 'YYYY-MM-DD HH24:MI TZ'))),
 (5,  CASE WHEN :'can_see_all'::boolean
           THEN ' visibility: full (superuser, pg_monitor or pg_read_all_stats)'
                || CASE WHEN NOT :'is_super'::boolean
                        THEN '; planner statistics and sequence values are visible only for objects this role has privileges on'
                        ELSE '' END
           ELSE format(' visibility: limited - role %s does not have the rights of pg_monitor: other sessions'' state and query text are hidden, and some table/sequence statistics may need table privileges. Checks that could not see something say so.', current_user)
      END),
 (6,  '===============================================================================')
) v(ord, line);
SELECT format(' warning: %s name(s) here contain a line break or another control character, so a line below can be a piece of such a name.', count(*))
FROM (SELECT relname::text AS name FROM pg_class
      UNION ALL SELECT nspname::text FROM pg_namespace
      UNION ALL SELECT conname::text FROM pg_constraint
      UNION ALL SELECT attname::text FROM pg_attribute
      UNION ALL SELECT datname::text FROM pg_database
      UNION ALL SELECT rolname::text FROM pg_roles) x
WHERE name ~ '[[:cntrl:]]' HAVING count(*) > 0;

\echo
\echo SUMMARY  (OK = fine, LOOK = worth checking, FIX = should be fixed)
\echo

-- ----------------------------------------------------------------------------
-- 01 VERSION AND END OF SUPPORT
-- List copied from https://www.postgresql.org/support/versioning/ on 2026-12-23.
-- A major version gets 5 years of support; after that no security fixes.
-- Latest minor: running an older minor is LOOK because minor releases fix
-- security and data-corruption bugs (versioning policy link above).
-- ----------------------------------------------------------------------------
WITH vl(major, latest_minor, eol) AS (VALUES
  (19, 0,  DATE '2031-11-19'),
  (18, 7,  DATE '2030-11-14'),
  (17, 12, DATE '2029-11-08'),
  (16, 16, DATE '2028-11-09'),
  (15, 20, DATE '2027-11-11'),
  (14, 25, DATE '2026-11-12'),
  (13, 23, DATE '2025-11-13'),
  (12, 22, DATE '2024-11-21'),
  (11, 22, DATE '2023-11-09')
), me AS (
  SELECT :sv AS sv, :sv / 10000 AS major, :sv % 10000 AS minor
)
SELECT format('[%-4s] %-18s %s', x.st, 'Version', x.msg) FROM (
  SELECT CASE
           WHEN vl.major IS NULL THEN 'LOOK'
           WHEN vl.eol < CURRENT_DATE THEN 'FIX'
           WHEN me.minor <> vl.latest_minor THEN 'LOOK'
           ELSE 'OK'
         END AS st,
         CASE
           WHEN vl.major IS NULL THEN
             format('PostgreSQL %s.%s is not in the version list used by this script (checked 2026-12-23); update the script or check postgresql.org/support/versioning.',
                    me.major, me.minor)
           WHEN vl.eol < CURRENT_DATE THEN
             format('PostgreSQL %s.%s reached end of support on %s and no longer gets security fixes from the PostgreSQL project; plan an upgrade (newest release is %s.%s).',
                    me.major, me.minor, to_char(vl.eol, 'YYYY-MM-DD'),
                    (SELECT max(major) FROM vl), (SELECT latest_minor FROM vl WHERE major = (SELECT max(major) FROM vl)))
           WHEN me.minor < vl.latest_minor THEN
             format('PostgreSQL %s.%s is supported until %s, but %s.%s is the newest update for %s (list checked 2026-12-23).',
                    me.major, me.minor, to_char(vl.eol, 'YYYY-MM-DD'), vl.major, vl.latest_minor, vl.major)
           WHEN me.minor > vl.latest_minor THEN
             format('PostgreSQL %s.%s is newer than the version list used here (checked 2026-12-23); update the script.',
                    me.major, me.minor)
           ELSE
             format('PostgreSQL %s.%s is supported until %s and is the newest update for this version (list checked 2026-12-23).',
                    me.major, me.minor, to_char(vl.eol, 'YYYY-MM-DD'))
         END AS msg
  FROM me LEFT JOIN vl ON vl.major = me.major
) x;

\if :ERROR
\echo '[LOOK] Version            Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 02 TRANSACTION ID AND MULTIXACT AGE (wraparound)
-- At 100% of autovacuum_freeze_max_age (and the multixact equivalent)
-- autovacuum starts a forced vacuum, so passing it is normal on a busy or a
-- quiet server. LOOK at 150%: that vacuum is late or blocked. FIX at 1.6
-- billion, the default vacuum_failsafe_age, or at 1 billion when that is twice
-- the trigger, well before the ~2.1 billion where the server stops accepting
-- writes. 150% and 1 billion are judgement calls. Templates count for the same
-- limit, so they are included. The documentation says not to use VACUUM FREEZE
-- in an emergency, because it does more work than needed.
-- https://www.postgresql.org/docs/current/routine-vacuuming.html#VACUUM-FOR-WRAPAROUND
-- https://www.postgresql.org/docs/current/runtime-config-vacuum.html
-- ----------------------------------------------------------------------------
WITH d AS (
  SELECT datname,
         age(datfrozenxid)::numeric AS xid_age,
         mxid_age(datminmxid)::numeric AS mx_age,
         current_setting('autovacuum_freeze_max_age')::numeric AS xid_max,
         current_setting('autovacuum_multixact_freeze_max_age')::numeric AS mx_max
  FROM pg_database
), r AS (
  SELECT d.*,
         round(100.0 * xid_age / NULLIF(xid_max, 0), 1) AS xid_pct,
         round(100.0 * mx_age / NULLIF(mx_max, 0), 1) AS mx_pct,
         GREATEST(xid_age / NULLIF(xid_max, 0), mx_age / NULLIF(mx_max, 0)) AS ratio,
         (xid_age >= 1600000000 OR mx_age >= 1600000000
          OR (xid_age >= 1000000000 AND xid_age >= 2 * xid_max)
          OR (mx_age >= 1000000000 AND mx_age >= 2 * mx_max)) AS failsafe,
         -- past 1 billion the larger age is the danger, whatever its trigger is
         CASE WHEN greatest(xid_age, mx_age) >= 1000000000 THEN xid_age >= mx_age
              ELSE coalesce(xid_age / NULLIF(xid_max, 0), 0) >= coalesce(mx_age / NULLIF(mx_max, 0), 0) END AS by_xid
  FROM d
), w AS (
  SELECT r.*,
         CASE WHEN failsafe THEN 'FIX'
              WHEN ratio >= 1.5 THEN 'LOOK'
              ELSE 'OK' END AS st,
         CASE WHEN by_xid
              THEN 'transaction' ELSE 'multixact' END AS metric,
         CASE WHEN by_xid
              THEN xid_pct ELSE mx_pct END AS pct,
         CASE WHEN by_xid
              THEN xid_age ELSE mx_age END AS age,
         CASE WHEN by_xid
              THEN xid_max ELSE mx_max END AS maxval
  FROM r
  ORDER BY CASE WHEN failsafe THEN 2 WHEN ratio >= 1.5 THEN 1 ELSE 0 END DESC,
           ratio DESC
  LIMIT 1
)
SELECT format('[%-4s] %-18s %s', w.st, 'Transaction IDs',
  CASE w.st
    WHEN 'OK' THEN format('Transaction and multixact IDs are being frozen well before the wraparound limit (oldest database: %s, %s age %s of %s).',
                          w.datname, w.metric, w.age, w.maxval)
    WHEN 'LOOK' THEN format('Old %s IDs in database %s are at %s%% of the freeze trigger (%s of %s); autovacuum starts a forced vacuum at 100%%, so it is late or blocked. Look for long or prepared transactions and old replication slots.',
                            w.metric, w.datname, w.pct, w.age, w.maxval)
    ELSE format('Old %s IDs in database %s are at %s%% of the freeze trigger (%s of %s); end long or prepared transactions and drop dead replication slots, then run a plain VACUUM on that database (autovacuum has to do it where you cannot connect, such as template0) before the server refuses writes at about 2.1 billion.',
                w.metric, w.datname, w.pct, w.age, w.maxval)
  END)
FROM w;

\if :ERROR
\echo '[LOOK] Transaction IDs    Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 03 TABLES AUTOVACUUM IS BEHIND ON
-- Thresholds: at least 10,000 dead rows, more than 20% of the table dead, and
-- no autovacuum for a day, or never. Autovacuum vacuums when dead rows exceed
-- autovacuum_vacuum_threshold (default 50) + autovacuum_vacuum_scale_factor
-- (default 0.2) * rows, and checks every autovacuum_naptime (default 1 min),
-- so a table still over 20% dead after a day is genuinely behind or has
-- autovacuum disabled. "Never" can also be a table that was filled and emptied
-- a minute ago: PostgreSQL does not record when a table was made, so the line
-- says to run it again instead of staying silent. 10,000 keeps small tables
-- out of the report.
-- https://www.postgresql.org/docs/current/routine-vacuuming.html#AUTOVACUUM
-- ----------------------------------------------------------------------------
WITH t AS (
  SELECT n.nspname, c.relname, s.n_live_tup, s.n_dead_tup,
         s.last_autovacuum, s.autovacuum_count, c.reloptions,
         round(100.0 * s.n_dead_tup / NULLIF(s.n_live_tup + s.n_dead_tup, 0), 1) AS dead_pct
  FROM pg_stat_user_tables s
  JOIN pg_class c ON c.oid = s.relid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE s.n_dead_tup >= :'autovac_dead_min'::bigint
    AND s.n_dead_tup > 0.20 * (s.n_live_tup + s.n_dead_tup)
    AND (s.last_autovacuum IS NULL OR s.last_autovacuum < now() - interval '1 day')
    AND n.nspname NOT LIKE 'pg_temp%'
), agg AS (SELECT count(*) AS n FROM t), top AS (SELECT * FROM t ORDER BY n_dead_tup DESC LIMIT 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN agg.n > 0 OR pg_is_in_recovery() THEN 'LOOK' ELSE 'OK' END, 'Autovacuum',
  CASE WHEN pg_is_in_recovery() THEN 'Not judged on a standby (in recovery): dead rows are only counted on the primary. Run this check there.'
       WHEN agg.n = 0 THEN 'No table has a large backlog of dead rows waiting for autovacuum.'
       ELSE format('Table %s.%s has about %s dead rows (%s%% of the table) and autovacuum has %s%s; %scheck whether autovacuum is enabled and keeping up.',
                   top.nspname, top.relname, top.n_dead_tup, top.dead_pct,
                   CASE WHEN top.last_autovacuum IS NULL THEN 'never cleaned this table' ELSE 'not cleaned them up' END,
                   CASE WHEN agg.n > 1 THEN format(' (and %s more table(s))', agg.n - 1) ELSE '' END,
                   'if you just deleted or changed many rows, run this again in an hour, otherwise ')
  END)
FROM agg LEFT JOIN top ON true;

\if :ERROR
\echo '[LOOK] Autovacuum         Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 04 LONG OPEN TRANSACTIONS AND IDLE-IN-TRANSACTION SESSIONS
-- Thresholds: active > 30 min, idle in transaction > 5 min (LOOK), idle in
-- transaction > 60 min (FIX). An idle-in-transaction session holds its locks
-- and an old snapshot, which blocks cleanup; the documentation recommends
-- idle_in_transaction_session_timeout to reap them. 30 minutes for an active
-- transaction is a "worth a look" line, not an error: reports and batch jobs
-- can legitimately run that long. 5 and 60 minutes are judgement calls on how
-- long "idle inside a transaction" is plausible in an application.
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW
-- https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-IDLE-IN-TRANSACTION-SESSION-TIMEOUT
-- ----------------------------------------------------------------------------
WITH a AS (
  SELECT pid, usename, datname, state, xact_start, query,
         round((extract(epoch FROM now() - xact_start) / 60.0)::numeric, 1) AS age_min,
         CASE WHEN state LIKE 'idle in transaction%'
                   AND now() - xact_start > make_interval(mins => :'idle_tx_fix_minutes'::int)
              THEN 'FIX' ELSE 'LOOK' END AS st
  FROM pg_stat_activity
  WHERE pid <> pg_backend_pid()
    AND backend_type = 'client backend'
    AND xact_start IS NOT NULL
    AND (
      (state = 'active'
        AND now() - xact_start > make_interval(mins => :'active_tx_minutes'::int))
      OR
      (state IN ('idle in transaction', 'idle in transaction (aborted)')
        AND now() - xact_start > make_interval(mins => :'idle_tx_minutes'::int))
    )
), w AS (
  SELECT *, row_number() OVER (ORDER BY CASE st WHEN 'FIX' THEN 2 ELSE 1 END DESC, xact_start ASC) AS rn
  FROM a
), worst AS (SELECT * FROM w WHERE rn = 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN NOT :'can_see_all'::boolean THEN 'LOOK'
       WHEN EXISTS (SELECT 1 FROM a WHERE st = 'FIX') THEN 'FIX'
       WHEN EXISTS (SELECT 1 FROM a) THEN 'LOOK'
       ELSE 'OK' END,
  'Transactions',
  CASE WHEN NOT :'can_see_all'::boolean THEN
         format('Not checked: role %s could not see other sessions'' state or transaction start time (needs pg_monitor or pg_read_all_stats).', current_user)
       WHEN EXISTS (SELECT 1 FROM a) THEN
         format('Session %s (%s on %s) is %s and its transaction has been open for %s minutes; if it is not a backup or a job you expect, commit or close it so it stops holding locks and blocking cleanup.',
                worst.pid, worst.usename, worst.datname, worst.state, worst.age_min)
       ELSE
         format('No other session has been open longer than %s minutes (active) or idle inside a transaction longer than %s minutes.',
                :'active_tx_minutes', :'idle_tx_minutes')
  END)
FROM (SELECT 1) one LEFT JOIN worst ON true;

\if :ERROR
\echo '[LOOK] Transactions       Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 05 OLD PREPARED TRANSACTIONS
-- Thresholds: older than 60 min LOOK, older than 24 h FIX. A prepared
-- transaction holds its locks and snapshot until COMMIT PREPARED or ROLLBACK
-- PREPARED; PostgreSQL documentation notes prepared transactions are not
-- intended for general use and hold resources for as long as they exist.
-- 1 hour is already unusual; 24 hours is almost certainly an abandoned
-- two-phase commit. Both are judgement calls.
-- https://www.postgresql.org/docs/current/sql-prepare-transaction.html
-- ----------------------------------------------------------------------------
WITH p AS (
  SELECT transaction, prepared, owner, database,
         round((extract(epoch FROM now() - prepared) / 60.0)::numeric, 1) AS age_min
  FROM pg_prepared_xacts
), agg AS (
  SELECT count(*) AS n,
         count(*) FILTER (WHERE age_min >= :'prepared_tx_minutes'::numeric) AS nold,
         count(*) FILTER (WHERE age_min >= :'prepared_tx_fix_minutes'::numeric) AS nfix
  FROM p
), old AS (SELECT * FROM p ORDER BY prepared LIMIT 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN agg.nfix > 0 THEN 'FIX' WHEN agg.nold > 0 THEN 'LOOK' ELSE 'OK' END,
  'Prepared txns',
  CASE WHEN agg.n = 0 THEN 'There are no prepared transactions waiting to be committed or rolled back.'
       WHEN agg.nfix > 0 THEN format('Prepared transaction %s in database %s has been waiting %s minutes; it holds locks until committed or rolled back. Commit or roll it back, and check max_prepared_transactions.',
                                     old.transaction, old.database, old.age_min)
       WHEN agg.nold > 0 THEN format('Prepared transaction %s in database %s has been prepared for %s minutes; it holds locks and an old snapshot until committed or rolled back.',
                                     old.transaction, old.database, old.age_min)
       ELSE format('%s prepared transaction(s) exist; the oldest (%s in database %s) is %s minutes old, below the %s minute look threshold.',
                   agg.n, old.transaction, old.database, old.age_min, :'prepared_tx_minutes')
  END)
FROM agg LEFT JOIN old ON true;

\if :ERROR
\echo '[LOOK] Prepared txns      Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 06 REPLICATION SLOTS HOLDING BACK WAL
-- Thresholds: an inactive slot retaining 512 MB of WAL is LOOK, 5 GB is FIX.
-- A replication slot keeps every WAL segment from its restart_lsn until the
-- consumer reads it or the slot is dropped; if the consumer is gone, the
-- files are dead weight that can fill the disk. 512 MB is already noticeable
-- on a small disk; 5 GB can threaten one. Both are judgement calls for a
-- small server. A connected slot at 5 GB is LOOK: its consumer is not keeping
-- up. A slot that already lost its WAL (wal_status = lost) keeps nothing. Slots
-- synced from a primary to a standby (17+) are inactive there on purpose; after
-- a promotion the mark stays, and such a slot holds WAL like any other.
-- https://www.postgresql.org/docs/current/warm-standby.html#STREAMING-REPLICATION-SLOTS
-- https://www.postgresql.org/docs/current/logicaldecoding-explanation.html#LOGICALDECODING-REPLICATION-SLOTS
-- ----------------------------------------------------------------------------
WITH s AS (
  SELECT slot_name, slot_type, database, active, restart_lsn,
         CASE WHEN restart_lsn IS NOT NULL AND to_jsonb(r)->>'wal_status' IS DISTINCT FROM 'lost'
                   AND NOT (pg_is_in_recovery() AND to_jsonb(r)->>'synced' IS NOT DISTINCT FROM 'true')
              THEN pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery()
                                        THEN pg_last_wal_replay_lsn()
                                        ELSE pg_current_wal_lsn() END, restart_lsn) END AS retained_bytes
  FROM pg_replication_slots r
), c AS (
  SELECT s.*,
         retained_bytes / 1048576.0 AS retained_mb,
         CASE WHEN NOT active AND restart_lsn IS NOT NULL
                   AND retained_bytes >= :'slot_fix_mb'::bigint * 1048576 THEN 'FIX'
              WHEN NOT active AND retained_bytes >= :'slot_warn_mb'::bigint * 1048576 THEN 'LOOK'
              WHEN active AND retained_bytes >= :'slot_fix_mb'::bigint * 1048576 THEN 'LOOK'
              ELSE 'OK' END AS st
  FROM s
), w AS (
  SELECT * FROM c
  ORDER BY CASE st WHEN 'FIX' THEN 2 WHEN 'LOOK' THEN 1 ELSE 0 END DESC,
           retained_bytes DESC NULLS LAST
  LIMIT 1
)
SELECT format('[%-4s] %-18s %s', coalesce(w.st, 'OK'), 'Replication slots',
  CASE coalesce(w.st, 'OK')
    WHEN 'OK' THEN CASE WHEN EXISTS (SELECT 1 FROM pg_replication_slots)
                        THEN 'Replication slots exist, and none is holding back a large amount of WAL.'
                        ELSE 'No replication slots are defined on this server.' END
    WHEN 'LOOK' THEN format('Replication slot %s is %s and is keeping %s MB of WAL logs on disk; check whether %s.',
                            w.slot_name, CASE WHEN w.active THEN 'connected' ELSE 'not in use' END, round(w.retained_mb, 1),
                            CASE WHEN w.active THEN 'its consumer is keeping up' ELSE 'it is still needed' END)
    ELSE format('Replication slot %s is not in use and is keeping %s MB of WAL logs on disk; drop it if that replica or consumer is gone so the disk does not fill up.',
                w.slot_name, round(w.retained_mb, 1))
  END)
FROM (SELECT 1) dummy LEFT JOIN w ON true;

\if :ERROR
\echo '[LOOK] Replication slots  Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 07 WAL ARCHIVING
-- No numeric threshold: archiving is either configured or not; a failure is
-- any failed attempt with no later success (comparing last_failed_time with
-- last_archived_time, per pg_stat_archiver). If archive_mode is on but both
-- archive_command and archive_library are empty, WAL is never archived.
-- https://www.postgresql.org/docs/current/continuous-archiving.html
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ARCHIVER-VIEW
-- ----------------------------------------------------------------------------
WITH a AS (
  SELECT current_setting('archive_mode') AS archive_mode,
         CASE WHEN current_setting('archive_command') IN ('', '(disabled)') THEN 'no' ELSE 'yes' END AS has_cmd,
         CASE WHEN coalesce(current_setting('archive_library', true), '') = '' THEN 'no' ELSE 'yes' END AS has_lib,
         s.archived_count, s.failed_count, s.last_archived_time, s.last_failed_time
  FROM pg_stat_archiver s
), c AS (
  SELECT a.*,
         (archive_mode <> 'off') AS arch_on,
         (archive_mode <> 'off' AND has_cmd = 'no' AND has_lib = 'no') AS misconfigured,
         (failed_count > 0 AND (last_archived_time IS NULL OR last_failed_time > last_archived_time)) AS failing,
         CASE WHEN archive_mode = 'off' THEN 'LOOK'
              WHEN failed_count > 0 AND (last_archived_time IS NULL OR last_failed_time > last_archived_time) THEN 'FIX'
              WHEN archive_mode <> 'off' AND has_cmd = 'no' AND has_lib = 'no' THEN 'FIX'
              ELSE 'OK' END AS st
  FROM a
)
SELECT format('[%-4s] %-18s %s', st, 'WAL archiving',
  CASE
    WHEN archive_mode = 'off' THEN
      'WAL archiving is off on this server, so it keeps no continuous WAL archive for point-in-time recovery. A backup may still exist elsewhere (provider snapshot, pg_basebackup or another tool); only a test restore proves it.'
    WHEN misconfigured THEN
      'WAL archiving is switched on but neither archive_command nor archive_library is set, so finished WAL files are not being archived; set one or turn archive_mode off.'
    WHEN failing THEN
      format('WAL archiving is failing: the latest attempt failed at %s (%s failed attempts since statistics reset) with no success after it; check archive_command and free disk space.',
             to_char(last_failed_time, 'YYYY-MM-DD HH24:MI TZ'), failed_count)
    WHEN failed_count > 0 THEN
      format('WAL archiving is working now (last success %s), after %s failed attempt(s) earlier; watch that it stays healthy.',
             to_char(last_archived_time, 'YYYY-MM-DD HH24:MI TZ'), failed_count)
    WHEN archived_count = 0 THEN
      'WAL archiving is configured and no failure is recorded; no WAL file has been archived yet.'
    ELSE
      format('WAL archiving is working: %s file(s) archived, last success %s, no failures since statistics reset.',
             archived_count, to_char(last_archived_time, 'YYYY-MM-DD HH24:MI TZ'))
  END)
FROM c;

\if :ERROR
\echo '[LOOK] WAL archiving      Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 08 DATA CHECKSUMS
-- No threshold: checksums are on or off. Off is LOOK, not FIX: it does not
-- break anything, it only means a damaged page on disk may go unnoticed.
-- Turning them on requires stopping the server (pg_checksums) or creating a
-- new cluster; PostgreSQL 18+ enables checksums by default.
-- https://www.postgresql.org/docs/current/checksums.html
-- ----------------------------------------------------------------------------
WITH s AS (
  SELECT current_setting('data_checksums') AS cs,
         (SELECT checksum_failures FROM pg_stat_database WHERE datname = current_database()) AS cf
)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN cs = 'off' THEN 'LOOK' WHEN coalesce(cf, 0) > 0 THEN 'FIX' ELSE 'OK' END,
  'Data checksums',
  CASE WHEN cs = 'off' THEN
         'Data checksums are off, so a damaged page on disk may go unnoticed; enabling them is worth it on a new cluster (PostgreSQL 18+ does so by default) or during a planned offline pg_checksums run (not possible on most managed services).'
       WHEN coalesce(cf, 0) > 0 THEN
         format('%s page checksum failure(s) have been recorded in this database; check the server log and the storage because a page on disk may be damaged.', cf)
       ELSE 'Data checksums are on, and no checksum failure has been recorded in this database.'
  END)
FROM s;

\if :ERROR
\echo '[LOOK] Data checksums     Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 09 INVALID INDEXES
-- No threshold: an index marked invalid or not ready is broken (typically a
-- failed CREATE INDEX CONCURRENTLY or a crash). Queries do not use it; once it
-- is marked ready, writes still update it. Left out: an index being built right
-- now, and the index of a partitioned table, which stays invalid until every
-- partition has its part. _ccnew and _ccold are leftovers of REINDEX
-- CONCURRENTLY: the documentation says to drop those, not to rebuild them.
-- https://www.postgresql.org/docs/current/sql-createindex.html#SQL-CREATEINDEX-CONCURRENTLY
-- https://www.postgresql.org/docs/current/sql-reindex.html
-- ----------------------------------------------------------------------------
WITH bad AS (
  SELECT n.nspname, t.relname AS table_name, ci.relname AS index_name,
         i.indisvalid, i.indisready
  FROM pg_index i
  JOIN pg_class ci ON ci.oid = i.indexrelid
  JOIN pg_class t ON t.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = t.relnamespace
  WHERE (NOT i.indisvalid OR NOT i.indisready)
    AND ci.relkind <> 'I'  -- a partitioned index is invalid until every partition has its part
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
    AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index p
                    WHERE p.relid = i.indrelid AND p.datname = current_database())
), agg AS (SELECT count(*) AS n FROM bad), one AS (SELECT * FROM bad ORDER BY nspname, index_name LIMIT 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN agg.n > 0 THEN CASE WHEN pg_is_in_recovery() THEN 'LOOK' ELSE 'FIX' END ELSE 'OK' END, 'Invalid indexes',
  CASE WHEN agg.n = 0 THEN 'No invalid or unfinished indexes were found.'
       WHEN pg_is_in_recovery() THEN format('Index %s on table %s.%s is marked invalid or not ready; the primary may be building it right now, which a standby cannot see. Run this check on the primary.',
                   one.index_name, one.nspname, one.table_name)
       ELSE format('Index %s on table %s.%s is marked invalid or not ready%s; queries do not use it and it may still slow down writes. Drop it (DROP INDEX CONCURRENTLY), or rebuild it (REINDEX INDEX CONCURRENTLY) unless its name ends in _ccnew or _ccold, with or without a number.',
                   one.index_name, one.nspname, one.table_name,
                   CASE WHEN agg.n > 1 THEN format(' (and %s more)', agg.n - 1) ELSE '' END)
         || CASE WHEN NOT :'can_see_all'::boolean
                       AND EXISTS (SELECT 1 FROM pg_stat_progress_create_index p WHERE p.datname = current_database())
                 THEN format(' Note: role %s cannot see which index a concurrent build is working on; a CREATE/REINDEX INDEX CONCURRENTLY may be running now, so check before dropping anything (pg_monitor shows it).', current_user)
                 ELSE '' END
  END)
FROM agg LEFT JOIN one ON true;

\if :ERROR
\echo '[LOOK] Invalid indexes    Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 10 EXACT DUPLICATE INDEXES
-- No threshold: two valid indexes with the same table, access method, key
-- columns, operator classes, collations, sort and storage options, expressions,
-- predicate, uniqueness/exclusion and NULLS NOT DISTINCT setting have the
-- same definition; every write updates both. The one a constraint or the
-- replica identity needs is marked: without its replica identity, a published
-- table refuses UPDATE and DELETE. LOOK, not FIX: it costs space
-- and write speed but breaks nothing. indnullsnotdistinct only exists from
-- PostgreSQL 15, so it is read through to_jsonb() to stay version-safe.
-- https://www.postgresql.org/docs/current/catalog-pg-index.html
-- https://www.postgresql.org/docs/current/indexes.html
-- ----------------------------------------------------------------------------
WITH idx AS (
  SELECT i.indrelid, n.nspname, t.relname AS table_name, am.amname,
         ci.relname || CASE WHEN i.indisreplident THEN ' (replica identity, keep)'
                            WHEN EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid)
                            THEN ' (used by a constraint, keep)'
                            WHEN EXISTS (SELECT 1 FROM pg_inherits h WHERE h.inhrelid = i.indexrelid)
                            THEN ' (part of an index on the whole partitioned table, keep)'
                            ELSE '' END AS index_name,
         i.indkey::text AS k, i.indclass::text AS oc, i.indcollation::text AS co,
         concat_ws('|', i.indoption::text, ci.reloptions::text,
                   (SELECT string_agg(a.attnum || a.attoptions::text, ';' ORDER BY a.attnum)
                      FROM pg_attribute a WHERE a.attrelid = i.indexrelid)) AS opt,
         -- before PostgreSQL 17 the stored tree keeps text positions, which differ between equal indexes
         regexp_replace(coalesce(i.indexprs::text, ''), ':location -?[0-9]+', '', 'g') AS expr,
         regexp_replace(coalesce(i.indpred::text, ''), ':location -?[0-9]+', '', 'g') AS pred,
         i.indisunique, i.indisexclusion, i.indimmediate,
         coalesce(to_jsonb(i)->>'indnullsnotdistinct', '') AS nnd
  FROM pg_index i
  JOIN pg_class ci ON ci.oid = i.indexrelid
  JOIN pg_class t ON t.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = t.relnamespace
  JOIN pg_am am ON am.oid = ci.relam
  WHERE i.indisvalid AND i.indisready AND i.indislive
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
), g AS (
  SELECT indrelid, nspname, table_name, amname, k, oc, co, opt, expr, pred,
         indisunique, indisexclusion, indimmediate, nnd,
         array_to_string(array_agg(index_name ORDER BY index_name), ', ') AS names,
         count(*) AS n
  FROM idx
  GROUP BY indrelid, nspname, table_name, amname, k, oc, co, opt, expr, pred,
           indisunique, indisexclusion, indimmediate, nnd
  HAVING count(*) > 1
     AND bool_or(index_name NOT LIKE '%, keep)')  -- nothing to drop when all are needed
), agg AS (SELECT count(*) AS n FROM g), one AS (SELECT * FROM g ORDER BY nspname, table_name LIMIT 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN agg.n > 0 THEN 'LOOK' ELSE 'OK' END, 'Duplicate idxs',
  CASE WHEN agg.n = 0 THEN 'No identical index was found that could be dropped.'
       ELSE format('Table %s.%s has %s identical indexes: %s%s; each write updates all of them, so one is enough. Drop the others, but never one marked "keep".',
                   one.nspname, one.table_name, one.n, one.names,
                   CASE WHEN agg.n > 1 THEN format(' (and %s more table(s))', agg.n - 1) ELSE '' END)
  END)
FROM agg LEFT JOIN one ON true;

\if :ERROR
\echo '[LOOK] Duplicate idxs     Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 11 LARGE INDEXES NEVER USED SINCE STATISTICS WERE LAST RESET
-- Threshold: index size at least 50 MB (variable unused_index_mb). 50 MB is a
-- judgement call: below that, the wasted disk and write cost rarely deserves
-- attention on a small server. Usage counters are per server and count
-- queries run on this server only since stats_reset; they
-- are not replicated, so on a primary, queries served by a replica are not
-- counted (and on a standby the counters do not reflect the primary's
-- workload). Treat "never used" as a question, not a verdict. Details add a
-- "young statistics" note when the statistics window is under 7 days; a week
-- is a rule of thumb for seeing a representative workload.
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ALL-INDEXES-VIEW
-- https://www.postgresql.org/docs/current/hot-standby.html
-- ----------------------------------------------------------------------------
WITH st AS (
  SELECT pg_is_in_recovery() AS rec
), d AS (
  -- from PostgreSQL 15 on the counters survive a restart and stats_reset stays
  -- empty until somebody resets them; a database or index made later than the server start is younger than that
  SELECT stats_reset AS since, pg_postmaster_start_time() AS up,
         round((extract(epoch FROM now() - coalesce(stats_reset, pg_postmaster_start_time())) / 86400.0)::numeric, 1) AS age_days
  FROM pg_stat_database WHERE datname = current_database()
), u AS (
  SELECT s.schemaname, s.relname, s.indexrelname, s.indexrelid,
         pg_relation_size(s.indexrelid) AS bytes
  FROM pg_stat_user_indexes s
  JOIN pg_index i ON i.indexrelid = s.indexrelid
  WHERE s.idx_scan = 0
    AND i.indisvalid AND i.indisready
    AND NOT i.indisunique AND NOT i.indisprimary AND NOT i.indisexclusion
    AND s.schemaname NOT LIKE 'pg_temp%'
    AND pg_relation_size(s.indexrelid) >= :'unused_index_mb'::bigint * 1048576
), agg AS (SELECT count(*) AS n FROM u), one AS (SELECT * FROM u ORDER BY bytes DESC LIMIT 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN (SELECT rec FROM st) THEN 'LOOK'
       WHEN agg.n > 0 THEN 'LOOK' ELSE 'OK' END, 'Unused indexes',
  CASE WHEN (SELECT rec FROM st) THEN
         'Not judged on a standby (in recovery): queries served by the primary are not counted here, so scan counts say nothing about index usage. Run this check on the primary.'
       WHEN agg.n = 0 THEN
         format('No index of %s MB or more has gone unused since statistics began (%s).',
                :'unused_index_mb', coalesce(to_char(d.since, 'YYYY-MM-DD'), 'date not recorded, server started ' || to_char(d.up, 'YYYY-MM-DD')))
       ELSE
         format('Index %s on table %s.%s (%s MB) has had no scans recorded since statistics began (%s)%s; confirm it is still needed (queries served by a replica are not counted here, and a new index or database has only been counted since it was made).%s',
                one.indexrelname, one.schemaname, one.relname, round(one.bytes / 1048576.0),
                coalesce(to_char(d.since, 'YYYY-MM-DD'), 'date not recorded, server started ' || to_char(d.up, 'YYYY-MM-DD')),
                CASE WHEN agg.n > 1 THEN format(' (and %s more index(es))', agg.n - 1) ELSE '' END,
                CASE WHEN d.age_days >= 7 THEN ''
                     WHEN d.since IS NULL THEN ' The server started less than a week ago, so these statistics may be young; wait at least a week before judging.'
                     ELSE format(' Statistics are only %s day(s) old (since %s); wait at least a week before judging.', d.age_days, to_char(d.since, 'YYYY-MM-DD HH24:MI')) END)
  END)
FROM st CROSS JOIN d CROSS JOIN agg LEFT JOIN one ON true;

\if :ERROR
\echo '[LOOK] Unused indexes     Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 12 FOREIGN KEYS WITHOUT AN INDEX ON THE REFERENCING (CHILD) COLUMNS
-- Threshold: child table at least 10 MB (variable fk_index_min_mb). Below
-- roughly 10 MB (about 1,280 pages) scanning the child table on a parent key
-- change costs milliseconds, so skipping small tables avoids noise. The
-- documentation notes a foreign key does not automatically index the
-- referencing columns; without one, deletes or key updates on the parent
-- scan the whole child table. An index counts when it is valid, covers every
-- row (WHERE column IS NOT NULL is fine, the key never looks for NULL) and leads with exactly the referencing columns (btree, any order) or is a
-- single-column hash index. Leaf partitions and ordinary tables are checked;
-- a partitioned parent itself has no rows (its inherited constraints appear on
-- each partition).
-- https://www.postgresql.org/docs/current/ddl-constraints.html#DDL-CONSTRAINTS-FK
-- ----------------------------------------------------------------------------
WITH fk AS (
  SELECT con.oid, n.nspname, c.relname, con.conname, con.conkey, con.conrelid,
         pg_relation_size(con.conrelid) AS bytes,
         (SELECT string_agg(a.attname, ', ' ORDER BY u.ord)
            FROM unnest(con.conkey) WITH ORDINALITY u(attnum, ord)
            JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = u.attnum) AS cols
  FROM pg_constraint con
  JOIN pg_class c ON c.oid = con.conrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE con.contype = 'f'
    AND coalesce(to_jsonb(con)->>'conenforced', 'true') = 'true'
    AND c.relkind <> 'p'
    -- a key that points to a partitioned table is stored once more per partition
    AND NOT EXISTS (SELECT 1 FROM pg_constraint up
                    WHERE up.oid = con.conparentid AND up.conrelid = con.conrelid)
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
    AND pg_relation_size(con.conrelid) >= :'fk_index_min_mb'::bigint * 1048576
    AND NOT EXISTS (
      SELECT 1
      FROM pg_index i
      JOIN pg_class ic ON ic.oid = i.indexrelid
      JOIN pg_am am ON am.oid = ic.relam
      WHERE i.indrelid = con.conrelid
        AND i.indisvalid AND i.indisready
        -- WHERE col IS NOT NULL is fine: the foreign key lookup never asks for NULL
        AND (i.indpred IS NULL OR pg_get_expr(i.indpred, i.indrelid) IN
             (SELECT format('(%I IS NOT NULL)', a.attname) FROM pg_attribute a
              WHERE a.attrelid = con.conrelid AND a.attnum = ANY (con.conkey)
              UNION ALL
              SELECT '(' || string_agg(format('(%I IS NOT NULL)', a.attname), ' AND ' ORDER BY u.ord) || ')'
              FROM unnest(con.conkey) WITH ORDINALITY u(attnum, ord)
              JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = u.attnum))
        AND (
          (am.amname = 'btree' AND
           (SELECT array_agg(x::int ORDER BY x::int)
              FROM unnest((string_to_array(i.indkey::text, ' '))[1:array_length(con.conkey, 1)]) x)
           = (SELECT array_agg(k::int ORDER BY k::int) FROM unnest(con.conkey) k))
          OR
          (am.amname = 'hash' AND array_length(con.conkey, 1) = 1
           AND (string_to_array(i.indkey::text, ' '))[1] = con.conkey[1]::text)
        )
    )
), agg AS (SELECT count(*) AS n FROM fk), one AS (SELECT * FROM fk ORDER BY bytes DESC LIMIT 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN agg.n > 0 THEN 'LOOK' ELSE 'OK' END, 'FK indexes',
  CASE WHEN agg.n = 0 THEN format('Every foreign key on a table of %s MB or more has an index on the referencing columns.', :'fk_index_min_mb')
       ELSE format('Foreign key %s on table %s.%s (%s MB) has no index on its referencing column(s) (%s)%s; deleting or changing a key in the parent table can scan the whole child table.',
                   one.conname, one.nspname, one.relname, round(one.bytes / 1048576.0), one.cols,
                   CASE WHEN agg.n > 1 THEN format(' (and %s more)', agg.n - 1) ELSE '' END)
  END)
FROM agg LEFT JOIN one ON true;

\if :ERROR
\echo '[LOOK] FK indexes         Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 13 TABLES WITHOUT A PRIMARY KEY
-- No size threshold: any ordinary user table without a primary key is listed
-- (partitions and extension-owned tables are skipped). A primary key lets
-- rows be identified for updates, replication (logical replication needs a
-- replica identity) and tools.
-- https://www.postgresql.org/docs/current/ddl-constraints.html#DDL-CONSTRAINTS-PRIMARY-KEYS
-- ----------------------------------------------------------------------------
WITH t AS (
  SELECT n.nspname, c.relname, c.reltuples::bigint AS approx_rows,
         pg_total_relation_size(c.oid) AS total_bytes
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p')
    AND NOT c.relispartition
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
    AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisprimary)
    AND NOT EXISTS (SELECT 1 FROM pg_depend d
                    WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
), agg AS (SELECT count(*) AS n FROM t), one AS (SELECT * FROM t ORDER BY total_bytes DESC LIMIT 1)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN agg.n > 0 THEN 'LOOK' ELSE 'OK' END, 'Primary keys',
  CASE WHEN agg.n = 0 THEN 'Every user table has a primary key.'
       ELSE format('%s user table(s) have no primary key; the largest is %s.%s (about %s rows). A primary key lets updates, replication and tools identify rows reliably.',
                   agg.n, one.nspname, one.relname, greatest(one.approx_rows, 0))
  END)
FROM agg LEFT JOIN one ON true;

\if :ERROR
\echo '[LOOK] Primary keys       Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 14 SEQUENCES AND INTEGER PRIMARY KEYS ABOVE 70% OF THEIR LIMIT
-- Thresholds: 70% of the data type's range is LOOK, 90% is FIX (90% leaves
-- little time to migrate to bigint; 70% is an early warning; both are
-- judgement calls). smallint max 32767, integer max 2147483647, bigint max
-- 9223372036854775807; a non-cycling sequence returns an error once it runs
-- past its maximum and integer columns cannot store larger values.
-- Integer primary key maxima are approximated from planner statistics
-- (pg_stats) instead of reading user tables; run ANALYZE for fresh numbers.
-- https://www.postgresql.org/docs/current/datatype-numeric.html#DATATYPE-INT
-- https://www.postgresql.org/docs/current/sql-createsequence.html
-- https://www.postgresql.org/docs/current/sql-analyze.html
-- ----------------------------------------------------------------------------
WITH seq AS (
  SELECT schemaname, sequencename, data_type, last_value, max_value, min_value, increment_by, cycle,
         CASE WHEN last_value IS NULL THEN NULL
              WHEN increment_by > 0
                THEN (last_value::numeric - min_value::numeric)
                     / NULLIF(max_value::numeric - min_value::numeric, 0)
              WHEN increment_by < 0
                THEN (max_value::numeric - last_value::numeric)
                     / NULLIF(max_value::numeric - min_value::numeric, 0)
         END AS pct
  FROM pg_sequences
  WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
    AND schemaname NOT LIKE 'pg_temp%'
), pk AS (
  SELECT n.nspname, c.relname, a.attname, a.atttypid,
         CASE a.atttypid WHEN 21 THEN 32767 ELSE 2147483647 END::numeric AS lim
  FROM pg_index i
  JOIN pg_class c ON c.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = i.indkey[0]
  WHERE i.indisprimary AND i.indisvalid AND i.indisready AND i.indnatts = 1
    AND a.atttypid IN (21, 23)  -- a bigint key does not run out by counting, and random ids look full
    AND NOT c.relispartition
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_temp%'
), pkstat AS (
  SELECT pk.*, s.most_common_vals::text AS mcv, s.histogram_bounds::text AS hb
  FROM pk
  LEFT JOIN pg_stats s
    ON s.schemaname = pk.nspname AND s.tablename = pk.relname AND s.attname = pk.attname
), pkmax AS (
  SELECT pkstat.*, m.approx_max
  FROM pkstat
  LEFT JOIN LATERAL (
    SELECT max(v)::numeric AS approx_max
    FROM (
      SELECT x::numeric AS v
        FROM unnest(string_to_array(nullif(btrim(pkstat.hb, '{}'), ''), ',')) AS x
      UNION ALL
      SELECT x::numeric AS v
        FROM unnest(string_to_array(nullif(btrim(pkstat.mcv, '{}'), ''), ',')) AS x
    ) z
  ) m ON true
), cand AS (
  SELECT 'sequence' AS kind, schemaname || '.' || sequencename AS name, pct, cycle AS cycles,
         data_type = 'bigint'::regtype AS wide
  FROM seq WHERE pct IS NOT NULL
  UNION ALL
  SELECT 'integer primary key', nspname || '.' || relname || '.' || attname,
         approx_max / lim, false, false
  FROM pkmax WHERE approx_max IS NOT NULL
), hidden AS (
  SELECT count(*) AS n
  FROM pg_sequence sq
  JOIN pg_class c ON c.oid = sq.seqrelid
  JOIN pg_namespace n2 ON n2.oid = c.relnamespace
  WHERE n2.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n2.nspname NOT LIKE 'pg_temp%'
    AND NOT has_sequence_privilege(sq.seqrelid, 'USAGE')
    AND NOT has_sequence_privilege(sq.seqrelid, 'SELECT')
), ul AS (
  SELECT count(*) AS n
  FROM pg_sequence sq
  JOIN pg_class c ON c.oid = sq.seqrelid
  JOIN pg_namespace n2 ON n2.oid = c.relnamespace
  WHERE pg_is_in_recovery() AND c.relpersistence = 'u'
    AND n2.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n2.nspname NOT LIKE 'pg_temp%'
), rated AS (
  SELECT c.*,
         CASE WHEN pct >= 1.0 THEN CASE WHEN cycles THEN 'LOOK' ELSE 'FIX' END
              WHEN pct >= 0.90 THEN CASE WHEN cycles THEN 'LOOK' ELSE 'FIX' END
              WHEN pct >= 0.70 THEN 'LOOK'
              ELSE 'OK' END AS st
  FROM cand c
), w AS (
  SELECT * FROM rated
  ORDER BY CASE st WHEN 'FIX' THEN 2 WHEN 'LOOK' THEN 1 ELSE 0 END DESC, cycles, pct DESC
  LIMIT 1
)
SELECT format('[%-4s] %-18s %s',
  coalesce((SELECT st FROM w), 'OK'), 'ID limits',
  (CASE WHEN NOT EXISTS (SELECT 1 FROM w) THEN
         'No visible user sequence or integer primary key is above 70% of its range.'
       WHEN (SELECT st FROM w) = 'OK' THEN
         format('The fullest sequence or integer key is %s %s at %s%% of its range, below the 70%% threshold.',
                (SELECT kind FROM w), (SELECT name FROM w), round((SELECT pct FROM w) * 100, 1))
       WHEN (SELECT st FROM w) = 'LOOK' AND (SELECT cycles FROM w) THEN
         format('%s %s is a cycling sequence at %s%% of its range; it wraps around and keeps working, so no change is needed unless repeated values are a problem.',
                (SELECT kind FROM w), (SELECT name FROM w), round((SELECT pct FROM w) * 100, 1))
       WHEN (SELECT wide FROM w) THEN
         format('%s %s is at %s%% of the limit it was given; raise it with ALTER SEQUENCE before it stops giving numbers, but first check that the column it fills is bigint too, or inserts fail anyway.',
                (SELECT kind FROM w), (SELECT name FROM w), round((SELECT pct FROM w) * 100, 1))
       WHEN (SELECT st FROM w) = 'LOOK' THEN
         format('%s %s is at %s%% of its range; plan to change the column (and columns that reference it) and its sequence to bigint before it reaches the end.',
                (SELECT kind FROM w), (SELECT name FROM w), round((SELECT pct FROM w) * 100, 1))
       ELSE
         format('%s %s is at %s%% of its range; change the column (and columns that reference it) and its sequence to bigint before inserts start failing.',
                (SELECT kind FROM w), (SELECT name FROM w), round((SELECT pct FROM w) * 100, 1))
  END)
  || CASE WHEN h.n > 0
          THEN format(' (%s sequence value(s) could not be read by role %s: no USAGE/SELECT privilege; see details.)',
                      h.n, current_user)
          ELSE '' END
  || CASE WHEN (SELECT count(*) FROM pkmax WHERE approx_max IS NULL) > 0
          THEN format(' (%s integer primary key(s) skipped: no planner statistics that show role %s their largest id; see details.)',
                      (SELECT count(*) FROM pkmax WHERE approx_max IS NULL), current_user)
          ELSE '' END
  || CASE WHEN (SELECT n FROM ul) > 0
          THEN format(' (%s unlogged sequence(s) cannot be read on a standby; check their values on the primary.)',
                      (SELECT n FROM ul))
          ELSE '' END)
FROM hidden h CROSS JOIN ul;

\if :ERROR
\echo '[LOOK] ID limits          Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 15 COLLATION VERSION MISMATCH
-- No threshold: any difference between the recorded collation version and
-- the version the operating system reports means the sorting rules changed.
-- Indexes on text columns built under the old rules may be corrupt; rebuild
-- them (REINDEX) before refreshing the version. Database-level collation
-- version (pg_database.datcollversion and pg_database_collation_actual_version)
-- exists from PostgreSQL 15; before that only versioned collations in
-- pg_collation can be checked, and only those an index in this database uses.
-- https://www.postgresql.org/docs/current/sql-altercollation.html
-- https://www.postgresql.org/docs/current/sql-alterdatabase.html
-- ----------------------------------------------------------------------------
\if :sv_ge15
WITH d AS (
  SELECT datname, datcollversion AS recorded,
         pg_database_collation_actual_version(oid) AS actual
  FROM pg_database
  WHERE NOT datistemplate AND datcollversion IS NOT NULL
    AND datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid)
), c AS (
  SELECT n.nspname, co.collname, co.collversion AS recorded,
         pg_collation_actual_version(co.oid) AS actual
  FROM pg_collation co
  JOIN pg_namespace n ON n.oid = co.collnamespace
  WHERE co.collversion IS NOT NULL
    AND co.collversion IS DISTINCT FROM pg_collation_actual_version(co.oid)
    AND EXISTS (SELECT 1 FROM pg_index i WHERE co.oid = ANY (i.indcollation::oid[]))
), nd AS (SELECT count(*) AS n FROM d), nc AS (SELECT count(*) AS n FROM c)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN nd.n > 0 OR nc.n > 0 THEN 'FIX' ELSE 'OK' END, 'Collations',
  CASE WHEN nd.n > 0 THEN
         format('Database %s was built with collation rules version %s, but the system now has %s%s; text indexes may sort or compare wrongly and should be rebuilt (REINDEX) before refreshing the collation version.',
                (SELECT datname FROM d ORDER BY datname LIMIT 1),
                (SELECT recorded FROM d ORDER BY datname LIMIT 1),
                (SELECT actual FROM d ORDER BY datname LIMIT 1),
                CASE WHEN nd.n > 1 THEN format(' (and %s more database(s))', nd.n - 1) ELSE '' END
                || CASE WHEN nc.n > 0 THEN format(' Also %s named collation(s) differ.', nc.n) ELSE '' END)
       WHEN nc.n > 0 THEN
         format('Collation %s.%s has version %s recorded but the system reports %s%s; text indexes using it may be out of date and should be rebuilt (REINDEX) before refreshing the collation version.',
                (SELECT nspname FROM c ORDER BY nspname, collname LIMIT 1),
                (SELECT collname FROM c ORDER BY nspname, collname LIMIT 1),
                (SELECT recorded FROM c ORDER BY nspname, collname LIMIT 1),
                (SELECT actual FROM c ORDER BY nspname, collname LIMIT 1),
                CASE WHEN nc.n > 1 THEN format(' (and %s more)', nc.n - 1) ELSE '' END)
       ELSE 'No collation version mismatch was found for this database or the collations its indexes use.'
  END)
FROM nd CROSS JOIN nc;
\else
WITH c AS (
  SELECT n.nspname, co.collname, co.collversion AS recorded,
         pg_collation_actual_version(co.oid) AS actual
  FROM pg_collation co
  JOIN pg_namespace n ON n.oid = co.collnamespace
  WHERE co.collversion IS NOT NULL
    AND co.collversion IS DISTINCT FROM pg_collation_actual_version(co.oid)
    AND EXISTS (SELECT 1 FROM pg_index i WHERE co.oid = ANY (i.indcollation::oid[]))
), nc AS (SELECT count(*) AS n FROM c)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN nc.n > 0 THEN 'FIX' ELSE 'OK' END, 'Collations',
  CASE WHEN nc.n > 0 THEN
         format('Collation %s.%s has version %s recorded but the system reports %s%s; text indexes using it may be out of date and should be rebuilt (REINDEX) before refreshing the collation version.',
                (SELECT nspname FROM c ORDER BY nspname, collname LIMIT 1),
                (SELECT collname FROM c ORDER BY nspname, collname LIMIT 1),
                (SELECT recorded FROM c ORDER BY nspname, collname LIMIT 1),
                (SELECT actual FROM c ORDER BY nspname, collname LIMIT 1),
                CASE WHEN nc.n > 1 THEN format(' (and %s more)', nc.n - 1) ELSE '' END)
       ELSE 'No collation version mismatch was found among the collations your indexes use that record a version on this PostgreSQL release.'
  END)
FROM nc;
\endif

\if :ERROR
\echo '[LOOK] Collations         Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 16 EXTENSIONS BEHIND THE PACKAGED VERSION / POSTGIS
-- No threshold: an installed extension version that differs from the default
-- version shipped in pg_available_extensions is LOOK; PostGIS has its own
-- upgrade path (SELECT postgis_extensions_upgrade()) and gets its own line.
-- https://www.postgresql.org/docs/current/sql-alterextension.html
-- https://postgis.net/docs/postgis_administration.html#upgrading
-- ----------------------------------------------------------------------------
WITH e AS (
  SELECT x.extname, x.extversion, a.default_version,
         (a.default_version IS NOT NULL AND x.extversion <> a.default_version) AS behind,
         (a.default_version IS NULL) AS missing,
         (x.extname = 'postgis' OR x.extname LIKE 'postgis\_%' ESCAPE '\'
          OR x.extname IN ('address_standardizer', 'address_standardizer_data_us')) AS is_postgis
  FROM pg_extension x
  LEFT JOIN pg_available_extensions a ON a.name = x.extname
), prob AS (SELECT * FROM e WHERE behind OR missing),
agg AS (
  SELECT count(*) AS n,
         count(*) FILTER (WHERE is_postgis AND behind) AS pg_behind,
         count(*) FILTER (WHERE missing) AS nmissing
  FROM prob
), one AS (
  SELECT * FROM prob ORDER BY is_postgis DESC, behind DESC, extname LIMIT 1
)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN agg.n > 0 THEN 'LOOK' ELSE 'OK' END, 'Extensions',
  CASE WHEN agg.n = 0 THEN 'All installed extensions match the versions available on this server.'
       WHEN one.missing THEN
         format('Extension %s is installed but its installation files are no longer available on this server%s; check before a dump, restore or upgrade.',
                one.extname, CASE WHEN agg.n > 1 THEN format(' (and %s more)', agg.n - 1) ELSE '' END)
       WHEN one.is_postgis THEN
         format('PostGIS extension %s is at version %s but this server ships %s%s; if yours is the older one, upgrade PostGIS with SELECT postgis_extensions_upgrade() and follow its notes before ALTER EXTENSION UPDATE.',
                one.extname, one.extversion, one.default_version,
                CASE WHEN agg.n > 1 THEN format(' (and %s more)', agg.n - 1) ELSE '' END)
       ELSE
         format('Extension %s is at version %s while this server ships %s%s; if yours is the older one, run ALTER EXTENSION %s UPDATE after reading its release notes.',
                one.extname, one.extversion, one.default_version,
                CASE WHEN agg.n > 1 THEN format(' (and %s more)', agg.n - 1) ELSE '' END,
                one.extname)
  END)
FROM agg LEFT JOIN one ON true;

\if :ERROR
\echo '[LOOK] Extensions         Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 17 SETTINGS THAT ARE PLAINLY WRONG OR WORTH A LOOK FROM INSIDE
-- fsync=off, full_page_writes=off, autovacuum=off and track_counts=off are
-- FIX: the documentation says fsync off can cause unrecoverable corruption
-- after a crash, full_page_writes off risks page corruption on crash,
-- autovacuum off lets dead rows and transaction IDs pile up, and track_counts
-- off starves autovacuum and statistics. shared_buffers default of 128 MB
-- (16384 * 8 kB blocks) on a database of 4 GB or more (32x the cache; variable
-- large_db_gb) is LOOK: the documentation says the default is 128 MB and a
-- reasonable starting point on a dedicated server with 1 GB+ RAM is 25% of
-- memory. 4 GB is a judgement call for when the default is clearly small.
-- Neon runs with fsync off on purpose, because its own storage layer makes the
-- writes safe; neon.tenant_id only exists there.
-- https://neon.com/docs/reference/compatibility
-- https://www.postgresql.org/docs/current/runtime-config-wal.html#GUC-FSYNC
-- https://www.postgresql.org/docs/current/runtime-config-wal.html#GUC-FULL-PAGE-WRITES
-- https://www.postgresql.org/docs/current/runtime-config-vacuum.html
-- https://www.postgresql.org/docs/current/runtime-config-statistics.html#GUC-TRACK-COUNTS
-- https://www.postgresql.org/docs/current/runtime-config-resource.html#GUC-SHARED-BUFFERS
-- ----------------------------------------------------------------------------
WITH s AS (
  SELECT max(setting) FILTER (WHERE name = 'fsync') AS fsync,
         max(setting) FILTER (WHERE name = 'full_page_writes') AS fpw,
         max(setting) FILTER (WHERE name = 'autovacuum') AS autovac,
         max(setting) FILTER (WHERE name = 'track_counts') AS track,
         max(setting) FILTER (WHERE name = 'shared_buffers')::bigint AS sbuf
  FROM pg_settings
  WHERE name IN ('fsync', 'full_page_writes', 'autovacuum', 'track_counts', 'shared_buffers')
), d AS (
  SELECT pg_database_size(current_database()) AS dbsize
), c AS (
  SELECT s.*, d.dbsize,
         ((s.fsync = 'off' OR s.fpw = 'off') AND current_setting('neon.tenant_id', true) IS NULL
          OR s.autovac = 'off' OR s.track = 'off') AS unsafe,
         (s.sbuf = 16384 AND d.dbsize >= :'large_db_gb'::numeric * 1073741824) AS small_cache,
         concat_ws(', ',
           CASE WHEN s.fsync = 'off' AND current_setting('neon.tenant_id', true) IS NULL THEN 'fsync' END,
           CASE WHEN s.fpw = 'off' AND current_setting('neon.tenant_id', true) IS NULL THEN 'full_page_writes' END,
           CASE WHEN s.autovac = 'off' THEN 'autovacuum' END,
           CASE WHEN s.track = 'off' THEN 'track_counts' END) AS bad
  FROM s CROSS JOIN d
)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN unsafe THEN 'FIX' WHEN small_cache THEN 'LOOK' ELSE 'OK' END,
  'Settings',
  CASE WHEN unsafe THEN
         format('Unsafe settings are off: %s. Turn them on unless this is a throwaway copy used only for testing.', bad)
       WHEN small_cache THEN
         format('shared_buffers is still the 128 MB default while this database is %s GB; the documentation suggests about 25%% of RAM as a starting point on a dedicated server, so raising it is worth considering.',
                round(dbsize / 1073741824.0, 1))
       WHEN fsync = 'off' OR fpw = 'off' THEN
         'fsync or full_page_writes is off, which is normal on Neon because its own storage layer keeps the data safe; autovacuum and track_counts are on.'
       ELSE 'Core safety settings are on (fsync, full_page_writes, autovacuum, track_counts), and this is not a large database running on the 128 MB default of shared_buffers.'
  END)
FROM c;

\if :ERROR
\echo '[LOOK] Settings           Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 18 CACHE HIT RATIO AND SERVER I/O FACTS (informational)
-- No pass/fail judgement: the shared-buffer hit ratio (blks_hit / (blks_hit +
-- blks_read) since stats_reset) only counts PostgreSQL shared-memory hits and
-- does not include the operating system cache; a low value right after a
-- restart or during large sequential scans is normal. So this check only
-- states facts; fewer than 1000 block requests is treated as too little to
-- quote a ratio (a judgement call for a tiny/new database). WAL, checkpoint
-- and pg_stat_io counters are shown in details;
-- the views changed across releases: pg_stat_checkpointer split out of
-- pg_stat_bgwriter in 17, pg_stat_io arrived in 16, and pg_stat_wal lost its
-- write/sync timing columns in 18.
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-DATABASE-VIEW
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-BGWRITER-VIEW
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-IO-VIEW
-- ----------------------------------------------------------------------------
WITH d AS (
  SELECT stats_reset AS since,
         blks_read, blks_hit
  FROM pg_stat_database WHERE datname = current_database()
), x AS (
  SELECT blks_read, blks_hit, blks_read + blks_hit AS total,
         CASE WHEN blks_read + blks_hit > 0
              THEN round(100.0 * blks_hit / (blks_read + blks_hit), 1) END AS pct
  FROM d
)
SELECT format('[%-4s] %-18s %s', 'OK', 'Cache / I/O',
  CASE WHEN total < 1000 THEN
         format('Too few block requests so far (%s) to say anything about cache hits; WAL, checkpoint and I/O counters are in the details.', total)
       ELSE
         format('%s%% of block requests were served from shared buffers (%s requests); this is an observation, not a grade, and low values after a restart or with big scans are normal.',
                pct, total)
  END)
FROM x;

\if :ERROR
\echo '[LOOK] Cache / I/O        Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 19 CONNECTIONS NEAR MAX_CONNECTIONS
-- Thresholds: 80% of usable connection slots is LOOK, 95% (or all usable
-- slots taken) is FIX. Usable slots are max_connections minus
-- superuser_reserved_connections (default 3) and reserved_connections (16+,
-- default 0), because ordinary roles are refused once only those remain. 80%/95% are judgement calls
-- to leave time to raise max_connections or fix a connection leak.
-- https://www.postgresql.org/docs/current/runtime-config-connection.html#GUC-MAX-CONNECTIONS
-- https://www.postgresql.org/docs/current/runtime-config-connection.html#GUC-SUPERUSER-RESERVED-CONNECTIONS
-- ----------------------------------------------------------------------------
WITH cfg AS (
  SELECT current_setting('max_connections')::int AS maxc,
         current_setting('superuser_reserved_connections')::int
           + coalesce(current_setting('reserved_connections', true)::int, 0)
           -- RDS and Aurora up to 15 have their own name for it
           + coalesce(nullif(current_setting('rds.rds_superuser_reserved_connections', true), '')::int, 0) AS reserved
), n AS (
  SELECT CASE WHEN :'can_see_all'::boolean
              THEN (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend')
              ELSE (SELECT coalesce(sum(numbackends), 0) FROM pg_stat_database) END AS used
), c AS (
  SELECT cfg.*, n.used,
         greatest(cfg.maxc - cfg.reserved, 1) AS usable,
         round(100.0 * n.used / greatest(cfg.maxc - cfg.reserved, 1), 1) AS pct,
         (n.used >= cfg.maxc - cfg.reserved OR n.used >= 0.95 * greatest(cfg.maxc - cfg.reserved, 1)) AS at_limit
  FROM cfg CROSS JOIN n
)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN at_limit THEN 'FIX' WHEN pct >= 80 THEN 'LOOK' ELSE 'OK' END,
  'Connections',
  CASE WHEN at_limit THEN
         format('Connections in use: %s of %s usable slots (%s%%; max_connections %s minus %s reserved). New connections will soon be refused; close idle pools or raise max_connections.',
                used, usable, pct, maxc, reserved)
       WHEN pct >= 80 THEN
         format('Connections in use: %s of %s usable slots (%s%%; max_connections %s minus %s reserved). Worth checking for idle pools or a leak before the limit is reached.',
                used, usable, pct, maxc, reserved)
       ELSE
         format('Connections in use: %s of %s usable slots (%s%%; max_connections %s minus %s reserved).',
                used, usable, pct, maxc, reserved)
  END)
FROM c;

\if :ERROR
\echo '[LOOK] Connections        Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 20 TEMP FILES
-- Threshold: 100 MB written to temporary files since stats_reset (variable
-- temp_file_mb) is LOOK. PostgreSQL counts every temporary file, including
-- sorts, hash joins and maintenance commands; 100 MB is a judgement call
-- below which spill-to-disk is usually occasional and harmless. Repeated
-- spills suggest sorting/hashing does not fit in work_mem.
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-DATABASE-VIEW
-- https://www.postgresql.org/docs/current/runtime-config-resource.html#GUC-WORK-MEM
-- ----------------------------------------------------------------------------
WITH d AS (
  SELECT temp_files, temp_bytes,
         stats_reset AS since
  FROM pg_stat_database WHERE datname = current_database()
), x AS (
  SELECT *, temp_bytes / 1048576.0 AS mb FROM d
), c AS (
  SELECT *, (temp_bytes >= :'temp_file_mb'::bigint * 1048576) AS warn FROM x
)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN warn THEN 'LOOK' ELSE 'OK' END, 'Temp files',
  CASE WHEN warn THEN
         format('Queries in this database have written %s MB to temporary files in %s file(s) since %s; large sorts, hashes or index builds do this; worth a look if it grows every day.',
                round(mb, 1), temp_files, coalesce(to_char(since, 'YYYY-MM-DD'), :'no_reset'))
       ELSE
         format('Queries in this database have written %s MB to temporary files in %s file(s) since %s, below the %s MB level worth a look.',
                round(mb, 1), temp_files, coalesce(to_char(since, 'YYYY-MM-DD'), :'no_reset'), :'temp_file_mb')
  END)
FROM c;

\if :ERROR
\echo '[LOOK] Temp files         Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ----------------------------------------------------------------------------
-- 21 DEADLOCKS
-- No numeric threshold: every deadlock is a real cancelled transaction.
-- Any deadlock since stats_reset is LOOK; PostgreSQL detects the cycle and
-- cancels one of the transactions, so data stays consistent, but repeated
-- deadlocks point to transactions locking rows in different orders.
-- https://www.postgresql.org/docs/current/explicit-locking.html#LOCKING-DEADLOCKS
-- https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-DATABASE-VIEW
-- ----------------------------------------------------------------------------
WITH d AS (
  SELECT deadlocks, stats_reset AS since
  FROM pg_stat_database WHERE datname = current_database()
)
SELECT format('[%-4s] %-18s %s',
  CASE WHEN deadlocks > 0 THEN 'LOOK' ELSE 'OK' END, 'Deadlocks',
  CASE WHEN deadlocks > 0 THEN
         format('%s deadlock(s) recorded in this database since %s; two transactions waited on each other and one was cancelled. Occasional ones are normal; repeated ones are worth investigating.',
                deadlocks, coalesce(to_char(since, 'YYYY-MM-DD'), :'no_reset'))
       ELSE format('No deadlocks recorded in this database since %s.', coalesce(to_char(since, 'YYYY-MM-DD'), :'no_reset'))
  END)
FROM d;

\if :ERROR
\echo '[LOOK] Deadlocks          Not checked: this query failed, took too long or met a locked table. The reason is in the error output; run the file again later.'
\endif

-- ============================================================================
-- DETAILS
-- ============================================================================
\echo
\echo ===============================================================================
\echo DETAILS
\echo ===============================================================================

-- 01 -------------------------------------------------------------------------
\echo
\echo --- 01 Version and support ---
WITH vl(major, latest_minor, eol) AS (VALUES
  (19, 0,  DATE '2031-11-19'),
  (18, 7,  DATE '2030-11-14'),
  (17, 12, DATE '2029-11-08'),
  (16, 16, DATE '2028-11-09'),
  (15, 20, DATE '2027-11-11'),
  (14, 25, DATE '2026-11-12'),
  (13, 23, DATE '2025-11-13'),
  (12, 22, DATE '2024-11-21'),
  (11, 22, DATE '2023-11-09')
), me AS (SELECT :sv AS sv, :sv / 10000 AS major, :sv % 10000 AS minor)
SELECT format('  running: PostgreSQL %s (server_version_num %s); end of support for this branch: %s',
              current_setting('server_version'), :sv,
              CASE WHEN vl.major IS NULL THEN 'unknown' ELSE to_char(vl.eol, 'YYYY-MM-DD') END)
       || E'\n' ||
       format('  newest minor in this branch: %s; list date: 2026-12-23; today: %s',
              CASE WHEN vl.major IS NULL THEN 'unknown' ELSE vl.major || '.' || vl.latest_minor END,
              to_char(CURRENT_DATE, 'YYYY-MM-DD'))
       || E'\n' ||
       '  source: https://www.postgresql.org/support/versioning/'
FROM me LEFT JOIN vl ON vl.major = me.major;

-- 02 -------------------------------------------------------------------------
\echo
\echo --- 02 Transaction ID and multixact age ---
WITH d AS (
  SELECT datname,
         age(datfrozenxid)::numeric AS xid_age,
         mxid_age(datminmxid)::numeric AS mx_age,
         current_setting('autovacuum_freeze_max_age')::numeric AS xid_max,
         current_setting('autovacuum_multixact_freeze_max_age')::numeric AS mx_max
  FROM pg_database
), r AS (
  SELECT d.*,
         round(100.0 * xid_age / NULLIF(xid_max, 0), 1) AS xid_pct,
         round(100.0 * mx_age / NULLIF(mx_max, 0), 1) AS mx_pct
  FROM d
)
SELECT coalesce(string_agg(format('  %s: xid age %s / %s (%s%%)  multixact age %s / %s (%s%%)',
                                  datname, xid_age, xid_max, xid_pct, mx_age, mx_max, mx_pct),
                           E'\n' ORDER BY GREATEST(xid_pct, mx_pct) DESC), '  none')
FROM (SELECT * FROM r ORDER BY GREATEST(xid_pct, mx_pct) DESC LIMIT 10) x;
SELECT '  note: LOOK at 150% of the freeze trigger, FIX at 1.6 billion (the default vacuum_failsafe_age) or at 1 billion when that is twice the trigger; the wraparound point is about 2.1 billion.'::text;

-- 03 -------------------------------------------------------------------------
\echo
\echo --- 03 Tables autovacuum is behind on ---
WITH t AS (
  SELECT n.nspname, c.relname, s.n_live_tup, s.n_dead_tup, s.last_autovacuum,
         s.autovacuum_count, c.reloptions, s.n_dead_tup AS sort_dead,
         round(100.0 * s.n_dead_tup / NULLIF(s.n_live_tup + s.n_dead_tup, 0), 1) AS dead_pct
  FROM pg_stat_user_tables s
  JOIN pg_class c ON c.oid = s.relid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE s.n_dead_tup >= :'autovac_dead_min'::bigint
    AND s.n_dead_tup > 0.20 * (s.n_live_tup + s.n_dead_tup)
    AND (s.last_autovacuum IS NULL OR s.last_autovacuum < now() - interval '1 day')
    AND n.nspname NOT LIKE 'pg_temp%'
)
SELECT coalesce(string_agg(format('  %s.%s: ~%s live rows, %s dead rows (%s%%), last autovacuum: %s, autovacuum runs: %s%s',
                                  nspname, relname, n_live_tup, n_dead_tup, dead_pct,
                                  coalesce(to_char(last_autovacuum, 'YYYY-MM-DD HH24:MI'), 'never'),
                                  autovacuum_count,
                                  CASE WHEN reloptions IS NOT NULL THEN ' [' || array_to_string(reloptions, ', ') || ']' ELSE '' END),
                           E'\n' ORDER BY sort_dead DESC), '  none found')
FROM (SELECT * FROM t ORDER BY sort_dead DESC LIMIT 20) x;
SELECT '  note: dead/live counts are statistics estimates. Autovacuum normally triggers at roughly 20% dead rows, so a table over 20% and over 10,000 dead rows after a day is behind or has autovacuum disabled.'::text;

-- 04 -------------------------------------------------------------------------
\echo
\echo --- 04 Long open transactions and idle-in-transaction sessions ---
WITH a AS (
  SELECT pid, usename, datname, state, xact_start, query,
         round((extract(epoch FROM now() - xact_start) / 60.0)::numeric, 1) AS age_min,
         CASE WHEN state LIKE 'idle in transaction%'
                   AND now() - xact_start > make_interval(mins => :'idle_tx_fix_minutes'::int)
              THEN 'FIX' ELSE 'LOOK' END AS st
  FROM pg_stat_activity
  WHERE pid <> pg_backend_pid()
    AND backend_type = 'client backend'
    AND xact_start IS NOT NULL
    AND (
      (state = 'active'
        AND now() - xact_start > make_interval(mins => :'active_tx_minutes'::int))
      OR
      (state IN ('idle in transaction', 'idle in transaction (aborted)')
        AND now() - xact_start > make_interval(mins => :'idle_tx_minutes'::int))
    )
)
SELECT CASE WHEN NOT :'can_see_all'::boolean THEN
         format('  could not see other sessions: role %s is not a member of pg_monitor or pg_read_all_stats, so their state and transaction start time are hidden.', current_user)
       ELSE coalesce((SELECT string_agg(format('  pid %s  user %s  db %s  state %s  open %s min  query: %s',
                                               pid, usename, datname, state, age_min,
                                               CASE WHEN :'qon'::boolean THEN left(regexp_replace(query, '[[:space:]]+', ' ', 'g'), 120)
                                                    ELSE '(not shown; pass -v show_queries=1)' END),
                                        E'\n' ORDER BY age_min DESC)
                      FROM (SELECT * FROM a ORDER BY age_min DESC LIMIT 20) z), '  none found')
  END;
SELECT format('  thresholds: active over %s min -> LOOK; idle in transaction over %s min -> LOOK, over %s min -> FIX.',
              :'active_tx_minutes', :'idle_tx_minutes', :'idle_tx_fix_minutes')::text;

-- 05 -------------------------------------------------------------------------
\echo
\echo --- 05 Prepared transactions ---
SELECT coalesce(string_agg(format('  xid %s  database %s  owner %s  prepared %s min ago (%s)',
                                  transaction, database, owner, age_min,
                                  to_char(prepared, 'YYYY-MM-DD HH24:MI TZ')),
                           E'\n' ORDER BY prepared), '  none found')
FROM (SELECT *, round((extract(epoch FROM now() - prepared) / 60.0)::numeric, 1) AS age_min
      FROM pg_prepared_xacts ORDER BY prepared LIMIT 20) x;
SELECT '  note: a prepared transaction survives a disconnect and holds its locks and snapshot until COMMIT PREPARED or ROLLBACK PREPARED.'::text;

-- 06 -------------------------------------------------------------------------
\echo
\echo --- 06 Replication slots ---
WITH s AS (
  SELECT r.*,
         CASE WHEN restart_lsn IS NOT NULL AND to_jsonb(r)->>'wal_status' IS DISTINCT FROM 'lost'
                   AND NOT (pg_is_in_recovery() AND to_jsonb(r)->>'synced' IS NOT DISTINCT FROM 'true')
              THEN pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery()
                                        THEN pg_last_wal_replay_lsn()
                                        ELSE pg_current_wal_lsn() END, restart_lsn) END AS retained_bytes
  FROM pg_replication_slots r
)
SELECT coalesce(string_agg(format('  %s: type %s, database %s, active %s, retained WAL %s%s',
                                  slot_name, slot_type, coalesce(database, '-'), active,
                                  CASE WHEN to_jsonb(x)->>'wal_status' = 'lost' THEN 'none (slot is lost, its consumer must be rebuilt)'
                                       WHEN pg_is_in_recovery() AND to_jsonb(x)->>'synced' = 'true' THEN 'not counted (synced from the primary)'
                                       WHEN restart_lsn IS NULL THEN 'none reserved yet'
                                       ELSE round(retained_bytes / 1048576.0, 1) || ' MB' END,
                                  CASE WHEN NOT active AND restart_lsn IS NOT NULL
                                            AND retained_bytes >= :'slot_warn_mb'::bigint * 1048576
                                       THEN '  <- inactive and holding WAL' ELSE '' END),
                           E'\n' ORDER BY coalesce(retained_bytes, -1) DESC),
                  '  no replication slots defined')
FROM (SELECT * FROM s
      ORDER BY CASE WHEN active THEN 1 ELSE 0 END,
               retained_bytes DESC NULLS LAST
      LIMIT 25) x;

-- 07 -------------------------------------------------------------------------
\echo
\echo --- 07 WAL archiving ---
WITH a AS (
  SELECT current_setting('archive_mode') AS archive_mode,
         CASE WHEN current_setting('archive_command') IN ('', '(disabled)') THEN 'not set' ELSE 'set' END AS cmd_state,
         CASE WHEN coalesce(current_setting('archive_library', true), '') = '' THEN 'not set' ELSE 'set' END AS lib_state,
         s.archived_count, s.failed_count, s.last_archived_time, s.last_failed_time, s.stats_reset
  FROM pg_stat_archiver s
)
SELECT format('  archive_mode: %s   archive_command: %s   archive_library: %s', archive_mode, cmd_state, lib_state)
       || E'\n' ||
       format('  archived files: %s (last success: %s)   failed attempts: %s (last failure: %s)',
              archived_count,
              coalesce(to_char(last_archived_time, 'YYYY-MM-DD HH24:MI TZ'), 'never'),
              failed_count,
              coalesce(to_char(last_failed_time, 'YYYY-MM-DD HH24:MI TZ'), 'never'))
       || E'\n' ||
       '  note: this only sees the built-in WAL archiver. A managed service or backup tool may take snapshots or base backups without it; only a test restore proves a backup works.'
FROM a;

-- 08 -------------------------------------------------------------------------
\echo
\echo --- 08 Data checksums ---
SELECT format('  data_checksums: %s   checksum failures in this database since reset: %s',
              current_setting('data_checksums'),
              CASE WHEN current_setting('data_checksums') = 'off' THEN 'not tracked while checksums are off'
                   ELSE (SELECT coalesce(checksum_failures, 0)::text FROM pg_stat_database WHERE datname = current_database()) END)
       || E'\n' ||
       '  note: checksums cannot be switched on while the server is running; pg_checksums runs with the server stopped, and PostgreSQL 18+ enables checksums for new clusters.'
FROM (SELECT 1) x;

-- 09 -------------------------------------------------------------------------
\echo
\echo --- 09 Invalid indexes ---
WITH bad AS (
  SELECT n.nspname, t.relname AS table_name, ci.relname AS index_name,
         i.indisvalid, i.indisready, n.nspname || '.' || ci.relname AS sortkey
  FROM pg_index i
  JOIN pg_class ci ON ci.oid = i.indexrelid
  JOIN pg_class t ON t.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = t.relnamespace
  WHERE (NOT i.indisvalid OR NOT i.indisready)
    AND ci.relkind <> 'I'  -- a partitioned index is invalid until every partition has its part
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
    AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index p
                    WHERE p.relid = i.indrelid AND p.datname = current_database())
)
SELECT coalesce(string_agg(format('  %s.%s  index %s  valid=%s ready=%s', nspname, table_name, index_name, indisvalid, indisready),
                           E'\n' ORDER BY sortkey), '  none found')
FROM (SELECT * FROM bad ORDER BY sortkey LIMIT 25) x;

-- 10 -------------------------------------------------------------------------
\echo
\echo --- 10 Duplicate indexes ---
WITH idx AS (
  SELECT i.indrelid, n.nspname, t.relname AS table_name, am.amname,
         ci.relname || CASE WHEN i.indisreplident THEN ' (replica identity, keep)'
                            WHEN EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid)
                            THEN ' (used by a constraint, keep)'
                            WHEN EXISTS (SELECT 1 FROM pg_inherits h WHERE h.inhrelid = i.indexrelid)
                            THEN ' (part of an index on the whole partitioned table, keep)'
                            ELSE '' END AS index_name,
         i.indkey::text AS k, i.indclass::text AS oc, i.indcollation::text AS co,
         concat_ws('|', i.indoption::text, ci.reloptions::text,
                   (SELECT string_agg(a.attnum || a.attoptions::text, ';' ORDER BY a.attnum)
                      FROM pg_attribute a WHERE a.attrelid = i.indexrelid)) AS opt,
         -- before PostgreSQL 17 the stored tree keeps text positions, which differ between equal indexes
         regexp_replace(coalesce(i.indexprs::text, ''), ':location -?[0-9]+', '', 'g') AS expr,
         regexp_replace(coalesce(i.indpred::text, ''), ':location -?[0-9]+', '', 'g') AS pred,
         i.indisunique, i.indisexclusion, i.indimmediate,
         coalesce(to_jsonb(i)->>'indnullsnotdistinct', '') AS nnd
  FROM pg_index i
  JOIN pg_class ci ON ci.oid = i.indexrelid
  JOIN pg_class t ON t.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = t.relnamespace
  JOIN pg_am am ON am.oid = ci.relam
  WHERE i.indisvalid AND i.indisready AND i.indislive
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
), g AS (
  SELECT nspname, table_name, nspname || '.' || table_name AS sortkey,
         array_to_string(array_agg(index_name ORDER BY index_name), ', ') AS names,
         count(*) AS n
  FROM idx
  GROUP BY indrelid, nspname, table_name, amname, k, oc, co, opt, expr, pred,
           indisunique, indisexclusion, indimmediate, nnd
  HAVING count(*) > 1
     AND bool_or(index_name NOT LIKE '%, keep)')  -- nothing to drop when all are needed
)
SELECT coalesce(string_agg(format('  %s.%s: %s identical indexes -> %s', nspname, table_name, n, names),
                           E'\n' ORDER BY sortkey), '  none found')
FROM (SELECT * FROM g ORDER BY sortkey LIMIT 25) x;
SELECT '  note: compared on access method, key columns, operator classes, collations, sort and storage options, expressions, predicate, uniqueness/exclusion and NULLS NOT DISTINCT; two indexes that differ in any of these are not treated as duplicates. Keep the ones marked "keep": a constraint or replication needs them.'::text;

-- 11 -------------------------------------------------------------------------
\echo
\echo --- 11 Large indexes never used since statistics reset ---
WITH d AS (
  SELECT stats_reset AS since
  FROM pg_stat_database WHERE datname = current_database()
), u AS (
  SELECT s.schemaname, s.relname, s.indexrelname,
         pg_relation_size(s.indexrelid) AS bytes,
         s.schemaname || '.' || s.relname || '.' || s.indexrelname AS sortkey
  FROM pg_stat_user_indexes s
  JOIN pg_index i ON i.indexrelid = s.indexrelid
  WHERE s.idx_scan = 0
    AND i.indisvalid AND i.indisready
    AND NOT i.indisunique AND NOT i.indisprimary AND NOT i.indisexclusion
    AND s.schemaname NOT LIKE 'pg_temp%'
    AND pg_relation_size(s.indexrelid) >= :'unused_index_mb'::bigint * 1048576
)
SELECT CASE WHEN pg_is_in_recovery()
            THEN '  not judged on a standby (in recovery): queries served by the primary are not counted here'
            ELSE coalesce(string_agg(format('  %s.%s  index %s  size %s MB  scans 0  stats since %s%s',
                                  schemaname, relname, indexrelname, round(bytes / 1048576.0),
                                  coalesce(to_char(d.since, 'YYYY-MM-DD HH24:MI'), :'no_reset'),
                                  CASE WHEN now() - coalesce(d.since, pg_postmaster_start_time()) < interval '7 days'
                                       THEN ' (may be young, wait at least a week)' ELSE '' END),
                           E'\n' ORDER BY bytes DESC), '  none found') END
FROM d, (SELECT * FROM u ORDER BY bytes DESC LIMIT 20) x;
WITH d AS (
  SELECT stats_reset AS since
  FROM pg_stat_database WHERE datname = current_database()
)
SELECT format('  statistics window: since %s; threshold %s MB; unique/primary/exclusion indexes are excluded because they enforce rules even when never scanned.',
              coalesce(to_char(d.since, 'YYYY-MM-DD HH24:MI TZ'), :'no_reset'), :'unused_index_mb')
       || E'\n' ||
       '  warning about replicas: these counters only count queries that ran on this server. Queries served by a physical replica or another node are not counted here; on a standby they do not include the primary workload.'
       || E'\n' ||
       '  counters start at zero when an index is created, so an index created after that date has only been measured since its creation.'
FROM d;

-- 12 -------------------------------------------------------------------------
\echo
\echo --- 12 Foreign keys without an index on the child columns ---
WITH fk AS (
  SELECT n.nspname, c.relname, con.conname, con.conkey, con.conrelid,
         pg_relation_size(con.conrelid) AS bytes,
         n.nspname || '.' || c.relname || '.' || con.conname AS sortkey,
         (SELECT string_agg(a.attname, ', ' ORDER BY u.ord)
            FROM unnest(con.conkey) WITH ORDINALITY u(attnum, ord)
            JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = u.attnum) AS cols
  FROM pg_constraint con
  JOIN pg_class c ON c.oid = con.conrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE con.contype = 'f'
    AND coalesce(to_jsonb(con)->>'conenforced', 'true') = 'true'
    AND c.relkind <> 'p'
    -- a key that points to a partitioned table is stored once more per partition
    AND NOT EXISTS (SELECT 1 FROM pg_constraint up
                    WHERE up.oid = con.conparentid AND up.conrelid = con.conrelid)
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
    AND pg_relation_size(con.conrelid) >= :'fk_index_min_mb'::bigint * 1048576
    AND NOT EXISTS (
      SELECT 1
      FROM pg_index i
      JOIN pg_class ic ON ic.oid = i.indexrelid
      JOIN pg_am am ON am.oid = ic.relam
      WHERE i.indrelid = con.conrelid
        AND i.indisvalid AND i.indisready
        -- WHERE col IS NOT NULL is fine: the foreign key lookup never asks for NULL
        AND (i.indpred IS NULL OR pg_get_expr(i.indpred, i.indrelid) IN
             (SELECT format('(%I IS NOT NULL)', a.attname) FROM pg_attribute a
              WHERE a.attrelid = con.conrelid AND a.attnum = ANY (con.conkey)
              UNION ALL
              SELECT '(' || string_agg(format('(%I IS NOT NULL)', a.attname), ' AND ' ORDER BY u.ord) || ')'
              FROM unnest(con.conkey) WITH ORDINALITY u(attnum, ord)
              JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = u.attnum))
        AND (
          (am.amname = 'btree' AND
           (SELECT array_agg(x::int ORDER BY x::int)
              FROM unnest((string_to_array(i.indkey::text, ' '))[1:array_length(con.conkey, 1)]) x)
           = (SELECT array_agg(k::int ORDER BY k::int) FROM unnest(con.conkey) k))
          OR
          (am.amname = 'hash' AND array_length(con.conkey, 1) = 1
           AND (string_to_array(i.indkey::text, ' '))[1] = con.conkey[1]::text)
        )
    )
)
SELECT coalesce(string_agg(format('  %s.%s  constraint %s (%s)  table size %s MB -> no usable index on the referencing columns',
                                  nspname, relname, conname, cols, round(bytes / 1048576.0)),
                           E'\n' ORDER BY bytes DESC), '  none found')
FROM (SELECT * FROM fk ORDER BY bytes DESC LIMIT 25) x;
SELECT format('  note: tables under %s MB are skipped because a sequential scan there is cheap; PostgreSQL does not create an index on the referencing side of a foreign key automatically.',
              :'fk_index_min_mb')::text;

-- 13 -------------------------------------------------------------------------
\echo
\echo --- 13 Tables without a primary key ---
WITH t AS (
  SELECT n.nspname, c.relname, greatest(c.reltuples::bigint, 0) AS approx_rows,
         pg_total_relation_size(c.oid) AS total_bytes,
         n.nspname || '.' || c.relname AS sortkey
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p')
    AND NOT c.relispartition
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_toast%'
    AND n.nspname NOT LIKE 'pg_temp%'
    AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisprimary)
    AND NOT EXISTS (SELECT 1 FROM pg_depend d
                    WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
)
SELECT coalesce(string_agg(format('  %s.%s  ~%s rows  total size %s MB',
                                  nspname, relname, approx_rows, round(total_bytes / 1048576.0, 1)),
                           E'\n' ORDER BY total_bytes DESC, sortkey), '  none found')
FROM (SELECT * FROM t ORDER BY total_bytes DESC, sortkey LIMIT 25) x;
SELECT '  note: row counts are estimates; partitions and extension-owned tables are left out.'::text;

-- 14 -------------------------------------------------------------------------
\echo
\echo --- 14 Sequences and integer primary keys near their limit ---
WITH seq AS (
  SELECT schemaname, sequencename, data_type::text AS data_type, last_value, max_value, min_value,
         increment_by, cycle,
         CASE WHEN last_value IS NULL THEN NULL
              WHEN increment_by > 0
                THEN (last_value::numeric - min_value::numeric)
                     / NULLIF(max_value::numeric - min_value::numeric, 0)
              WHEN increment_by < 0
                THEN (max_value::numeric - last_value::numeric)
                     / NULLIF(max_value::numeric - min_value::numeric, 0)
         END AS pct,
         '1:' || schemaname || '.' || sequencename AS sortkey
  FROM pg_sequences
  WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
    AND schemaname NOT LIKE 'pg_temp%'
), pk AS (
  SELECT n.nspname, c.relname, a.attname, a.atttypid,
         CASE a.atttypid WHEN 21 THEN 32767 ELSE 2147483647 END::numeric AS lim
  FROM pg_index i
  JOIN pg_class c ON c.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = i.indkey[0]
  WHERE i.indisprimary AND i.indisvalid AND i.indisready AND i.indnatts = 1
    AND a.atttypid IN (21, 23)  -- a bigint key does not run out by counting, and random ids look full
    AND NOT c.relispartition
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_temp%'
), pkstat AS (
  SELECT pk.*, s.most_common_vals::text AS mcv, s.histogram_bounds::text AS hb
  FROM pk
  LEFT JOIN pg_stats s
    ON s.schemaname = pk.nspname AND s.tablename = pk.relname AND s.attname = pk.attname
), pkmax AS (
  SELECT pkstat.*, m.approx_max
  FROM pkstat
  LEFT JOIN LATERAL (
    SELECT max(v)::numeric AS approx_max
    FROM (
      SELECT x::numeric AS v
        FROM unnest(string_to_array(nullif(btrim(pkstat.hb, '{}'), ''), ',')) AS x
      UNION ALL
      SELECT x::numeric AS v
        FROM unnest(string_to_array(nullif(btrim(pkstat.mcv, '{}'), ''), ',')) AS x
    ) z
  ) m ON true
), cand AS (
  SELECT 'sequence' AS kind, schemaname || '.' || sequencename AS name, data_type,
         pct, sortkey,
         format('  sequence %s.%s (%s): last value %s of limit %s (min %s, max %s) = %s%%%s',
                schemaname, sequencename, data_type, last_value,
                CASE WHEN increment_by > 0 THEN max_value ELSE min_value END,
                min_value, max_value,
                round(pct * 100, 1), CASE WHEN cycle THEN ' [cycle]' ELSE '' END) AS line
  FROM seq WHERE pct IS NOT NULL AND pct >= 0.70
  UNION ALL
  SELECT 'integer primary key', pkmax.nspname || '.' || pkmax.relname || '.' || pkmax.attname,
         format_type(pkmax.atttypid, NULL), pkmax.approx_max / pkmax.lim,
         '2:' || pkmax.nspname || '.' || pkmax.relname || '.' || pkmax.attname,
         format('  integer primary key %s.%s.%s (%s): largest value in planner statistics ~%s of max %s = %s%%',
                pkmax.nspname, pkmax.relname, pkmax.attname, format_type(pkmax.atttypid, NULL),
                trunc(pkmax.approx_max), trunc(pkmax.lim), round(pkmax.approx_max / pkmax.lim * 100, 1))
  FROM pkmax WHERE pkmax.approx_max IS NOT NULL AND pkmax.approx_max / pkmax.lim >= 0.70
)
SELECT coalesce(string_agg(line, E'\n' ORDER BY sortkey), '  none above 70% of their range')
FROM (SELECT * FROM cand ORDER BY pct DESC, sortkey LIMIT 20) x;
SELECT '  note: sequence last_value comes from pg_sequences (NULL without USAGE/SELECT privilege, or for an unlogged sequence on a standby). Sequence percentages are progress from the start bound to the limit bound (max for ascending, min for descending). Integer key maxima are approximated from planner statistics (pg_stats); run ANALYZE for fresh numbers. Tables this role cannot read, whose planner statistics are hidden by privileges or row-level security, or that were never analyzed appear only in the skipped list below; for a partitioned table, run ANALYZE on the parent.'
       || E'\n' ||
       '  thresholds: 70% LOOK, 90% FIX (a non-cycling sequence errors past its maximum; integer columns cannot hold larger values).'::text;
WITH h AS (
  SELECT n2.nspname || '.' || c.relname AS name
  FROM pg_sequence sq
  JOIN pg_class c ON c.oid = sq.seqrelid
  JOIN pg_namespace n2 ON n2.oid = c.relnamespace
  WHERE n2.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n2.nspname NOT LIKE 'pg_temp%'
    AND NOT has_sequence_privilege(sq.seqrelid, 'USAGE')
    AND NOT has_sequence_privilege(sq.seqrelid, 'SELECT')
), agg AS (SELECT count(*) AS n FROM h)
SELECT CASE WHEN agg.n = 0 THEN '  no sequence values hidden by privileges'
            ELSE format('  could not see last_value of %s sequence(s) because role %s lacks USAGE/SELECT privilege: %s%s',
                        agg.n, current_user,
                        coalesce((SELECT string_agg(name, ', ' ORDER BY name)
                                  FROM (SELECT name FROM h ORDER BY name LIMIT 10) z), ''),
                        CASE WHEN agg.n > 10 THEN ', ...' ELSE '' END) END
FROM agg;
WITH u AS (
  SELECT n2.nspname || '.' || c.relname AS name
  FROM pg_sequence sq
  JOIN pg_class c ON c.oid = sq.seqrelid
  JOIN pg_namespace n2 ON n2.oid = c.relnamespace
  WHERE pg_is_in_recovery() AND c.relpersistence = 'u'
    AND n2.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n2.nspname NOT LIKE 'pg_temp%'
)
SELECT CASE WHEN count(*) = 0 THEN '  no unlogged sequences hidden on a standby'
            ELSE '  unlogged sequences not readable on this standby (skipped): '
                 || string_agg(name, ', ' ORDER BY name) END
FROM u;
WITH pk AS (
  SELECT n.nspname, c.relname, a.attname
  FROM pg_index i
  JOIN pg_class c ON c.oid = i.indrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = i.indkey[0]
  WHERE i.indisprimary AND i.indisvalid AND i.indisready AND i.indnatts = 1
    AND a.atttypid IN (21, 23)  -- a bigint key does not run out by counting, and random ids look full
    AND NOT c.relispartition
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg_temp%'
)
SELECT '  integer primary keys with no planner statistics that show their largest id (skipped; not analyzed, only a row or two, no SELECT privilege, or row-level security hides them; for a partitioned table ANALYZE the parent): ' ||
       coalesce(string_agg(name, ', ' ORDER BY name) FILTER (WHERE nr <= 10), 'none')
       || CASE WHEN count(*) > 10 THEN format(' and %s more', count(*) - 10) ELSE '' END
FROM (SELECT nspname || '.' || relname || '.' || attname AS name,
             row_number() OVER (ORDER BY nspname || '.' || relname || '.' || attname) AS nr
      FROM pk
      WHERE NOT EXISTS (SELECT 1 FROM pg_stats s
                        WHERE s.schemaname = pk.nspname AND s.tablename = pk.relname AND s.attname = pk.attname
                          AND coalesce(s.histogram_bounds::text, s.most_common_vals::text) IS NOT NULL)) q;

-- 15 -------------------------------------------------------------------------
\echo
\echo --- 15 Collation versions ---
\if :sv_ge15
SELECT CASE WHEN datcollversion IS NULL
            THEN format('  database %s: collation version not recorded (locale %s); named collations with a recorded version are still checked', datname, datcollate)
            ELSE format('  database %s: recorded collation version %s, system reports %s',
                        datname, datcollversion, coalesce(pg_database_collation_actual_version(oid), 'unknown')) END
FROM pg_database WHERE datname = current_database();
WITH c AS (
  SELECT n.nspname, co.collname, co.collversion AS recorded,
         pg_collation_actual_version(co.oid) AS actual,
         n.nspname || '.' || co.collname AS sortkey
  FROM pg_collation co
  JOIN pg_namespace n ON n.oid = co.collnamespace
  WHERE co.collversion IS NOT NULL
    AND co.collversion IS DISTINCT FROM pg_collation_actual_version(co.oid)
    AND EXISTS (SELECT 1 FROM pg_index i WHERE co.oid = ANY (i.indcollation::oid[]))
)
SELECT coalesce(string_agg(format('  mismatch: %s.%s recorded %s, system has %s', nspname, collname, recorded, actual),
                           E'\n' ORDER BY sortkey), '  no named collation mismatch among the collations your indexes use')
FROM (SELECT * FROM c ORDER BY sortkey LIMIT 20) x;
\else
SELECT format('  database %s: database-level collation version is not recorded on PostgreSQL %s (only named collations with a recorded version are checked)',
              current_database(), current_setting('server_version'))::text;
WITH c AS (
  SELECT n.nspname, co.collname, co.collversion AS recorded,
         pg_collation_actual_version(co.oid) AS actual,
         n.nspname || '.' || co.collname AS sortkey
  FROM pg_collation co
  JOIN pg_namespace n ON n.oid = co.collnamespace
  WHERE co.collversion IS NOT NULL
    AND co.collversion IS DISTINCT FROM pg_collation_actual_version(co.oid)
    AND EXISTS (SELECT 1 FROM pg_index i WHERE co.oid = ANY (i.indcollation::oid[]))
)
SELECT coalesce(string_agg(format('  mismatch: %s.%s recorded %s, system has %s', nspname, collname, recorded, actual),
                           E'\n' ORDER BY sortkey), '  no named collation mismatch among the collations your indexes use')
FROM (SELECT * FROM c ORDER BY sortkey LIMIT 20) x;
\endif
SELECT '  note: a mismatch appears after an operating system or collation library upgrade; rebuild affected text indexes (REINDEX) first, then run ALTER DATABASE ... REFRESH COLLATION VERSION or ALTER COLLATION ... REFRESH VERSION.'::text;

-- 16 -------------------------------------------------------------------------
\echo
\echo --- 16 Extensions and PostGIS ---
SELECT CASE WHEN count(*) = 0 THEN '  PostGIS: not installed in this database.'
            ELSE '  PostGIS: ' || string_agg(format('%s %s%s', e.extname, e.extversion,
                     CASE WHEN a.default_version IS NOT NULL AND e.extversion <> a.default_version
                          THEN format(' (packaged %s; if that is newer, upgrade with postgis_extensions_upgrade())', a.default_version)
                          WHEN a.default_version IS NULL THEN ' (packaging files missing)'
                          ELSE ' (current)' END), ', ' ORDER BY e.extname) END
FROM pg_extension e
LEFT JOIN pg_available_extensions a ON a.name = e.extname
WHERE e.extname = 'postgis' OR e.extname LIKE 'postgis\_%' ESCAPE '\'
   OR e.extname IN ('address_standardizer', 'address_standardizer_data_us');
SELECT coalesce(string_agg(format('  %s: installed %s, packaged %s', e.extname, e.extversion,
                                  coalesce(a.default_version, 'missing')),
                           E'\n' ORDER BY e.extname),
                '  no other extension differs from the packaged version')
FROM pg_extension e
LEFT JOIN pg_available_extensions a ON a.name = e.extname
WHERE NOT (e.extname = 'postgis' OR e.extname LIKE 'postgis\_%' ESCAPE '\'
           OR e.extname IN ('address_standardizer', 'address_standardizer_data_us'))
  AND (a.default_version IS NULL OR e.extversion <> a.default_version);
SELECT '  note: this lists extensions in the current database only; update an extension with ALTER EXTENSION ... UPDATE after reading its release notes, and upgrade PostGIS first when upgrading PostgreSQL.'::text;

-- 17 -------------------------------------------------------------------------
\echo
\echo --- 17 Settings ---
WITH s AS (
  SELECT max(setting) FILTER (WHERE name = 'fsync') AS fsync,
         max(setting) FILTER (WHERE name = 'full_page_writes') AS fpw,
         max(setting) FILTER (WHERE name = 'autovacuum') AS autovac,
         max(setting) FILTER (WHERE name = 'track_counts') AS track,
         max(setting) FILTER (WHERE name = 'shared_buffers')::bigint AS sbuf
  FROM pg_settings
  WHERE name IN ('fsync', 'full_page_writes', 'autovacuum', 'track_counts', 'shared_buffers')
), d AS (SELECT pg_database_size(current_database()) AS dbsize)
SELECT format('  fsync=%s  full_page_writes=%s  autovacuum=%s  track_counts=%s  shared_buffers=%s MB  database size=%s MB',
              fsync, fpw, autovac, track, round(sbuf * 8 / 1024.0, 1), round(dbsize / 1048576.0, 1))
FROM s CROSS JOIN d;
WITH s AS (
  SELECT max(setting) FILTER (WHERE name = 'fsync') AS fsync,
         max(setting) FILTER (WHERE name = 'full_page_writes') AS fpw,
         max(setting) FILTER (WHERE name = 'autovacuum') AS autovac,
         max(setting) FILTER (WHERE name = 'track_counts') AS track,
         max(setting) FILTER (WHERE name = 'shared_buffers')::bigint AS sbuf
  FROM pg_settings
  WHERE name IN ('fsync', 'full_page_writes', 'autovacuum', 'track_counts', 'shared_buffers')
), d AS (SELECT pg_database_size(current_database()) AS dbsize)
SELECT coalesce(string_agg(line, E'\n' ORDER BY ord), '  no unsafe settings found')
FROM (
  SELECT 1 AS ord, '  fsync is off: a crash or power loss can leave the database unrecoverable; turn it on unless the data can be recreated.' AS line FROM s WHERE fsync = 'off' AND current_setting('neon.tenant_id', true) IS NULL
  UNION ALL
  SELECT 2, '  full_page_writes is off: a crash during a write can damage pages; turn it on unless storage guarantees atomic page writes.' FROM s WHERE fpw = 'off' AND current_setting('neon.tenant_id', true) IS NULL
  UNION ALL
  SELECT 3, '  autovacuum is off: dead rows accumulate and transaction IDs stop being frozen; turn it on.' FROM s WHERE autovac = 'off'
  UNION ALL
  SELECT 4, '  track_counts is off: autovacuum and the statistics views get no activity data; turn it on.' FROM s WHERE track = 'off'
  UNION ALL
  SELECT 5, format('  shared_buffers is the 128 MB default while the database is %s MB; on a dedicated server a starting point of about 25%% of RAM is common.', round(d.dbsize / 1048576.0, 1))
  FROM s CROSS JOIN d WHERE sbuf = 16384 AND d.dbsize >= :'large_db_gb'::numeric * 1073741824
) x;

-- 18 -------------------------------------------------------------------------
\echo
\echo --- 18 Cache, WAL, checkpoints and I/O ---
WITH d AS (
  SELECT stats_reset AS since,
         blks_read, blks_hit
  FROM pg_stat_database WHERE datname = current_database()
)
SELECT format('  shared-buffer hits: %s of %s block requests (%s%%) since %s; blks_read=%s blks_hit=%s',
              blks_hit, blks_read + blks_hit,
              CASE WHEN blks_read + blks_hit > 0 THEN round(100.0 * blks_hit / (blks_read + blks_hit), 1) ELSE 0 END,
              coalesce(to_char(since, 'YYYY-MM-DD HH24:MI TZ'), :'no_reset'), blks_read, blks_hit)
FROM d;
SELECT '  note: cache hit ratio counts PostgreSQL shared buffers only, not the operating system cache; it is not a score and resets with the statistics.'::text;
\if :sv_ge18
SELECT format('  WAL: records=%s full-page-images=%s bytes=%s buffers_full=%s',
              wal_records, wal_fpi, wal_bytes, wal_buffers_full)
FROM pg_stat_wal;
\else
\if :sv_ge14
SELECT format('  WAL: records=%s full-page-images=%s bytes=%s wal_write=%s wal_sync=%s write_ms=%s sync_ms=%s',
              wal_records, wal_fpi, wal_bytes, wal_write, wal_sync,
              round(wal_write_time::numeric, 1), round(wal_sync_time::numeric, 1))
FROM pg_stat_wal;
\else
SELECT '  WAL: pg_stat_wal is not available before PostgreSQL 14'::text;
\endif
\endif
\if :sv_ge17
SELECT format('  checkpoints: %s timed, %s requested; buffers written by checkpointer: %s; checkpointer write time %s ms, sync time %s ms; bgwriter cleaned %s buffers (maxwritten_clean %s), allocated %s buffers',
              c.num_timed, c.num_requested, c.buffers_written,
              round(c.write_time::numeric, 1), round(c.sync_time::numeric, 1),
              b.buffers_clean, b.maxwritten_clean, b.buffers_alloc)
FROM pg_stat_checkpointer c CROSS JOIN pg_stat_bgwriter b;
\else
SELECT format('  checkpoints: %s timed, %s requested; buffers written: checkpoint %s, backend %s, clean %s; checkpoint write time %s ms, sync time %s ms; bgwriter maxwritten_clean %s, allocated %s buffers',
              checkpoints_timed, checkpoints_req, buffers_checkpoint, buffers_backend,
              buffers_clean, round(checkpoint_write_time::numeric, 1), round(checkpoint_sync_time::numeric, 1),
              maxwritten_clean, buffers_alloc)
FROM pg_stat_bgwriter;
\endif
\if :sv_ge16
SELECT format('  pg_stat_io totals: reads=%s writes=%s hits=%s evictions=%s fsyncs=%s (cluster-wide, since %s)',
              coalesce(sum(reads), 0), coalesce(sum(writes), 0), coalesce(sum(hits), 0),
              coalesce(sum(evictions), 0), coalesce(sum(fsyncs), 0),
              to_char(max(stats_reset), 'YYYY-MM-DD HH24:MI'))
FROM pg_stat_io;
\else
SELECT '  pg_stat_io: not available before PostgreSQL 16'::text;
\endif

-- 19 -------------------------------------------------------------------------
\echo
\echo --- 19 Connections ---
WITH cfg AS (
  SELECT current_setting('max_connections')::int AS maxc,
         current_setting('superuser_reserved_connections')::int
           + coalesce(current_setting('reserved_connections', true)::int, 0)
           -- RDS and Aurora up to 15 have their own name for it
           + coalesce(nullif(current_setting('rds.rds_superuser_reserved_connections', true), '')::int, 0) AS reserved
), n AS (
  SELECT CASE WHEN :'can_see_all'::boolean
              THEN (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend')
              ELSE (SELECT coalesce(sum(numbackends), 0) FROM pg_stat_database) END AS used
)
SELECT format('  connections in use: %s   max_connections: %s   reserved: %s   usable slots: %s (%s%%)',
              n.used, cfg.maxc, cfg.reserved, greatest(cfg.maxc - cfg.reserved, 1),
              round(100.0 * n.used / greatest(cfg.maxc - cfg.reserved, 1), 1))
       || E'\n' ||
       CASE WHEN :'can_see_all'::boolean
            THEN '  counted from pg_stat_activity (client backends).'
            ELSE '  counted from pg_stat_database.numbackends because this role cannot see other sessions in pg_stat_activity; this estimate can include database background workers.' END
FROM cfg CROSS JOIN n;

-- 20 -------------------------------------------------------------------------
\echo
\echo --- 20 Temporary files ---
SELECT format('  temp files: %s file(s), %s MB written since %s',
              temp_files, round(temp_bytes / 1048576.0, 1),
              coalesce(to_char(stats_reset, 'YYYY-MM-DD HH24:MI TZ'), :'no_reset'))
FROM pg_stat_database WHERE datname = current_database();
SELECT '  note: all temporary files are counted regardless of log_temp_files, including sorts, hash joins and maintenance commands such as CREATE INDEX or VACUUM.'::text;

-- 21 -------------------------------------------------------------------------
\echo
\echo --- 21 Deadlocks ---
SELECT format('  deadlocks: %s since %s',
              deadlocks,
              coalesce(to_char(stats_reset, 'YYYY-MM-DD HH24:MI TZ'), :'no_reset'))
FROM pg_stat_database WHERE datname = current_database();
SELECT '  note: a deadlock is two transactions each waiting for a lock the other holds; PostgreSQL detects it and cancels one of them. Frequent deadlocks mean transactions lock rows in different orders.'::text;

\echo
\echo ===============================================================================
\echo end of report
\echo ===============================================================================

COMMIT;
\set QUIET 0
