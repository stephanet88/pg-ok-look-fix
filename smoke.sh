#!/bin/sh
# Runs the file on a fresh database and on one with three planted problems. Usage: ./smoke.sh "<connection>"
set -eu
c=$1
psql -X -v ON_ERROR_STOP=1 -f pg_ok_look_fix.sql "$c" > fresh.txt 2> err.txt
cat fresh.txt | head -34
[ ! -s err.txt ] || { cat err.txt; exit 1; }
[ "$(grep -cE '^\[(OK  |LOOK|FIX )\]' fresh.txt)" = 21 ]
# the only thing a fresh database may be told to fix is a version that gets no more updates
! grep '^\[FIX ' fresh.txt | grep -v 'Version'
psql -X -q -v ON_ERROR_STOP=1 "$c" <<'SQL'
CREATE TABLE parent (id bigint PRIMARY KEY);
INSERT INTO parent SELECT generate_series(1, 1000);
CREATE TABLE child (id serial PRIMARY KEY, parent_id bigint REFERENCES parent, note text);
INSERT INTO child (parent_id, note) SELECT 1 + g % 1000, repeat('x', 200) FROM generate_series(1, 80000) g;
CREATE INDEX note_a ON child (id, parent_id);
CREATE INDEX note_b ON child (id, parent_id);
CREATE TABLE nokey (a int);
ANALYZE;
SQL
psql -X -v ON_ERROR_STOP=1 -f pg_ok_look_fix.sql "$c" > planted.txt
for want in 'Duplicate idxs' 'FK indexes' 'Primary keys'; do grep -E "^\[LOOK\] $want" planted.txt; done
echo "smoke ok"
