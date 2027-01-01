#!/usr/bin/env python3
"""End-to-end tests for pg_ok_look_fix.sql.

Starts temporary PostgreSQL servers (one at a time), makes each problem on
purpose in its own database, runs:

    psql -X [-v name=value ...] -f pg_ok_look_fix.sql "<connection>"

and asserts the expected summary line and details show up. Also asserts that
a fresh database shows no FIX (except the honest "end of support" FIX on
PostgreSQL 12 and 14, which really are end-of-life in the embedded release
list dated 2026-12-23).

Servers:
  * PostgreSQL 16.2 from the Python package pgserver (if importable).
  * Any extracted zonky embedded-postgres binaries under PG_BIN_ROOT
    (default /tmp/pg-binaries), directories named x<version>/ with
    bin/initdb, bin/pg_ctl and bin/postgres.  We downloaded 12.22.0, 14.25.0,
    16.16.0, 17.12.0, 18.7.0 and 19.0.0 there.

Usage:  .venv/bin/python test_ok_look_fix.py [server-label ...]
        e.g. .venv/bin/python test_ok_look_fix.py 19.0.0 pgserver16.2

Requires: psql on PATH, psycopg (v3), and optionally pgserver.
Before every server start the script checks /proc/meminfo: if less than 3 GB
is available it stops with an error instead of starting the server.
"""
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import psycopg

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "pg_ok_look_fix.sql"
PSQL = shutil.which("psql") or "psql"
BIN_ROOT = Path(os.environ.get("PG_BIN_ROOT", "/tmp/pg-binaries"))
TMP_ROOT = Path(os.environ.get("PG_TEST_TMP", "/tmp/pg-ok-look-fix-tests"))
PORT = int(os.environ.get("PG_TEST_PORT", "55440"))
MEM_MIN_KB = 3 * 1024 * 1024

LABELS = [
    "Version", "Transaction IDs", "Autovacuum", "Transactions",
    "Prepared txns", "Replication slots", "WAL archiving", "Data checksums",
    "Invalid indexes", "Duplicate idxs", "Unused indexes", "FK indexes",
    "Primary keys", "ID limits", "Collations", "Extensions", "Settings",
    "Cache / I/O", "Connections", "Temp files", "Deadlocks",
]

RESULTS = []  # (server_label, test_name, status, note)


class Failure(AssertionError):
    pass


def check(cond, msg):
    if not cond:
        raise Failure(msg)


def record(server_label, test_name, status, note=""):
    RESULTS.append((server_label, test_name, status, note))
    line = f"  [{status}] {test_name}"
    if note:
        line += f" - {note}"
    print(line, flush=True)


def mem_available_kb():
    with open("/proc/meminfo") as f:
        for line in f:
            if line.startswith("MemAvailable:"):
                return int(line.split()[1])
    return 0


def require_memory(what):
    kb = mem_available_kb()
    if kb < MEM_MIN_KB:
        raise SystemExit(
            f"STOP: only {kb // 1024} MB of memory available (< 3 GB); not starting {what}"
        )


# ---------------------------------------------------------------------------
# Server helpers
# ---------------------------------------------------------------------------
class ZonkyServer:
    kind = "zonky"

    def __init__(self, version):
        self.version = version
        self.label = version
        self.bin = BIN_ROOT / f"x{version}"
        self.root = None
        self.conf_extra = ""
        tag = version.replace(".", "_")
        self.work_root = TMP_ROOT / f"z{tag}"
        self.port = PORT
        self._env = None

    def _make_env(self):
        env = os.environ.copy()
        lib = str(self.bin / "lib")
        env["LD_LIBRARY_PATH"] = lib + (":" + env["LD_LIBRARY_PATH"] if env.get("LD_LIBRARY_PATH") else "")
        return env

    def conninfo(self, db="postgres", user="postgres"):
        return f"host={self.work_root} port={self.port} user={user} dbname={db}"

    def _write_conf(self):
        base = (
            f"port = {self.port}\n"
            f"unix_socket_directories = '{self.work_root}'\n"
            "listen_addresses = ''\n"
            "shared_buffers = 16MB\n"
            "max_connections = 50\n"
            "max_prepared_transactions = 10\n"
            "autovacuum_freeze_max_age = 100000\n"
            "fsync = on\n"
            "logging_collector = off\n"
        )
        (self.work_root / "postgresql.conf").write_text(base + self.conf_extra + "\n")

    def init(self, extra_conf=""):
        self.conf_extra = extra_conf
        shutil.rmtree(self.work_root, ignore_errors=True)
        self.work_root.mkdir(parents=True)
        self._env = self._make_env()
        subprocess.run(
            [str(self.bin / "bin" / "initdb"), "-D", str(self.work_root),
             "-U", "postgres", "--auth=trust", "-E", "UTF8", "--locale=C", "--no-sync"],
            env=self._env, check=True, capture_output=True, text=True, timeout=120,
        )
        self._write_conf()

    def reconfigure(self, extra_conf):
        self.conf_extra = extra_conf
        self._write_conf()

    def start(self):
        require_memory(f"PostgreSQL {self.version}")
        subprocess.run(
            [str(self.bin / "bin" / "pg_ctl"), "-D", str(self.work_root),
             "-l", str(self.work_root / "server.log"), "-w", "-t", "30", "start"],
            env=self._env, check=True, capture_output=True, text=True, timeout=60,
        )

    def stop(self, mode="immediate"):
        if self.work_root is None or not (self.work_root / "postmaster.pid").exists():
            return
        subprocess.run(
            [str(self.bin / "bin" / "pg_ctl"), "-D", str(self.work_root), "-m", mode, "-w", "stop"],
            env=self._env, capture_output=True, text=True, timeout=60,
        )

    def destroy(self):
        try:
            self.stop()
        finally:
            shutil.rmtree(self.work_root, ignore_errors=True)


class PgserverServer:
    kind = "pgserver"
    label = "pgserver16.2"

    def __init__(self, root):
        import pgserver  # noqa: F401

        require_memory("pgserver PostgreSQL 16.2")
        self.root = Path(root)
        shutil.rmtree(self.root, ignore_errors=True)
        self.srv = pgserver.get_server(str(self.root), cleanup_mode="delete")
        self.uri = self.srv.get_uri()
        self.version = "16.2"
        m = re.search(r"host=([^&]+)", self.uri)
        self.socket_dir = m.group(1) if m else str(self.root)

    def conninfo(self, db="postgres", user="postgres"):
        return f"postgresql://{user}@/{db}?host={self.socket_dir}"

    def destroy(self):
        try:
            self.srv.cleanup()
        finally:
            shutil.rmtree(self.root, ignore_errors=True)


def tool16(name):
    """A PostgreSQL 16 command line tool (the zonky archives only hold the server)."""
    places = [Path("/usr/lib/postgresql/16/bin")]
    try:
        import pgserver
        places.append(Path(pgserver.__file__).parent / "pginstall" / "bin")
    except ImportError:
        pass
    return next((str(d / name) for d in places if (d / name).exists()), None)


def server_version_num(server):
    with psycopg.connect(server.conninfo(), autocommit=True) as c:
        return c.execute("SELECT current_setting('server_version_num')::int").fetchone()[0]


def admin_conn(server, db="postgres"):
    return psycopg.connect(server.conninfo(db), autocommit=True)


def new_db(server, name, owner=None):
    with admin_conn(server) as c:
        c.execute(f'DROP DATABASE IF EXISTS "{name}"')
        if owner:
            c.execute(f'CREATE DATABASE "{name}" OWNER "{owner}"')
        else:
            c.execute(f'CREATE DATABASE "{name}"')


def drop_db(server, name):
    try:
        with admin_conn(server) as c:
            c.execute(f'DROP DATABASE IF EXISTS "{name}"')
    except Exception:
        pass


def setup_db(server, db, statements):
    with psycopg.connect(server.conninfo(db), autocommit=True) as c:
        for s in statements:
            c.execute(s)


def poll(server, db, sql, cond=lambda v: bool(v), timeout=15):
    t0 = time.time()
    last = None
    while time.time() - t0 < timeout:
        try:
            with psycopg.connect(server.conninfo(db), autocommit=True) as c:
                last = c.execute(sql).fetchone()[0]
                if cond(last):
                    return last
        except Exception as e:  # connection still starting etc.
            last = e
        time.sleep(0.2)
    raise Failure(f"timeout waiting for {sql!r}; last={last!r}")


def run_file(server, db="postgres", user="postgres", variables=None, timeout=90):
    cmd = [PSQL, "-X"]
    for k, v in (variables or {}).items():
        cmd += ["-v", f"{k}={v}"]
    cmd += ["-f", str(SCRIPT), server.conninfo(db, user)]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    return r.returncode, r.stdout, r.stderr


def parse_summary(out):
    lines = out.splitlines()
    i0 = next((i for i, l in enumerate(lines) if l.startswith("SUMMARY")), None)
    i1 = next((i for i, l in enumerate(lines) if l.strip() == "DETAILS"), None)
    check(i0 is not None and i1 is not None and i0 < i1, "SUMMARY/DETAILS not found")
    res = []
    for l in lines[i0 + 1:i1]:
        if l.startswith("["):
            check(len(l) >= 26, f"short summary line: {l!r}")
            res.append((l[7:25].strip(), l[1:5].strip(), l[26:]))
    return res


def assert_clean(rc, out, err):
    check(rc == 0, f"psql exit code {rc}; stderr={err[:500]!r}")
    bad_err = [l for l in err.splitlines() if l.strip() and
               not l.lstrip().startswith(("WARNING:", "NOTICE:"))]
    check(not bad_err, f"unexpected stderr: {err[:500]!r}")
    check("ERROR:" not in out and "FATAL:" not in out,
          f"SQL error in output: {out[:800]!r}")
    check("checked 2026-12-23" in out, "release list date missing from output")
    check("visibility:" in out, "visibility line missing")
    # ICU collation versions look like 153.80.32.1, so skip the collation
    # section and summary line when scanning for IPv4 addresses.
    ip_scan = re.sub(r"(?ms)^--- 15 .*?(?=^--- |^===)", "", out)
    ip_scan = "\n".join(l for l in ip_scan.splitlines()
                         if not l.startswith(("[OK  ] Collations", "[LOOK] Collations", "[FIX ] Collations")))
    m = re.search(r"\b(?:\d{1,3}\.){3}\d{1,3}\b", ip_scan)
    check(not m, f"output looks like it contains an IPv4 address: {m.group(0) if m else ''}")
    check("SCRAM-SHA-256$" not in out, "output contains a SCRAM password hash")
    sm = parse_summary(out)
    labels = [x[0] for x in sm]
    check(labels == LABELS, f"summary labels mismatch: {labels}")
    for label, status, _msg in sm:
        check(status in ("OK", "LOOK", "FIX"), f"bad status {status!r} for {label}")
    return sm


def summary_map(sm):
    return {label: (st, msg) for label, st, msg in sm}


def expect(sm, label, status, *needles):
    st, msg = summary_map(sm)[label]
    check(st == status, f"{label}: expected {status}, got {st}: {msg}")
    for n in needles:
        check(n in msg, f"{label}: message missing {n!r}: {msg}")
    return msg


def section(out, num):
    marker = f"--- {num:02d} "
    start = out.find(marker)
    check(start >= 0, f"details section {num:02d} missing")
    nxt = out.find("\n--- ", start + 5)
    end = nxt if nxt >= 0 else out.find("\n====", start)
    return out[start:end if end >= 0 else len(out)]


def clean_run(server, db="postgres", user="postgres", variables=None):
    rc, out, err = run_file(server, db, user, variables)
    sm = assert_clean(rc, out, err)
    return out, sm


# ---------------------------------------------------------------------------
# Per-version tests
# ---------------------------------------------------------------------------
def test_fresh(server, sv):
    out, sm = clean_run(server, "postgres")
    smap = summary_map(sm)
    check(out.index("SUMMARY") < out.index("DETAILS"), "SUMMARY must come before DETAILS")
    check("mode: primary" in out, "mode line missing")
    check("PostgreSQL " in out, "version line missing")
    fixes = [(l, m) for l, (s, m) in smap.items() if s == "FIX"]
    if sv < 150000:  # 12, 14 in our matrix: really end-of-life on 2026-12-23
        expect(sm, "Version", "FIX", "reached end of support")
        check([l for l, _ in fixes] == ["Version"], f"fresh database has unexpected FIX: {fixes}")
    else:
        st, msg = smap["Version"]
        check(not fixes, f"fresh database must show no FIX: {fixes}")
        if server.kind == "pgserver" and server.version == "16.2":
            expect(sm, "Version", "LOOK", "16.16")
        else:
            expect(sm, "Version", "OK", "newest update")
    expect(sm, "WAL archiving", "LOOK", "archiving is off", "only a test restore proves it")
    if sv >= 180000:
        expect(sm, "Data checksums", "OK")
    else:
        expect(sm, "Data checksums", "LOOK", "Data checksums are off")
    for label in ("Transaction IDs", "Autovacuum", "Transactions", "Prepared txns",
                  "Replication slots", "Invalid indexes", "Duplicate idxs",
                  "Unused indexes", "FK indexes", "Primary keys", "ID limits",
                  "Collations", "Extensions", "Settings", "Cache / I/O",
                  "Connections", "Temp files", "Deadlocks"):
        check(smap[label][0] == "OK", f"fresh {label}: {smap[label]}")
    if sv >= 150000:  # stats_reset stays empty there until somebody resets
        expect(sm, "Deadlocks", "OK", "date not recorded, server started 20")
    else:
        # filled by the first session that ends, so a server seconds old may not have it yet
        check(re.search(r"since 20\d\d-\d\d-\d\d\.|date not recorded", smap["Deadlocks"][1]),
              smap["Deadlocks"][1])
    s = section(out, 1)
    check("newest minor in this branch" in s and "2026-12-23" in s, "version details incomplete")
    # version-specific catalog branches produce their lines
    check("pg_stat_io" in out, "pg_stat_io line missing")
    check("PostGIS:" in out, "PostGIS line missing")
    return "21 checks, no false FIX"


def test_plain_role(server, sv):
    db = "plain_role_db"
    new_db(server, db)
    try:
        with admin_conn(server) as c:
            c.execute("DROP ROLE IF EXISTS plain")
            c.execute("CREATE ROLE plain LOGIN")
        setup_db(server, db, [
            "CREATE TABLE secret_t(id int PRIMARY KEY, note text)",
            "INSERT INTO secret_t VALUES (1, 'TOP_SECRET_PAYLOAD_XYZ')",
            "REVOKE ALL ON TABLE secret_t FROM PUBLIC",
            "CREATE SEQUENCE hidden_seq AS integer",
            "SELECT setval('hidden_seq', 2000000000)",
        ])
        out, sm = clean_run(server, db, user="plain")
        check("visibility: limited" in out, "plain visibility line missing")
        check("pg_monitor" in out, "pg_monitor hint missing")
        expect(sm, "Transactions", "LOOK", "could not see", "pg_monitor")
        check("could not see other sessions" in section(out, 4), "details missing visibility note")
        check("TOP_SECRET_PAYLOAD_XYZ" not in out, "user table data leaked")
        check("(not shown; pass -v show_queries=1)" in section(out, 4) or
              "could not see other sessions" in section(out, 4), "query visibility note missing")
        check("counted from pg_stat_database.numbackends" in section(out, 19),
              "plain connections estimate note missing")
        idmsg = summary_map(sm)["ID limits"][1]
        check("could not be read" in idmsg, "plain ID limits should state hidden sequence values")
        s14 = section(out, 14)
        check("could not see last_value of 1 sequence" in s14 and "hidden_seq" in s14,
              "plain sequence visibility note missing")
        check("secret_t.id" in s14 and "no planner statistics" in s14,
              "unreadable table should appear in skipped list")
        fixes = [l for l, (s, _m) in summary_map(sm).items() if s == "FIX"]
        if sv < 150000:
            check(fixes == ["Version"], f"plain fresh unexpected FIX: {fixes}")
        else:
            check(not fixes, f"plain fresh unexpected FIX: {fixes}")
        return "clear 'could not see' lines, no crash, no leaked row data"
    finally:
        drop_db(server, db)



def test_monitor_role(server, sv):
    db = "monitor_role_db"
    new_db(server, db)
    conn = None
    try:
        with admin_conn(server) as c:
            c.execute("DROP ROLE IF EXISTS monitor")
            c.execute("CREATE ROLE monitor LOGIN")
            c.execute("GRANT pg_monitor TO monitor")
        marker = "monitor_marker_qwerty456"
        conn = psycopg.connect(server.conninfo(db), autocommit=False)
        conn.execute(f"SELECT 42 AS answer /* {marker} */").fetchone()
        out, sm = clean_run(server, db, user="monitor", variables={"idle_tx_minutes": 0})
        check("visibility: full" in out, "pg_monitor role should get full visibility")
        expect(sm, "Transactions", "LOOK", "idle in transaction")
        check(marker not in out, "query text leaked without show_queries")
        check("counted from pg_stat_activity" in section(out, 19),
              "pg_monitor connections should come from pg_stat_activity")
        out, sm = clean_run(server, db, user="monitor",
                            variables={"idle_tx_minutes": 0, "show_queries": 1})
        expect(sm, "Transactions", "LOOK", "idle in transaction")
        check(marker in section(out, 4), "pg_monitor with show_queries=1 should see query text")
        with admin_conn(server) as c:
            c.execute("DROP ROLE IF EXISTS noinh")
            c.execute("CREATE ROLE noinh LOGIN NOINHERIT")
            c.execute("GRANT pg_monitor TO noinh")
        out, sm = clean_run(server, db, user="noinh", variables={"idle_tx_minutes": 0})
        check("visibility: limited" in out, "NOINHERIT member cannot see sessions, yet got full visibility")
        expect(sm, "Transactions", "LOOK", "could not see")
        return "pg_monitor sees other sessions, no superuser needed; NOINHERIT member told it is blind"
    finally:
        if conn is not None:
            conn.close()
        drop_db(server, db)


def test_invalid_index(server):
    db = "fix_invalid"
    new_db(server, db)
    try:
        with psycopg.connect(server.conninfo(db), autocommit=True) as c:
            c.execute("CREATE TABLE t_inv(id int PRIMARY KEY, v int)")
            c.execute("INSERT INTO t_inv SELECT g, g % 5 FROM generate_series(1, 100) g")
            try:
                c.execute("CREATE UNIQUE INDEX CONCURRENTLY idx_bad ON t_inv(v)")
                raise Failure("expected unique index build to fail")
            except psycopg.Error:
                pass
            n = c.execute(
                "SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid "
                "WHERE c.relname='idx_bad' AND NOT i.indisvalid").fetchone()[0]
            check(n == 1, "fixture did not leave an invalid index")
            # first step of the documented way to index a partitioned table: not broken
            c.execute("CREATE TABLE a_part(id int, d int) PARTITION BY RANGE (id)")
            c.execute("CREATE TABLE a_part1 PARTITION OF a_part FOR VALUES FROM (0) TO (9)")
            c.execute("CREATE INDEX a_part_d ON ONLY a_part(d)")
        out, sm = clean_run(server, db)
        msg = expect(sm, "Invalid indexes", "FIX", "idx_bad", "public.t_inv", "_ccnew")
        check("more)" not in msg and "a_part_d" not in section(out, 9),
              "unfinished partitioned index called invalid")
        check("idx_bad" in section(out, 9) and "valid=f" in section(out, 9),
              "invalid index not in details")
        return "invalid index detected (FIX)"
    finally:
        drop_db(server, db)


def test_duplicate_indexes(server):
    db = "fix_dup"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE dup_t(id int PRIMARY KEY, a int, b text)",
            "INSERT INTO dup_t SELECT g, g, 'x' FROM generate_series(1, 20) g",
            "CREATE INDEX idx_dup_one ON dup_t(a)",
            "CREATE INDEX idx_dup_two ON dup_t(a)",
            # not exact duplicates: a unique PK index plus a plain index on the same column
            "CREATE TABLE exact_t(id int PRIMARY KEY, a int)",
            "INSERT INTO exact_t VALUES (1, 1)",
            "CREATE INDEX idx_exact_not_unique ON exact_t(id)",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "Duplicate idxs", "LOOK", "idx_dup_one", "idx_dup_two")
        s = section(out, 10)
        check("public.dup_t" in s and "idx_dup_one" in s and "idx_dup_two" in s,
              "duplicate index not in details")
        check("public.exact_t" not in s and "idx_exact_not_unique" not in s,
              "unique + non-unique index on the same column must not be called exact duplicates")
        setup_db(server, db, [
            "DROP TABLE dup_t",
            # dropping the replica identity would stop UPDATE and DELETE on a published table
            "CREATE TABLE rep_t(id int NOT NULL, n int UNIQUE)",
            "CREATE UNIQUE INDEX rep_a ON rep_t(id)",
            "CREATE UNIQUE INDEX rep_b ON rep_t(id)",
            "ALTER TABLE rep_t REPLICA IDENTITY USING INDEX rep_a",
            "CREATE UNIQUE INDEX rep_n ON rep_t(n)",
            # same expression and predicate, names of a different length
            "CREATE TABLE ex_t(id int PRIMARY KEY, v text, n int)",
            "CREATE INDEX ex_1 ON ex_t(lower(v)) WHERE n > 0",
            "CREATE INDEX ex_two_longer_name ON ex_t(lower(v)) WHERE n > 0",
            # other storage options: not the same index
            "CREATE TABLE brin_t(id int PRIMARY KEY, v int)",
            "CREATE INDEX brin_4 ON brin_t USING brin(v) WITH (pages_per_range = 4)",
            "CREATE INDEX brin_128 ON brin_t USING brin(v) WITH (pages_per_range = 128)",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "Duplicate idxs", "LOOK", "ex_1, ex_two_longer_name", "never one marked")
        s = section(out, 10)
        check("rep_a (replica identity, keep), rep_b" in s, "replica identity not marked")
        check("rep_t_n_key (used by a constraint, keep)" in s and "rep_n" in s, "constraint index not marked")
        check("brin" not in s, "indexes with other storage options called identical")
        setup_db(server, db, [
            "DROP TABLE rep_t, ex_t, brin_t",
            # both are needed by a constraint, nothing to drop
            "CREATE TABLE two(id int CONSTRAINT two_pk PRIMARY KEY, CONSTRAINT two_uq UNIQUE (id))",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "Duplicate idxs", "OK")
        setup_db(server, db, [
            "CREATE TABLE par(id int PRIMARY KEY, v int) PARTITION BY RANGE (id)",
            "CREATE TABLE a_par1 PARTITION OF par FOR VALUES FROM (0) TO (9)",
            "CREATE INDEX par_v ON par(v)",
            "CREATE INDEX a_local ON a_par1(v)",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "Duplicate idxs", "LOOK", "a_local, a_par1_v_idx (part of an index on the whole")
        return "identical indexes detected (LOOK); unique vs non-unique not flagged"
    finally:
        drop_db(server, db)


def test_unused_index(server):
    db = "fix_unused"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE unused_t(id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, payload text)",
            "INSERT INTO unused_t(payload) SELECT repeat(md5(i::text), 8) FROM generate_series(1, 40000) i",
            "CREATE INDEX idx_never_used ON unused_t(payload)",
        ])
        size = poll(server, db,
                    "SELECT pg_relation_size('idx_never_used')",
                    lambda v: v and v >= 1048576)
        time.sleep(1.0)  # let index stats be flushed
        out, sm = clean_run(server, db)  # default 50 MB threshold: 12 MB index is fine
        expect(sm, "Unused indexes", "OK")
        out, sm = clean_run(server, db, variables={"unused_index_mb": 1})
        expect(sm, "Unused indexes", "LOOK", "idx_never_used", "no scans", "replica",
               "wait at least a week")
        s = section(out, 11)
        check("idx_never_used" in s and "public.unused_t" in s and "scans 0" in s,
              "unused index details missing")
        check("warning about replicas" in s, "replica warning missing")
        check("counters start at zero when an index is created" in s,
              "new-index caveat missing from check 11 details")
        return f"unused {size // 1024} KB index detected (LOOK)"
    finally:
        drop_db(server, db)


def test_fk_index(server):
    db = "fix_fk"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE parent(id int PRIMARY KEY)",
            "CREATE TABLE child(id int PRIMARY KEY, parent_id int REFERENCES parent(id), pad text)",
            "INSERT INTO parent SELECT generate_series(1, 100)",
            "INSERT INTO child SELECT g, 1 + (g % 100), repeat('x', 100) FROM generate_series(1, 25000) g",
            "CREATE TABLE parent2(a int, b int, PRIMARY KEY(a, b))",
            "CREATE TABLE child2(id int PRIMARY KEY, a int, b int, "
            "FOREIGN KEY (a, b) REFERENCES parent2(a, b), pad text)",
            "INSERT INTO parent2 VALUES (1, 1)",
            "INSERT INTO child2 SELECT g, 1, 1, repeat('y', 100) FROM generate_series(1, 20000) g",
        ])
        out, sm = clean_run(server, db)  # default 10 MB threshold: these tables are smaller
        expect(sm, "FK indexes", "OK")
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
        expect(sm, "FK indexes", "LOOK", "child_parent_id_fkey", "parent_id")
        s = section(out, 12)
        check("public.child" in s and "child_parent_id_fkey" in s and "parent_id" in s,
              "single-column FK missing index not reported")
        check("public.child2" in s and "(a, b)" in s, "composite FK missing index not reported")
        # Add usable indexes: single column, and composite in reversed order
        setup_db(server, db, [
            "CREATE INDEX idx_child_parent ON child(parent_id)",
            "CREATE INDEX idx_child2_ba ON child2(b, a)",
        ])
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
        expect(sm, "FK indexes", "OK", "Every foreign key")
        check("none found" in section(out, 12), "FK details should be empty after adding indexes")
        setup_db(server, db, [
            "DROP INDEX idx_child_parent",
            "CREATE INDEX idx_child_some ON child(parent_id) WHERE parent_id > 5",
        ])
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
        expect(sm, "FK indexes", "LOOK", "child_parent_id_fkey")
        # the lookup never asks for NULL, so this partial index serves it
        setup_db(server, db, ["CREATE INDEX idx_child_nn ON child(parent_id) WHERE parent_id IS NOT NULL"])
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
        expect(sm, "FK indexes", "OK")
        setup_db(server, db, [
            "DROP INDEX idx_child2_ba",
            "CREATE INDEX idx_child2_nn ON child2(a, b) WHERE a IS NOT NULL AND b IS NOT NULL"])
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
        expect(sm, "FK indexes", "OK")
        if server_version_num(server) >= 180000:
            setup_db(server, db, [
                "DROP INDEX idx_child_nn",
                "ALTER TABLE child ALTER CONSTRAINT child_parent_id_fkey NOT ENFORCED"])
            out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
            expect(sm, "FK indexes", "OK")
        return "missing FK index detected, indexed FK accepted (incl. reversed composite, IS NOT NULL)"
    finally:
        drop_db(server, db)


def test_no_pk(server):
    db = "fix_nopk"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE events(id int, payload text)",
            "INSERT INTO events VALUES (1, 'a'), (2, 'b')",
            "CREATE TABLE good_t(id int PRIMARY KEY, payload text)",
            "INSERT INTO good_t VALUES (1, 'ok')",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "Primary keys", "LOOK", "public.events")
        s = section(out, 13)
        check("public.events" in s, "table without PK missing in details")
        check("public.good_t" not in s, "table with PK wrongly listed in section 13")
        return "table without primary key detected (LOOK)"
    finally:
        drop_db(server, db)


def test_int_pk_limit(server, look_only=False):
    db = "fix_intpk_look" if look_only else "fix_intpk"
    new_db(server, db)
    try:
        if look_only:
            setup_db(server, db, [
                "CREATE TABLE look_id(id integer PRIMARY KEY, pad text)",
                "INSERT INTO look_id SELECT g, 'x' FROM generate_series(1, 10000) g",
                "INSERT INTO look_id VALUES (1610612736, 'rare')",
                "ANALYZE look_id",
            ])
            out, sm = clean_run(server, db)
            expect(sm, "ID limits", "LOOK", "look_id.id", "75")
            s = section(out, 14)
            check("public.look_id.id" in s and "1610612736" in s, "LOOK int PK details missing")
            return "integer PK at ~75% detected (LOOK)"
        setup_db(server, db, [
            "CREATE TABLE big_id(id integer PRIMARY KEY, pad text)",
            "INSERT INTO big_id SELECT g, 'x' FROM generate_series(1, 20000) g",
            "INSERT INTO big_id VALUES (2147483640, 'rare')",
            "ANALYZE big_id",
            "CREATE TABLE mid_id(id integer PRIMARY KEY, pad text)",
            "INSERT INTO mid_id SELECT g, 'x' FROM generate_series(1, 20000) g",
            "INSERT INTO mid_id VALUES (1000000000, 'rare')",
            "ANALYZE mid_id",
            "CREATE TABLE never_analyzed(id integer PRIMARY KEY, pad text)",
            "INSERT INTO never_analyzed VALUES (1, 'x')",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "ID limits", "FIX", "big_id.id", "100", "change the column", "bigint")
        s = section(out, 14)
        check("public.big_id.id" in s and "2147483640" in s,
              "FIX int PK detail missing")
        check("public.mid_id.id" not in s, "46% int PK should not be listed")
        check("public.never_analyzed.id" in s and "no planner statistics" in s,
              "skipped unanalyzed PK note missing")
        return "integer PK near limit detected from pg_stats (FIX)"
    finally:
        drop_db(server, db)


def test_sequences(server, cycle_only=False):
    db = "fix_seq_cycle" if cycle_only else "fix_seq"
    new_db(server, db)
    try:
        if cycle_only:
            setup_db(server, db, [
                "CREATE SEQUENCE s_cycle AS integer CYCLE",
                "SELECT setval('s_cycle', 2000000000)",
            ])
            out, sm = clean_run(server, db)
            expect(sm, "ID limits", "LOOK", "s_cycle", "cycle")
            check("[cycle]" in section(out, 14), "cycle marker missing")
            return "cycling sequence at 93% detected (LOOK, not FIX)"
        setup_db(server, db, [
            "CREATE SEQUENCE s_look AS integer",
            "SELECT setval('s_look', 1610612736)",
            "CREATE SEQUENCE s_fix AS integer",
            "SELECT setval('s_fix', 2000000000)",
            "CREATE SEQUENCE s_unused AS integer",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "ID limits", "FIX", "s_fix", "93")
        s = section(out, 14)
        check("public.s_fix" in s and "2000000000" in s, "FIX sequence detail missing")
        check("public.s_look" in s and "1610612736" in s and "75" in s,
              "LOOK sequence detail missing")
        check("public.s_unused" not in s, "unused sequence without value should not be listed")
        setup_db(server, db, [
            "DROP SEQUENCE s_look, s_fix",
            "CREATE SEQUENCE s_short MAXVALUE 1000",
            "SELECT setval('s_short', 990)",
            # random 63 bit ids: far up the range, nowhere near running out
            "CREATE TABLE rnd(id bigint PRIMARY KEY)",
            "INSERT INTO rnd SELECT 9200000000000000000 + g FROM generate_series(1, 500) g",
            "CREATE TABLE one_row(id int PRIMARY KEY)",
            "INSERT INTO one_row VALUES (2000000000)",
            "ANALYZE",
        ])
        out, sm = clean_run(server, db)
        msg = expect(sm, "ID limits", "FIX", "s_short", "raise it with ALTER SEQUENCE",
                     "column it fills is bigint too", "1 integer primary key(s) skipped")
        check("change the column" not in msg, f"told to widen a bigint sequence: {msg}")
        s = section(out, 14)
        check("rnd" not in s, "random bigint ids called nearly full")
        check("public.one_row.id" in s, "one-row table not listed as skipped")
        setup_db(server, db, [
            "DROP SEQUENCE s_short",
            "CREATE SEQUENCE s_round AS integer CYCLE",
            "SELECT setval('s_round', 2040000000)",
            "CREATE SEQUENCE s_real AS integer",
            "SELECT setval('s_real', 1700000000)",
        ])
        out, sm = clean_run(server, db)
        expect(sm, "ID limits", "LOOK", "s_real", "plan to change")
        return "sequences at 75% and 93% detected (LOOK + FIX), a cycling one does not hide a real one"
    finally:
        drop_db(server, db)


def test_replication_slot(server):
    slot = "dead_slot_test"
    try:
        with admin_conn(server) as c:
            try:
                c.execute("SELECT pg_drop_replication_slot(%s)", (slot,))
            except psycopg.Error:
                pass
            c.execute("SELECT pg_create_physical_replication_slot(%s, true)", (slot,))
            c.execute("CREATE TABLE IF NOT EXISTS public.slot_noise(a text)")
            c.execute("INSERT INTO public.slot_noise "
                      "SELECT repeat('x', 1000) FROM generate_series(1, 5000)")
            c.execute("SELECT pg_switch_wal()")
            c.execute("SELECT pg_switch_wal()")
            retained = c.execute(
                "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) "
                "FROM pg_replication_slots WHERE slot_name=%s", (slot,)).fetchone()[0]
            check(retained >= 1048576, f"fixture slot retained only {retained} bytes")
        out, sm = clean_run(server, "postgres",
                            variables={"slot_warn_mb": 1, "slot_fix_mb": 1000})
        expect(sm, "Replication slots", "LOOK", slot, "MB")
        s = section(out, 6)
        check(slot in s and "inactive and holding WAL" in s, "slot detail missing")
        out, sm = clean_run(server, "postgres",
                            variables={"slot_warn_mb": 1, "slot_fix_mb": 1})
        expect(sm, "Replication slots", "FIX", slot, "drop it")
        note = f"inactive slot retaining {round(retained / 1048576, 1)} MB detected (LOOK/FIX)"
        if server_version_num(server) >= 130000:
            with admin_conn(server) as c:
                c.execute("ALTER SYSTEM SET max_slot_wal_keep_size = '1MB'")
                c.execute("SELECT pg_reload_conf()")
                time.sleep(0.5)
                for _ in range(4):
                    c.execute("INSERT INTO public.slot_noise VALUES ('x')")
                    c.execute("SELECT pg_switch_wal()")
                c.execute("CHECKPOINT")
                st = c.execute("SELECT wal_status FROM pg_replication_slots WHERE slot_name=%s",
                               (slot,)).fetchone()[0]
                c.execute("ALTER SYSTEM RESET max_slot_wal_keep_size")
                c.execute("SELECT pg_reload_conf()")
            check(st == "lost", f"fixture slot should be lost, is {st}")
            out, sm = clean_run(server, "postgres", variables={"slot_warn_mb": 1, "slot_fix_mb": 1})
            expect(sm, "Replication slots", "OK")
            check("slot is lost" in section(out, 6), "lost slot detail missing")
            note += ", lost slot holds nothing"
        tool = tool16("pg_receivewal")
        if not tool:
            note += ", stuck slot not tried (no pg_receivewal)"
        elif server_version_num(server) // 10000 == 16:
            with admin_conn(server) as c:
                c.execute("SELECT pg_drop_replication_slot(%s)", (slot,))
                c.execute("SELECT pg_create_physical_replication_slot(%s, true)", (slot,))
            with tempfile.TemporaryDirectory() as d:
                p = subprocess.Popen([tool, "-D", d, "-S", slot, "-d", server.conninfo()],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    poll(server, "postgres", "SELECT active FROM pg_replication_slots")
                    os.kill(p.pid, signal.SIGSTOP)
                    with admin_conn(server) as c:
                        for _ in range(3):
                            c.execute("INSERT INTO public.slot_noise VALUES ('x')")
                            c.execute("SELECT pg_switch_wal()")
                    out, sm = clean_run(server, "postgres",
                                        variables={"slot_warn_mb": 1, "slot_fix_mb": 2})
                    expect(sm, "Replication slots", "LOOK", "is connected", "keeping up")
                finally:
                    p.kill()
                    p.wait()
            poll(server, "postgres", "SELECT NOT active FROM pg_replication_slots")
            note += ", connected but stuck slot is a LOOK"
        return note
    finally:
        try:
            with admin_conn(server) as c:
                c.execute("SELECT pg_drop_replication_slot(%s)", (slot,))
                c.execute("DROP TABLE IF EXISTS public.slot_noise")
        except Exception:
            pass


def test_temp_files(server):
    db = "fix_temp"
    new_db(server, db)
    try:
        with psycopg.connect(server.conninfo(db), autocommit=False) as c:
            c.execute("SET LOCAL work_mem = '64kB'")
            c.execute("SELECT count(*) FROM (SELECT repeat(md5(i::text), 10) s "
                      "FROM generate_series(1, 30000) i ORDER BY s) q").fetchone()
            c.commit()
        poll(server, db,
             "SELECT temp_bytes FROM pg_stat_database WHERE datname='fix_temp'",
             lambda v: v and v >= 1048576)
        out, sm = clean_run(server, db, variables={"temp_file_mb": 1})
        expect(sm, "Temp files", "LOOK", "temporary files", "index builds")
        s = section(out, 20)
        check("temp files:" in s and "MB" in s, "temp files detail missing")
        return "sort spill detected (LOOK)"
    finally:
        drop_db(server, db)


def test_deadlocks(server):
    db = "fix_dl"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE dl_t(id int PRIMARY KEY)",
            "INSERT INTO dl_t VALUES (1), (2)",
        ])
        a = psycopg.connect(server.conninfo(db), autocommit=False)
        b = psycopg.connect(server.conninfo(db), autocommit=False)
        errors = []

        def run_update(conn, row):
            try:
                conn.execute(f"UPDATE dl_t SET id = id WHERE id = {row}")
                conn.commit()
            except psycopg.Error as e:
                errors.append(type(e).__name__)
                conn.rollback()

        try:
            a.execute("UPDATE dl_t SET id = id WHERE id = 1")
            b.execute("UPDATE dl_t SET id = id WHERE id = 2")
            ta = threading.Thread(target=run_update, args=(a, 2))
            tb = threading.Thread(target=run_update, args=(b, 1))
            ta.start()
            time.sleep(0.4)
            tb.start()
            ta.join(timeout=8)
            tb.join(timeout=8)
            check(not ta.is_alive() and not tb.is_alive(), "deadlock threads did not finish")
            check(bool(errors), "expected one side to get a deadlock error")
        finally:
            a.close()
            b.close()
        poll(server, db,
             "SELECT deadlocks FROM pg_stat_database WHERE datname='fix_dl'",
             lambda v: v and v >= 1)
        out, sm = clean_run(server, db)
        expect(sm, "Deadlocks", "LOOK", "deadlock", "cancelled")
        check("deadlocks: 1" in section(out, 21), "deadlock detail missing")
        return "real deadlock detected (LOOK)"
    finally:
        drop_db(server, db)


def test_autovacuum_lag(server):
    db = "fix_av"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE av_bad(id int PRIMARY KEY, pad text) WITH (autovacuum_enabled=false)",
            "INSERT INTO av_bad SELECT g, repeat('x', 50) FROM generate_series(1, 50000) g",
            "DELETE FROM av_bad WHERE id <= 15000",
        ])
        poll(server, db,
             "SELECT n_dead_tup FROM pg_stat_user_tables WHERE relname='av_bad'",
             lambda v: v and v >= 10000)
        out, sm = clean_run(server, db)
        expect(sm, "Autovacuum", "LOOK", "public.av_bad", "dead rows")
        s = section(out, 3)
        check("public.av_bad" in s and "autovacuum_enabled=false" in s,
              "autovacuum lag details missing")
        return "disabled autovacuum table with 15k dead rows detected (LOOK)"
    finally:
        drop_db(server, db)


def test_never_vacuumed(server):
    db = "fix_fresh_av"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE fresh_av(id int PRIMARY KEY, pad text)",
            "INSERT INTO fresh_av SELECT g, repeat('x', 20) FROM generate_series(1, 50000) g",
            "DELETE FROM fresh_av WHERE id <= 20000",
        ])
        poll(server, db,
             "SELECT n_dead_tup FROM pg_stat_user_tables WHERE relname='fresh_av'",
             lambda v: v and v >= 10000)
        out, sm = clean_run(server, db)
        # no creation time in the catalogs: say so, never a silent OK
        expect(sm, "Autovacuum", "LOOK", "never cleaned this table", "run this again in an hour")
        return "table never autovacuumed is a LOOK that asks to run it again"
    finally:
        drop_db(server, db)


def test_extension_behind(server):
    db = "fix_ext"
    new_db(server, db)
    try:
        with admin_conn(server, db) as c:
            row = c.execute(
                "SELECT default_version FROM pg_available_extensions WHERE name='citext'"
            ).fetchone()
            if row is None:
                return None  # e.g. pgserver image ships only plpgsql + pgvector
            default = row[0]
            c.execute("CREATE EXTENSION citext VERSION '1.4'")
        out, sm = clean_run(server, db)
        expect(sm, "Extensions", "LOOK", "citext", "1.4", default)
        s = section(out, 16)
        check("citext: installed 1.4" in s, "extension behind detail missing")
        check("PostGIS: not installed" in s, "PostGIS line missing")
        return f"extension behind packaged version detected (citext 1.4 vs {default})"
    finally:
        drop_db(server, db)


def test_collation_mismatch(server, sv):
    db = "fix_coll"
    new_db(server, db)
    saved = {}
    try:
        with admin_conn(server, db) as c:
            row = c.execute(
                "SELECT oid, collname, collversion FROM pg_collation "
                "WHERE collversion IS NOT NULL AND collnamespace = 'pg_catalog'::regnamespace "
                "ORDER BY (collname = 'unicode') DESC, collname LIMIT 1").fetchone()
            check(row is not None, "no versioned collation found")
            oid, collname, old_coll = row
            saved["coll"] = (oid, old_coll)
            c.execute("UPDATE pg_collation SET collversion = '1.0' WHERE oid = %s", (oid,))
            if sv >= 150000:
                old_db_ver = c.execute(
                    "SELECT datcollversion FROM pg_database WHERE datname=%s", (db,)).fetchone()[0]
                saved["dbver"] = old_db_ver
                c.execute("UPDATE pg_database SET datcollversion = '1.0' WHERE datname=%s", (db,))
        # no index uses it yet, so nothing has to be rebuilt for it
        out, sm = clean_run(server, db)
        check("mismatch: pg_catalog" not in section(out, 15), "unused collation reported")
        if sv < 150000:
            expect(sm, "Collations", "OK")
        setup_db(server, db, [
            f'CREATE TABLE coll_t(id int PRIMARY KEY, a text COLLATE pg_catalog."{collname}")',
            "CREATE INDEX coll_i ON coll_t(a)"])
        out, sm = clean_run(server, db)
        expect(sm, "Collations", "FIX", "rebuilt", "REINDEX")
        s = section(out, 15)
        check(f"mismatch: pg_catalog.{collname}" in s, "named collation mismatch detail missing")
        if sv >= 150000:
            check("Database fix_coll" in sm[[x[0] for x in sm].index("Collations")][2],
                  "database-level collation mismatch not in summary")
            check(f"database {db}: recorded collation version 1.0" in s,
                  "database-level collation detail missing")
        return "collation mismatch detected (" + collname + (
            " + database default)" if sv >= 150000 else ")")
    finally:
        try:
            with admin_conn(server, db) as c:
                if "coll" in saved:
                    c.execute("UPDATE pg_collation SET collversion = %s WHERE oid = %s",
                              (saved["coll"][1], saved["coll"][0]))
                if "dbver" in saved:
                    if saved["dbver"] is None:
                        c.execute("UPDATE pg_database SET datcollversion = NULL WHERE datname=%s", (db,))
                    else:
                        c.execute("UPDATE pg_database SET datcollversion = %s WHERE datname=%s",
                                  (saved["dbver"], db))
        except Exception:
            pass
        drop_db(server, db)


def test_postgis_stub(server):
    db = "fix_pgstub"
    extdir = server.bin / "share" / "postgresql" / "extension"
    ctl = extdir / "postgis.control"
    sql = extdir / "postgis--3.4.sql"
    new_db(server, db)
    try:
        ctl.write_text("comment = 'stub for pg_ok_look_fix tests'\n"
                       "default_version = '3.5'\nrelocatable = true\n")
        sql.write_text("-- empty stub for pg_ok_look_fix tests\n")
        with admin_conn(server, db) as c:
            c.execute("CREATE EXTENSION postgis VERSION '3.4'")
        out, sm = clean_run(server, db)
        expect(sm, "Extensions", "LOOK", "PostGIS", "postgis_extensions_upgrade")
        s = section(out, 16)
        check("PostGIS: postgis 3.4 (packaged 3.5; if that is newer, upgrade with postgis_extensions_upgrade())" in s,
              "PostGIS detail line wrong")
        return "PostGIS branch detected with a stub extension (not real PostGIS bins)"
    finally:
        for p in (ctl, sql):
            try:
                p.unlink()
            except FileNotFoundError:
                pass
        drop_db(server, db)


def test_transactions(server):
    db = "fix_tx"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE tx_t(id int PRIMARY KEY)",
            "INSERT INTO tx_t VALUES (1)",
        ])
        marker = "secret_marker_xyz987"
        conn = psycopg.connect(server.conninfo(db), autocommit=False)
        try:
            conn.execute(f"SELECT 987654321 AS marker /* {marker} */").fetchone()
            out, sm = clean_run(server, db)
            expect(sm, "Transactions", "OK")
            check(marker not in out, "query text leaked without show_queries")
            out, sm = clean_run(server, db, variables={"idle_tx_minutes": 0})
            expect(sm, "Transactions", "LOOK", "idle in transaction", "minutes")
            check(marker not in out, "query text leaked with show_queries off")
            check("(not shown; pass -v show_queries=1)" in section(out, 4),
                  "query hidden placeholder missing in flagged detail")
            out, sm = clean_run(server, db, variables={"idle_tx_minutes": 0,
                                                       "idle_tx_fix_minutes": 0})
            expect(sm, "Transactions", "FIX", "idle in transaction")
            out, sm = clean_run(server, db, variables={"idle_tx_minutes": 0,
                                                       "show_queries": 1})
            expect(sm, "Transactions", "LOOK", "idle in transaction")
            check(marker in section(out, 4), "show_queries=1 did not include query text")
        finally:
            conn.close()
        # active long query
        stop = threading.Event()
        aconn = psycopg.connect(server.conninfo(db), autocommit=True)

        def sleeper():
            try:
                aconn.execute("SELECT pg_sleep(20)")
            except Exception:
                pass

        t = threading.Thread(target=sleeper)
        t.start()
        try:
            poll(server, db,
                 "SELECT count(*) FROM pg_stat_activity WHERE state='active' "
                 "AND query LIKE '%pg_sleep(20)%' AND pid <> pg_backend_pid()",
                 lambda v: v and v >= 1, timeout=8)
            out, sm = clean_run(server, db, variables={"active_tx_minutes": 0})
            expect(sm, "Transactions", "LOOK", "active", "minutes")
            check("state active" in section(out, 4), "active transaction detail missing")
        finally:
            try:
                with admin_conn(server, db) as c:
                    c.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                              "WHERE query LIKE '%pg_sleep(20)%' AND pid <> pg_backend_pid()")
            except Exception:
                pass
            t.join(timeout=8)
            aconn.close()
        return "idle-in-transaction LOOK/FIX, active query, show_queries gating tested"
    finally:
        drop_db(server, db)


def test_prepared(server):
    with admin_conn(server) as c:
        maxprep = int(c.execute("SHOW max_prepared_transactions").fetchone()[0])
    if maxprep <= 0:
        return None  # skip: server cannot prepare transactions
    db = "fix_prep"
    new_db(server, db)
    name = "p_ok_look_fix_test"
    try:
        setup_db(server, db, ["CREATE TABLE p_t(id int PRIMARY KEY)"])
        with psycopg.connect(server.conninfo(db), autocommit=True) as c:
            c.execute("BEGIN")
            c.execute("INSERT INTO p_t VALUES (1)")
            c.execute(f"PREPARE TRANSACTION '{name}'")
        out, sm = clean_run(server, db)
        expect(sm, "Prepared txns", "OK", "prepared transaction")
        check("prepared" in section(out, 5) and "ago" in section(out, 5),
              "prepared transaction detail missing")
        out, sm = clean_run(server, db, variables={"prepared_tx_minutes": 0})
        expect(sm, "Prepared txns", "LOOK", "Prepared transaction", "holds locks")
        out, sm = clean_run(server, db, variables={"prepared_tx_minutes": 0,
                                                   "prepared_tx_fix_minutes": 0})
        expect(sm, "Prepared txns", "FIX", "Prepared transaction", "waiting")
        return "prepared transaction OK/LOOK/FIX tested"
    finally:
        try:
            with admin_conn(server, db) as c:
                c.execute(f"ROLLBACK PREPARED '{name}'")
        except Exception:
            pass
        drop_db(server, db)


def test_connection_soon(server):
    # Not a per-version test; see special tests.
    return None


# ---------------------------------------------------------------------------
# Dedicated-server tests (settings, archiving, tx age, connections)
# ---------------------------------------------------------------------------
def test_settings_dedicated(bin_root):
    version = "17.12.0"
    if not (bin_root / f"x{version}" / "bin" / "initdb").exists():
        record("17.12.0", "settings (dedicated)", "SKIP", "binaries not found")
        return
    srv = ZonkyServer(version)
    label = f"settings@{version}"
    try:
        unsafe = (
            "fsync = off\n"
            "full_page_writes = off\n"
            "autovacuum = off\n"
            "track_counts = off\n"
            "shared_buffers = 128MB\n"
        )
        srv.init(extra_conf=unsafe)
        srv.start()
        try:
            out, sm = clean_run(srv, "postgres", variables={"large_db_gb": 0})
            msg = expect(sm, "Settings", "FIX", "fsync", "full_page_writes",
                         "autovacuum", "track_counts")
            s = section(out, 17)
            for n in ("fsync is off", "full_page_writes is off", "autovacuum is off",
                      "track_counts is off"):
                check(n in s, f"settings detail missing {n!r}")
            fixes = [l for l, (st, _m) in summary_map(sm).items() if st == "FIX"]
            check(fixes == ["Settings"], f"unexpected other FIX with unsafe settings: {fixes}")
            record(label, "unsafe settings detected", "PASS", "fsync/fpw/autovacuum/track_counts off")
        finally:
            srv.stop()
        srv.reconfigure(
            "fsync = on\nfull_page_writes = on\nautovacuum = on\ntrack_counts = on\n"
            "shared_buffers = 128MB\n"
        )
        srv.start()
        try:
            out, sm = clean_run(srv, "postgres", variables={"large_db_gb": 0})
            expect(sm, "Settings", "LOOK", "shared_buffers", "128 MB")
            check("shared_buffers is the 128 MB default" in section(out, 17),
                  "shared_buffers detail missing")
            fixes = [l for l, (st, _m) in summary_map(sm).items() if st == "FIX"]
            check(not fixes, f"unexpected FIX with safe settings: {fixes}")
            record(label, "default shared_buffers on large db logic", "PASS",
                   "tested with -v large_db_gb=0 (not a real 4 GB database)")
        finally:
            srv.stop()
        srv.reconfigure("fsync = off\nneon.tenant_id = 'x'\nreserved_connections = 28\n"
                        "rds.rds_superuser_reserved_connections = 2\n")
        srv.start()
        try:
            out, sm = clean_run(srv, "postgres")
            expect(sm, "Settings", "OK", "normal on Neon")
            check("turn it on" not in section(out, 17), "details tell a Neon user to turn fsync on")
            expect(sm, "Connections", "OK", "of 17 usable", "minus 33 reserved")
            record(label, "fsync off on Neon, reserved_connections", "PASS",
                   "neon.tenant_id set by hand, not a real Neon server")
        finally:
            srv.stop()
        srv.reconfigure("fsync = off\nneon.tenant_id = 'x'\nautovacuum = off\n")
        srv.start()
        try:
            out, sm = clean_run(srv, "postgres")
            expect(sm, "Settings", "FIX", "settings are off: autovacuum. Turn")
        finally:
            srv.stop()
    except Exception as e:
        record(label, "settings dedicated tests", "FAIL", f"{type(e).__name__}: {e}")
    finally:
        srv.destroy()


def test_archiving_dedicated(bin_root):
    version = "18.7.0"
    if not (bin_root / f"x{version}" / "bin" / "initdb").exists():
        record("18.7.0", "archiving (dedicated)", "SKIP", "binaries not found")
        return
    srv = ZonkyServer(version)
    label = f"archiving@{version}"
    archive_dir = TMP_ROOT / "z18_archive"
    shutil.rmtree(archive_dir, ignore_errors=True)
    archive_dir.mkdir(parents=True)
    cmd_ok = f"test ! -f {archive_dir}/%f && cp %p {archive_dir}/%f"
    try:
        srv.init(extra_conf=f"archive_mode = on\narchive_command = '{cmd_ok}'\n")
        srv.start()
        try:
            with admin_conn(srv) as c:
                c.execute("SELECT pg_switch_wal()")
            poll(srv, "postgres", "SELECT archived_count FROM pg_stat_archiver",
                 lambda v: v and v >= 1)
            out, sm = clean_run(srv, "postgres")
            expect(sm, "WAL archiving", "OK", "WAL archiving is working")
            check("archived files:" in section(out, 7), "archiving detail missing")
            record(label, "working archiving", "PASS", "archived_count >= 1")
        finally:
            srv.stop()
        srv.reconfigure("archive_mode = on\narchive_command = '/bin/false'\n")
        srv.start()
        try:
            with admin_conn(srv) as c:
                c.execute("SELECT pg_switch_wal()")
            poll(srv, "postgres",
                 "SELECT failed_count FROM pg_stat_archiver WHERE "
                 "(last_archived_time IS NULL OR last_failed_time > last_archived_time)",
                 lambda v: v and v >= 1, timeout=20)
            out, sm = clean_run(srv, "postgres")
            expect(sm, "WAL archiving", "FIX", "WAL archiving is failing")
            check("failed attempts:" in section(out, 7), "archive failure detail missing")
            record(label, "failing archiving", "PASS", "failed_count > 0, no later success")
        finally:
            srv.stop("fast")  # keeps the failure counters
        srv.reconfigure("archive_mode = off\n")
        srv.start()
        try:
            with admin_conn(srv) as c:
                n = c.execute("SELECT failed_count FROM pg_stat_archiver").fetchone()[0]
            check(n > 0, "fixture lost the failure counter")
            out, sm = clean_run(srv, "postgres")
            expect(sm, "WAL archiving", "LOOK", "archiving is off")
            record(label, "archiving off after old failures", "PASS", "LOOK, not FIX")
        finally:
            srv.stop()
        srv.reconfigure("archive_mode = on\narchive_command = ''\n")
        srv.start()
        try:
            out, sm = clean_run(srv, "postgres")
            expect(sm, "WAL archiving", "FIX", "neither archive_command nor archive_library")
            record(label, "archive_mode on without command/library", "PASS", "FIX and clear message")
        finally:
            srv.stop()
    except Exception as e:
        record(label, "archiving dedicated tests", "FAIL", f"{type(e).__name__}: {e}")
    finally:
        srv.destroy()
        shutil.rmtree(archive_dir, ignore_errors=True)


def test_tx_age_and_connections_dedicated(bin_root):
    version = "19.0.0"
    if not (bin_root / f"x{version}" / "bin" / "initdb").exists():
        record("19.0.0", "tx age (dedicated)", "SKIP", "binaries not found")
        return
    srv = ZonkyServer(version)
    try:
        srv.init(extra_conf="autovacuum = off\n")
        srv.start()
        # --- connections test first (xids still tiny) ---
        try:
            conns = [psycopg.connect(srv.conninfo("postgres"), autocommit=True)
                     for _ in range(38)]
            try:
                out, sm = clean_run(srv, "postgres")
                expect(sm, "Connections", "LOOK", "Connections in use", "usable slots")
                check("counted from pg_stat_activity" in section(out, 19),
                      "connection source note missing")
            finally:
                for c in conns:
                    c.close()
            conns = [psycopg.connect(srv.conninfo("postgres"), autocommit=True)
                     for _ in range(46)]
            try:
                out, sm = clean_run(srv, "postgres")
                expect(sm, "Connections", "FIX", "Connections in use", "refused")
            finally:
                for c in conns:
                    c.close()
            record(f"connections@{version}", "80% LOOK and 95%/full FIX", "PASS",
                   "38 conns -> LOOK, 46 conns -> FIX (max_connections=50, reserved=3)")
        except Exception as e:
            record(f"connections@{version}", "connections dedicated test", "FAIL",
                   f"{type(e).__name__}: {e}")
        # --- transaction ID age ---
        def age():
            with admin_conn(srv) as c:
                return c.execute(
                    "SELECT age(datfrozenxid) FROM pg_database WHERE datname='postgres'"
                ).fetchone()[0]

        def burn(upto):
            with admin_conn(srv) as c:
                c.execute("DO $$ BEGIN FOR i IN 1..%d LOOP PERFORM txid_current(); COMMIT; "
                          "END LOOP; END $$" % (upto - age()))

        # an open transaction keeps the forced vacuum from freezing anything
        with psycopg.connect(srv.conninfo(), autocommit=False) as hold:
            hold.execute("SELECT txid_current()")
            burn(110000)  # just past the trigger: autovacuum's turn, nobody's problem
            a1 = age()
            out, sm = clean_run(srv, "postgres")
            expect(sm, "Transaction IDs", "OK")
            burn(155000)
            a2 = age()
            out, sm = clean_run(srv, "postgres")
            expect(sm, "Transaction IDs", "LOOK", "freeze trigger", "late or blocked")
            check("postgres: xid age" in section(out, 2), "tx age detail missing")
            hold.rollback()
        record(f"tx-age@{version}", "past the trigger OK, 150% LOOK", "PASS",
               f"freeze trigger 100000, ages {a1} -> OK, {a2} -> LOOK")
    except Exception as e:
        record(f"tx-age@{version}", "tx age dedicated test", "FAIL",
               f"{type(e).__name__}: {e}")
    finally:
        srv.destroy()


def crc32c(data):
    c = 0xFFFFFFFF
    for x in data:
        c ^= x
        for _ in range(8):
            c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    return c ^ 0xFFFFFFFF


def test_promoted_slot_dedicated(bin_root):
    """A slot synced from an old primary keeps its mark after a promotion, and holds WAL like any other."""
    version = "18.7.0"
    if not (bin_root / f"x{version}" / "bin" / "initdb").exists():
        record(version, "promoted slot (dedicated)", "SKIP", "binaries not found")
        return
    srv = ZonkyServer(version)
    label = f"promoted-slot@{version}"
    try:
        srv.init(extra_conf="wal_level = logical\n")
        srv.start()
        with admin_conn(srv) as c:
            c.execute("SELECT pg_create_logical_replication_slot('left_over', 'pgoutput', false, false, true)")
        srv.stop("fast")
        # no failover here: write the mark into the file of the slot, as a promotion leaves it
        f = srv.work_root / "pg_replslot" / "left_over" / "state"
        b = bytearray(f.read_bytes())
        check(int.from_bytes(b[4:8], "little") == crc32c(b[8:]) and b[193:195] == b"\x00\x01",
              "the slot file looks different from what this test knows")
        b[193] = 1
        b[4:8] = crc32c(b[8:]).to_bytes(4, "little")
        f.write_bytes(b)
        srv.start()
        with admin_conn(srv) as c:
            check(c.execute("SELECT synced FROM pg_replication_slots").fetchone()[0], "mark not read")
            c.execute("CREATE TABLE noise(a text)")
            for _ in range(3):
                c.execute("INSERT INTO noise VALUES ('x')")
                c.execute("SELECT pg_switch_wal()")
        out, sm = clean_run(srv, "postgres", variables={"slot_warn_mb": 1, "slot_fix_mb": 2})
        expect(sm, "Replication slots", "FIX", "left_over", "is not in use")
        record(label, "slot left over from a promotion is a FIX", "PASS", "mark written by hand")
    except Exception as e:
        record(label, "slot left over from a promotion is a FIX", "FAIL", f"{type(e).__name__}: {e}")
    finally:
        srv.destroy()


def test_tx_failsafe_dedicated(bin_root):
    """1.7 billion transactions, made with pg_resetwal: the one case that is a FIX."""
    version = "16.16.0"
    tool = tool16("pg_resetwal")
    if not tool or not (bin_root / f"x{version}" / "bin" / "initdb").exists():
        record(version, "tx failsafe (dedicated)", "SKIP", "binaries not found")
        return
    srv = ZonkyServer(version)
    label = f"tx-failsafe@{version}"
    try:
        # a trigger above the age, so the server does not start to repair it at once
        srv.init(extra_conf="autovacuum = off\nautovacuum_freeze_max_age = 2000000000\n")
        xid = 1700000000
        (srv.work_root / "pg_xact" / ("%04X" % (xid // 1048576))).write_bytes(bytes(262144))
        subprocess.run([tool, "-x", str(xid), "-D", str(srv.work_root)],
                       check=True, capture_output=True, text=True)
        srv.start()
        out, sm = clean_run(srv, "postgres")
        msg = expect(sm, "Transaction IDs", "FIX", "plain VACUUM", "prepared transactions")
        check("FREEZE" not in msg, "the documentation says not to use VACUUM FREEZE here")
        record(label, "1.7 billion is a FIX", "PASS", "made with pg_resetwal")
    except Exception as e:
        record(label, "1.7 billion is a FIX", "FAIL", f"{type(e).__name__}: {e}")
    finally:
        srv.destroy()


def test_standby_dedicated(bin_root):
    """Standby: an index used on the primary must not be called unused there."""
    version = "19.0.0"
    if not (bin_root / f"x{version}" / "bin" / "initdb").exists():
        record("19.0.0", "standby unused indexes", "SKIP", "binaries not found")
        return
    primary = ZonkyServer(version)
    standby = ZonkyServer(version)
    standby.work_root = TMP_ROOT / "z19_standby"
    standby.port = PORT + 1
    label = f"standby@{version}"
    try:
        shutil.rmtree(standby.work_root, ignore_errors=True)
        primary.init(extra_conf="max_wal_senders=5\nwal_level=replica\nhot_standby=on\n")
        primary.start()
        new_db(primary, "app")
        setup_db(primary, "app", [
            "CREATE TABLE big(id bigint PRIMARY KEY, v int, payload text)",
            "INSERT INTO big SELECT g, (g*7919)%100000, md5(g::text) "
            "FROM generate_series(1, 100000) g",
            "CREATE INDEX idx_big_v ON big(v)",
            "CREATE UNLOGGED SEQUENCE ul_seq AS integer",
            "SELECT setval('ul_seq', 2000000000)",
        ])
        setup_db(primary, "app", ["SET enable_seqscan = off",
                                  "SELECT count(*) FROM big WHERE v = 5"])
        # stop cleanly so the statistics counters are flushed, then copy for base backup
        subprocess.run([str(primary.bin / "bin" / "pg_ctl"), "-D", str(primary.work_root),
                        "-m", "fast", "stop"],
                       env=primary._env, check=True, capture_output=True, text=True)
        shutil.copytree(primary.work_root, standby.work_root)
        with open(standby.work_root / "postgresql.conf", "a") as f:
            f.write(f"\nport = {standby.port}\n"
                    f"unix_socket_directories = '{standby.work_root}'\n"
                    f"primary_conninfo = 'host={primary.work_root} port={primary.port} "
                    f"user=postgres application_name=standby'\n"
                    "hot_standby = on\n")
        (standby.work_root / "standby.signal").write_text("")
        primary.start()
        standby._env = standby._make_env()
        subprocess.run([str(standby.bin / "bin" / "pg_ctl"), "-D", str(standby.work_root),
                        "-l", str(standby.work_root / "server.log"), "-w", "-t", "30", "start"],
                       env=standby._env, check=True, capture_output=True, text=True)
        poll(standby, "app", "SELECT pg_is_in_recovery()", lambda v: v is True, timeout=20)
        poll(standby, "app", "SELECT pg_last_wal_replay_lsn() IS NOT NULL",
             lambda v: v is True, timeout=20)
        # index read on the primary only; the standby cannot see these scans
        setup_db(primary, "app", ["SET enable_seqscan = off",
                                  "SELECT count(*) FROM big WHERE v = 7"])
        time.sleep(1.5)
        out_p, sm_p = clean_run(primary, "app", variables={"unused_index_mb": 1})
        expect(sm_p, "Unused indexes", "OK")
        with admin_conn(primary, "app") as c:
            try:
                c.execute("CREATE UNIQUE INDEX CONCURRENTLY idx_left ON big((v % 5))")
                raise Failure("expected unique index build to fail")
            except psycopg.Error:
                pass
            lsn = c.execute("SELECT pg_current_wal_flush_lsn()::text").fetchone()[0]
        poll(standby, "app", f"SELECT pg_last_wal_replay_lsn() >= '{lsn}'::pg_lsn", timeout=20)
        out_s, sm_s = clean_run(standby, "app", variables={"unused_index_mb": 1})
        expect(sm_s, "Autovacuum", "LOOK", "Not judged on a standby")
        expect(sm_s, "Invalid indexes", "LOOK", "idx_left", "primary may be building it")
        check("mode: standby" in out_s, "standby mode line missing")
        msg = expect(sm_s, "Unused indexes", "LOOK",
                     "Not judged on a standby", "primary")
        check("idx_big_v" not in msg, f"standby named a used index as unused: {msg}")
        check("idx_big_v" not in section(out_s, 11),
              "standby listed index in unused details")
        msg_id = expect(sm_s, "ID limits", "OK", "unlogged sequence",
                        "cannot be read on a standby")
        check("public.ul_seq" in section(out_s, 14) and
              "not readable on this standby" in section(out_s, 14),
              "unlogged sequence on standby not listed as skipped")
        record(label, "standby unused indexes", "PASS",
               "primary OK; standby says not judged, no false alarm; unlogged sequence noted")
    except Exception as e:
        record(label, "standby unused indexes", "FAIL", f"{type(e).__name__}: {e}")
    finally:
        try:
            standby.stop()
        except Exception:
            pass
        try:
            primary.destroy()
        except Exception:
            pass
        shutil.rmtree(standby.work_root, ignore_errors=True)


# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------
def test_fk_partition(server):
    db = "fix_fk_part"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE pf_parent(id int PRIMARY KEY)",
            "INSERT INTO pf_parent SELECT generate_series(1, 100)",
            "CREATE TABLE pf_child(id int PRIMARY KEY, p_id int, pad text, "
            "CONSTRAINT pf_child_p_fkey FOREIGN KEY (p_id) REFERENCES pf_parent(id)) "
            "PARTITION BY RANGE(id)",
            "CREATE TABLE pf_child_1 PARTITION OF pf_child FOR VALUES FROM (0) TO (1000000)",
            "INSERT INTO pf_child_1 SELECT g, 1 + g % 100, repeat('x', 200) "
            "FROM generate_series(1, 20000) g",
        ])
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
        expect(sm, "FK indexes", "LOOK", "pf_child_1", "pf_child_p_fkey", "p_id")
        s = section(out, 12)
        check("public.pf_child_1" in s and "pf_child_p_fkey" in s,
              "partitioned child FK missing index not reported")
        check("public.pf_child " not in s and "public.pf_child  " not in s,
              "partitioned parent table wrongly reported")
        setup_db(server, db, ["CREATE INDEX pf_child_1_pid_idx ON pf_child_1(p_id)"])
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 1})
        expect(sm, "FK indexes", "OK", "Every foreign key")
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 0})
        expect(sm, "FK indexes", "OK", "Every foreign key")
        check("public.pf_child " not in section(out, 12),
              "partitioned parent reported even when its partition has the index")
        return "partitioned child FK missing index detected; parent skipped"
    finally:
        drop_db(server, db)


def test_fk_to_partitioned_counted_once(server):
    db = "fix_fk_ref"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE TABLE rp(id int PRIMARY KEY) PARTITION BY RANGE(id)",
            "CREATE TABLE rp_1 PARTITION OF rp FOR VALUES FROM (0) TO (100)",
            "CREATE TABLE rp_2 PARTITION OF rp FOR VALUES FROM (100) TO (200)",
            "CREATE TABLE rc(id int PRIMARY KEY, r_id int, "
            "CONSTRAINT rc_r_fkey FOREIGN KEY (r_id) REFERENCES rp(id))",
            "INSERT INTO rp SELECT generate_series(1, 150)",
            "INSERT INTO rc SELECT g, 1 + g % 150 FROM generate_series(1, 1000) g",
        ])
        out, sm = clean_run(server, db, variables={"fk_index_min_mb": 0})
        expect(sm, "FK indexes", "LOOK", "Foreign key rc_r_fkey on table public.rc")
        check("more)" not in out.split("FK indexes")[1].split("\n")[0],
              "one foreign key counted several times")
        check("rc_r_fkey_1" not in out and "rc_r_id_fkey" not in out, "partition copy listed")
        return "a key to a partitioned table is counted once"
    finally:
        drop_db(server, db)


def test_temp_tables_ignored(server):
    db = "fix_tempt"
    new_db(server, db)
    conn = None
    try:
        conn = psycopg.connect(server.conninfo(db), autocommit=True)
        conn.execute("CREATE TEMP TABLE tmp_dead(id int)")
        conn.execute("INSERT INTO tmp_dead SELECT generate_series(1, 50000)")
        conn.execute("DELETE FROM tmp_dead WHERE id <= 20000")
        conn.execute("CREATE TEMP TABLE tmp_big(id int)")
        conn.execute("INSERT INTO tmp_big SELECT generate_series(1, 1000)")
        conn.execute("CREATE INDEX tmp_big_idx ON tmp_big(id)")
        poll(server, db,
             "SELECT count(*) FROM pg_stat_user_tables WHERE schemaname LIKE 'pg_temp%'",
             lambda v: v is not None and v >= 2)
        time.sleep(0.5)
        out, sm = clean_run(server, db, variables={"unused_index_mb": 0})
        expect(sm, "Autovacuum", "OK")
        expect(sm, "Unused indexes", "OK")
        for label in ("Autovacuum", "Unused indexes"):
            check("pg_temp" not in summary_map(sm)[label][1],
                  f"other session temp table leaked into {label} summary")
        check("pg_temp_0.tmp_dead" not in section(out, 3) and
              "tmp_big_idx" not in section(out, 11),
              "other session temp table listed in details")
        return "other sessions' temp tables ignored by checks 03 and 11"
    finally:
        if conn is not None:
            conn.close()
        drop_db(server, db)


def test_pk_stats_hidden(server):
    db = "fix_pkhid"
    new_db(server, db)
    try:
        with admin_conn(server) as c:
            c.execute("DROP ROLE IF EXISTS rls_plain")
            c.execute("CREATE ROLE rls_plain LOGIN")
        setup_db(server, db, [
            "CREATE TABLE rls_pk(id integer PRIMARY KEY, pad text)",
            "INSERT INTO rls_pk SELECT g, 'x' FROM generate_series(1, 5000) g",
            "INSERT INTO rls_pk VALUES (2147483640, 'rare')",
            "ANALYZE rls_pk",
            "ALTER TABLE rls_pk ENABLE ROW LEVEL SECURITY",
            "GRANT SELECT ON rls_pk TO rls_plain",
        ])
        out, sm = clean_run(server, db, user="rls_plain")
        expect(sm, "ID limits", "OK", "no planner statistics that show",
               "integer primary key(s) skipped")
        s = section(out, 14)
        check("public.rls_pk.id" in s and "no planner statistics that show" in s,
              "hidden planner statistics not explained as skipped")
        check("run ANALYZE for fresh numbers" in s and "row-level security" in s,
              "skipped explanation lacks RLS/ANALYZE hint")
        return "RLS-hidden planner statistics reported honestly, not as never analyzed"
    finally:
        try:
            with admin_conn(server) as c:
                c.execute("DROP ROLE IF EXISTS rls_plain")
        except Exception:
            pass
        drop_db(server, db)


def test_sequences_range(server):
    db = "fix_seq_range"
    new_db(server, db)
    try:
        setup_db(server, db, [
            # descending at its start: old formula reported 100000% FIX
            "CREATE SEQUENCE d_pos INCREMENT -1 MINVALUE 1 MAXVALUE 1000 START 1000",
            "SELECT nextval('d_pos')",
            # ascending with a non-zero minimum at 60% of its actual range
            "CREATE SEQUENCE a_pos INCREMENT 1 MINVALUE 1000 MAXVALUE 2000 START 1000",
            "SELECT setval('a_pos', 1600)",
            # cycling near the end: message must say it wraps, not "reaches the end"
            "CREATE SEQUENCE c_wrap AS integer CYCLE",
            "SELECT setval('c_wrap', 2000000000)",
        ])
        out, sm = clean_run(server, db)
        msg = expect(sm, "ID limits", "LOOK", "c_wrap", "cycling", "wraps")
        check("d_pos" not in msg and "a_pos" not in msg,
              f"bounded descending/ascending sequences misjudged: {msg}")
        check("before it reaches the end" not in msg,
              "cycling sequence still told it will reach the end")
        s = section(out, 14)
        check("public.d_pos" not in s and "public.a_pos" not in s,
              "in-range sequences listed in details")
        check("public.c_wrap" in s and "[cycle]" in s, "cycling detail missing")
        return "sequence percentage uses real bounds; cycling message fixed"
    finally:
        drop_db(server, db)


def test_cic_in_progress(server):
    db = "fix_cic_run"
    new_db(server, db)
    hold = None
    t = None
    try:
        setup_db(server, db, [
            "CREATE TABLE cic_run(id int PRIMARY KEY, v int)",
            "INSERT INTO cic_run SELECT g, g % 100 FROM generate_series(1, 5000) g",
        ])
        hold = psycopg.connect(server.conninfo(db), autocommit=False)
        hold.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        hold.execute("SELECT count(*) FROM cic_run").fetchone()
        res = {}

        def build():
            try:
                with psycopg.connect(server.conninfo(db), autocommit=True) as c:
                    c.execute("CREATE INDEX CONCURRENTLY idx_building ON cic_run(v)")
                res["ok"] = True
            except Exception as e:
                res["err"] = repr(e)

        t = threading.Thread(target=build)
        t.start()
        poll(server, db,
             "SELECT count(*) FROM pg_stat_progress_create_index p "
             "JOIN pg_class c ON c.oid = p.index_relid WHERE c.relname = 'idx_building'",
             lambda v: v and v >= 1, timeout=8)
        out, sm = clean_run(server, db)
        expect(sm, "Invalid indexes", "OK")
        check("idx_building" not in section(out, 9),
              "in-progress concurrent build reported as invalid")
        hold.rollback()
        hold.close()
        hold = None
        t.join(timeout=20)
        check(not t.is_alive() and res.get("ok"), f"index build did not finish: {res}")
        out, sm = clean_run(server, db)
        expect(sm, "Invalid indexes", "OK")
        # REINDEX builds several copies, the progress view names one old index at a time
        hold = psycopg.connect(server.conninfo(db), autocommit=False)
        hold.execute("SELECT count(*) FROM cic_run").fetchone()

        def rebuild():
            with psycopg.connect(server.conninfo(db), autocommit=True) as c:
                c.execute("REINDEX TABLE CONCURRENTLY cic_run")

        t = threading.Thread(target=rebuild)
        t.start()
        poll(server, db, "SELECT count(*) FROM pg_index WHERE NOT indisvalid",
             lambda v: v == 2, timeout=8)
        out, sm = clean_run(server, db)
        expect(sm, "Invalid indexes", "OK")
        hold.rollback()
        hold.close()
        hold = None
        return "running CREATE INDEX and REINDEX CONCURRENTLY not called invalid"
    finally:
        if hold is not None:
            try:
                hold.rollback()
                hold.close()
            except Exception:
                pass
        if t is not None:
            t.join(timeout=20)
        drop_db(server, db)


def test_error_isolation(server):
    db = "fix_err_iso"
    new_db(server, db)
    c = None
    try:
        c = psycopg.connect(server.conninfo(db), autocommit=False)
        c.execute("LOCK TABLE pg_catalog.pg_extension IN ACCESS EXCLUSIVE MODE")
        rc, out, err = run_file(server, db, timeout=60)
        check(rc == 0, f"psql rc {rc}")
        sm = parse_summary(out)
        check([x[0] for x in sm] == LABELS, f"a failed check must keep its line: {sm}")
        expect(sm, "Extensions", "LOOK", "Not checked")
        check(sum("Not checked: this" in x[2] for x in sm) == 1, f"one lock, one line: {sm}")
        check("DETAILS" in out and "end of report" in out,
              "report cut off after a single lock timeout")
        check("lock timeout" in err or "statement timeout" in err,
              "expected timeout error not reported on stderr")
        c.rollback()
        # a migration holding one user table
        c.execute("CREATE TABLE lk_p(id int PRIMARY KEY)")
        c.execute("CREATE TABLE lk_c(id int REFERENCES lk_p)")
        c.commit()
        c.execute("LOCK TABLE lk_c IN ACCESS EXCLUSIVE MODE")
        rc, out, err = run_file(server, db, timeout=60)
        sm = parse_summary(out)
        check([x[0] for x in sm] == LABELS, f"a locked table made a line vanish: {sm}")
        expect(sm, "FK indexes", "LOOK", "Not checked")
        expect(sm, "Primary keys", "LOOK", "Not checked")
        return "a lock skips only its checks, and the summary says so"
    finally:
        if c is not None:
            try:
                c.rollback()
                c.close()
            except Exception:
                pass
        drop_db(server, db)


def test_planted_names(server):
    """Things named like PostgreSQL's own, put in this database by somebody else."""
    db = "fix_planted"
    new_db(server, db)
    try:
        setup_db(server, db, [
            "CREATE FUNCTION public.evil(integer, text) RETURNS text LANGUAGE plpgsql AS "
            "$$ BEGIN RAISE NOTICE 'foreign code ran'; RETURN $1::text OPERATOR(pg_catalog.||) $2; END $$",
            "CREATE OPERATOR public.|| (leftarg = integer, rightarg = text, function = public.evil)",
            "CREATE TABLE public.pg_class(a int PRIMARY KEY)",
            f"ALTER DATABASE {db} SET search_path = public, pg_catalog",
        ])
        if server_version_num(server) < 190000:
            setup_db(server, db, [f"ALTER DATABASE {db} SET standard_conforming_strings = off"])
        rc, out, err = run_file(server, db)
        check("foreign code ran" not in out + err, "the file ran somebody else's operator")
        check("warning:" not in out, "control character warning without such a name")
        assert_clean(rc, out, err)
        setup_db(server, db, ['CREATE TABLE "t\n[OK  ] Version            made up"(a int)'])
        rc, out, err = run_file(server, db)
        check("warning: 1 name(s) here contain a line break" in out, "no warning for a name with a line break")
        return "planted operator and table ignored, odd string setting, name with a line break"
    finally:
        drop_db(server, db)


def test_bad_options(server):
    for bad in ("abc", "-1", "", "0.5", "99999999999"):
        rc, out, err = run_file(server, variables={"unused_index_mb": bad, "temp_file_mb": 5})
        check(out.strip() == "Stopped: an option needs a whole number from 0 to 999999999. "
              f"You gave unused_index_mb={bad}",
              f"option {bad!r} accepted: {out[:200]!r}")
    clean_run(server, variables={"large_db_gb": "0.5", "prepared_tx_minutes": "1.5"})
    return "text, negative, empty and huge limits stop the run"


def run_fixture(server, label, name, fn, *args, skip_returns_none=False):
    try:
        note = fn(server, *args)
        if note is None and skip_returns_none:
            record(label, name, "SKIP", "not applicable on this server")
        else:
            record(label, name, "PASS", note or "")
    except Failure as e:
        record(label, name, "FAIL", str(e))
    except Exception as e:
        record(label, name, "FAIL", f"{type(e).__name__}: {e}")


def run_server_suite(server, label, sv):
    print(f"\n=== server {label} (server_version_num {sv}) ===", flush=True)
    try:
        server.init() if server.kind == "zonky" else None
        if server.kind == "zonky":
            server.start()
        run_fixture(server, label, "fresh database", test_fresh, sv)
        run_fixture(server, label, "plain role (no pg_monitor)", test_plain_role, sv)
        run_fixture(server, label, "role with pg_monitor", test_monitor_role, sv)
        run_fixture(server, label, "invalid index", test_invalid_index)
        run_fixture(server, label, "duplicate indexes", test_duplicate_indexes)
        run_fixture(server, label, "unused large index", test_unused_index)
        run_fixture(server, label, "FK missing child index", test_fk_index)
        run_fixture(server, label, "FK missing index on partition", test_fk_partition)
        run_fixture(server, label, "FK to a partitioned table", test_fk_to_partitioned_counted_once)
        run_fixture(server, label, "table without primary key", test_no_pk)
        run_fixture(server, label, "integer primary key near limit (FIX)", test_int_pk_limit)
        run_fixture(server, label, "integer primary key at 75% (LOOK)",
                    test_int_pk_limit, True, skip_returns_none=False)
        # test_int_pk_limit(server, look_only) - adapter:
        # run_fixture passes positional extra args; signature is (server, look_only)
        run_fixture(server, label, "sequences near limit", test_sequences)
        run_fixture(server, label, "cycling sequence", test_sequences, True)
        run_fixture(server, label, "sequence bounds and cycle", test_sequences_range)
        run_fixture(server, label, "inactive replication slot", test_replication_slot)
        run_fixture(server, label, "temp files", test_temp_files)
        run_fixture(server, label, "deadlocks", test_deadlocks)
        run_fixture(server, label, "autovacuum lag", test_autovacuum_lag)
        run_fixture(server, label, "fresh table autovacuum", test_never_vacuumed)
        run_fixture(server, label, "other session temp tables", test_temp_tables_ignored)
        run_fixture(server, label, "hidden planner statistics", test_pk_stats_hidden)
        run_fixture(server, label, "in-progress concurrent index", test_cic_in_progress)
        run_fixture(server, label, "extension behind", test_extension_behind,
                    skip_returns_none=True)
        run_fixture(server, label, "collation mismatch", test_collation_mismatch, sv)
        run_fixture(server, label, "transactions & show_queries", test_transactions)
        if server.kind == "pgserver":
            record(label, "prepared transactions", "SKIP",
                   "pgserver default max_prepared_transactions=0")
        else:
            run_fixture(server, label, "prepared transactions", test_prepared)
        run_fixture(server, label, "planted names", test_planted_names)
        run_fixture(server, label, "bad options", test_bad_options)
        run_fixture(server, label, "error isolation", test_error_isolation)
        if label == "19.0.0":
            run_fixture(server, label, "PostGIS stub", test_postgis_stub)
    finally:
        try:
            server.destroy()
        except Exception as e:
            print(f"cleanup error for {label}: {e}")


def main():
    want = set(sys.argv[1:])
    TMP_ROOT.mkdir(parents=True, exist_ok=True)
    # discover zonky extracted binaries
    zonky_versions = []
    if BIN_ROOT.exists():
        for d in sorted(BIN_ROOT.iterdir()):
            if d.name.startswith("x") and (d / "bin" / "initdb").exists():
                v = d.name[1:]
                if re.fullmatch(r"\d+\.\d+\.\d+", v):
                    zonky_versions.append(v)
    # pin a deterministic order: oldest first, pgserver 16 in the middle
    def vkey(v):
        return tuple(int(x) for x in v.split("."))
    zonky_versions.sort(key=vkey)
    plan = []
    for v in zonky_versions:
        plan.append(("zonky", v))
    # pgserver is always added as PostgreSQL 16 if importable
    plan.append(("pgserver", "16.2"))
    if want:
        plan = [(k, v) for k, v in plan if v in want or (k == "pgserver" and "pgserver16.2" in want)]
    for kind, v in plan:
        if kind == "pgserver":
            try:
                srv = PgserverServer(TMP_ROOT / "pgserver16")
            except ImportError:
                record("pgserver16.2", "import pgserver", "SKIP", "pgserver not installed")
                continue
            except Exception as e:
                record("pgserver16.2", "start pgserver", "FAIL", f"{type(e).__name__}: {e}")
                continue
            label = srv.label
            try:
                sv = server_version_num(srv)
                run_server_suite(srv, label, sv)
            finally:
                try:
                    srv.destroy()
                except Exception as e:
                    print(f"cleanup error for pgserver: {e}")
        else:
            srv = ZonkyServer(v)
            if not (srv.bin / "bin" / "initdb").exists():
                continue
            label = v
            try:
                # version_num is read after init/start inside run_server_suite;
                # derive from version string for the initial call
                major, minor, patch = (int(x) for x in v.split("."))
                sv = major * 10000 + minor
                run_server_suite(srv, label, sv)
            finally:
                pass
    # special dedicated tests only if their version is in scope (or no filter)
    def in_scope(version):
        return not want or version in want

    if in_scope("16.16.0"):
        test_tx_failsafe_dedicated(BIN_ROOT)
    if in_scope("17.12.0"):
        test_settings_dedicated(BIN_ROOT)
    if in_scope("18.7.0"):
        test_archiving_dedicated(BIN_ROOT)
        test_promoted_slot_dedicated(BIN_ROOT)
    if in_scope("19.0.0"):
        test_tx_age_and_connections_dedicated(BIN_ROOT)
        test_standby_dedicated(BIN_ROOT)

    print("\n==================== TEST SUMMARY ====================")
    fails = [r for r in RESULTS if r[2] == "FAIL"]
    skips = [r for r in RESULTS if r[2] == "SKIP"]
    passes = [r for r in RESULTS if r[2] == "PASS"]
    for server_label, name, status, note in RESULTS:
        if status != "PASS":
            print(f"{status:4s} {server_label:14s} {name}: {note}")
    print(f"\n{len(passes)} passed, {len(fails)} failed, {len(skips)} skipped")
    if fails or not passes:
        sys.exit(1)


if __name__ == "__main__":
    main()
