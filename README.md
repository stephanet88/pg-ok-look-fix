# pg-ok-look-fix

One SQL file that tells you in plain words how a PostgreSQL database is doing. You run it, it reads 21 things, and each one gets OK, LOOK or FIX with a short explanation you can understand without being a database person.

```bash
curl -fsSLO https://raw.githubusercontent.com/stephanet88/pg-ok-look-fix/main/pg_ok_look_fix.sql
psql -X -f pg_ok_look_fix.sql "postgresql://user@host:5432/yourdb" > result.txt
```

```
[OK  ] Transaction IDs    Transaction and multixact IDs are being frozen well before the wraparound limit
[LOOK] WAL archiving      WAL archiving is off on this server, so it keeps no continuous WAL archive for point-in-time recovery.
[FIX ] Invalid indexes    Index idx_orders_status on table public.orders is marked invalid or not ready; queries do not use it and it may still slow down writes.
[LOOK] FK indexes         Foreign key order_items_order_id_fkey on table public.order_items (18 MB) has no index on its referencing column(s)
```

The whole example is in [example_output.txt](example_output.txt). The details and the reasons come under the summary.

## Is it safe?

- It only reads. Everything runs inside `BEGIN TRANSACTION READ ONLY`, and each query stops after 10 seconds.
- It never reads rows from your tables, and it doesn't print passwords, client addresses or the text of your queries (unless you ask for that text with `-v show_queries=1`). You can send the result to somebody without sending customer data. It does show names of tables, columns, indexes, constraints, sequences, replication slots, extensions, roles and databases, and the highest id of a table that is running out of numbers.
- No extension and no superuser. A normal user works. With `GRANT pg_monitor TO you` it sees more, and it tells you what it couldn't see. If a query takes too long or a table is locked, that line says "Not checked".
- Read the file first. It's one file, with a reason and a link to the PostgreSQL documentation next to every limit.

## What it looks at

Version and end of support, transaction ids, tables where autovacuum is behind, long and forgotten transactions, replication slots, WAL archiving, data checksums, invalid, duplicate and unused indexes, foreign keys without an index, tables without a primary key, ids close to their limit, collation versions, extensions and PostGIS, unsafe settings, connections, temporary files and deadlocks.

You can move the limits, for example `psql -X -v unused_index_mb=200 -f pg_ok_look_fix.sql ...`. The list is at the top of the file.

## Tested on

PostgreSQL 12 to 19 in Docker on every push, plus PostGIS 3.5. `smoke.sh` checks that a fresh database gets no false alarm. `test_ok_look_fix.py` makes each problem on purpose (a failed index build, a real deadlock, ids at 93 percent, a broken archive command, 1.7 billion old transactions) and looks for the right line. It runs on 12 to 19 on every push too. A few problems are only made on one version, for example the standby on 19.

I haven't run it on a managed service yet. On Neon it knows that `fsync` is off on purpose. If you try it on RDS, Aurora, Cloud SQL, Azure or Supabase, tell me how it went.

## What it can't tell you

- If your backup works. Only a restore proves that.
- Anything about a replica from the primary. An index that looks unused here may be busy there.
- Which update is the newest after 23 December 2026, until I refresh the list in the file.
- Which indexes are unused, which tables wait for a cleanup, and whether an unfinished index is still being built, if you run it on a standby. It says so and sends you to the primary. I tried it on a standby of PostgreSQL 19, not on the older ones.

If a line is wrong on your database, open an issue with that line. That helps a lot.

MIT. Made by Stephane Toue in Luxembourg. If you'd rather have somebody read the result with you: [ackly.app/postgresql](https://ackly.app/postgresql/).
