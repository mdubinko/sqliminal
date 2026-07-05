#!/bin/sh
# Parity tests against SQLite. Each test runs a sqliminal operation and the
# SQL it claims to approximate, normalizes both outputs (tab delimiters,
# explicit ORDER BY, IFNULL for the '-' sentinel), and compares byte for
# byte. SQLite is a dev-time referee only, never a runtime dependency.
# Intentional divergences from SQL are pinned by tests here and documented
# in SPEC.md.
set -eu

export LC_ALL=C

if ! command -v sqlite3 >/dev/null 2>&1; then
  printf 'ok - skipped: sqlite3 not available\n'
  exit 0
fi

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
sqliminal="$repo_root/cli/sqliminal.py"
tmp_root="${TMPDIR:-/tmp}/sqliminal-parity-tests.$$"
trap 'rm -rf "$tmp_root"' EXIT INT TERM

mkdir -p "$tmp_root"
cd "$tmp_root"

pass() {
  printf 'ok - %s\n' "$1"
}

assert_file() {
  name="$1"
  actual="$2"
  expected="$3"

  if ! cmp -s "$actual" "$expected"; then
    printf 'not ok - %s\n' "$name" >&2
    printf 'expected:\n' >&2
    sed 's/^/  /' "$expected" >&2
    printf 'actual:\n' >&2
    sed 's/^/  /' "$actual" >&2
    exit 1
  fi

  pass "$name"
}

sql_query() {
  sqlite3 -bail -batch parity.db '.mode tabs' "$1"
}

cat > hosts.tsv <<'EOF'
host-a	worker	main	5.10	-	managed
host-b	master	dev	5.15	T123	managed
host-c	worker	main	5.10	-	decom
host-d	worker	exp	6.1	-	managed
EOF

cat > racks.tsv <<'EOF'
host-a	rack-1
host-a	rack-2
host-b	rack-3
EOF

cat > rooms.tsv <<'EOF'
host-a	room-1
host-b	room-2
host-e	room-9
EOF

cat > workers <<'EOF'
host-a
host-c
host-d
EOF

cat > nums <<'EOF'
1
10
10
2
9
EOF

cat > seta <<'EOF'
apple
banana
banana
cherry
EOF

cat > setb <<'EOF'
banana
date
EOF

cat > dupa <<'EOF'
x
x
y
EOF

cat > dupb <<'EOF'
x
x
EOF

cat > dupc <<'EOF'
x
EOF

sqlite3 -bail -batch parity.db <<'EOF'
CREATE TABLE hosts(hostname TEXT, role TEXT, branch TEXT, kernel TEXT, ticket TEXT, lifecycle TEXT);
CREATE TABLE racks(hostname TEXT, rack TEXT);
CREATE TABLE rooms(hostname TEXT, room TEXT);
CREATE TABLE workers(hostname TEXT);
CREATE TABLE nums(n TEXT);
CREATE TABLE seta(v TEXT);
CREATE TABLE setb(v TEXT);
CREATE TABLE dupa(v TEXT);
CREATE TABLE dupb(v TEXT);
CREATE TABLE dupc(v TEXT);
.mode tabs
.import hosts.tsv hosts
.import racks.tsv racks
.import rooms.tsv rooms
.import workers workers
.import nums nums
.import seta seta
.import setb setb
.import dupa dupa
.import dupb dupb
.import dupc dupc
UPDATE hosts SET ticket = NULL WHERE ticket = '-';
EOF

"$sqliminal" --run distinct nums > actual
sql_query 'SELECT DISTINCT n FROM nums ORDER BY n;' > sql_out
assert_file "distinct matches SELECT DISTINCT" actual sql_out

sort -u seta > seta_u
sort -u setb > setb_u
"$sqliminal" --run union seta setb > actual
sql_query 'SELECT v FROM seta UNION SELECT v FROM setb ORDER BY v;' > sql_out
assert_file "union matches SQL UNION" actual sql_out

"$sqliminal" --run union-all seta setb | sort > actual
sql_query 'SELECT v FROM seta UNION ALL SELECT v FROM setb ORDER BY v;' > sql_out
assert_file "union-all matches SQL UNION ALL (order normalized)" actual sql_out

"$sqliminal" --run intersect seta_u setb_u > actual
sql_query 'SELECT v FROM seta INTERSECT SELECT v FROM setb ORDER BY v;' > sql_out
assert_file "intersect matches SQL INTERSECT on unique inputs" actual sql_out

"$sqliminal" --run except seta_u setb_u > actual
sql_query 'SELECT v FROM seta EXCEPT SELECT v FROM setb ORDER BY v;' > sql_out
assert_file "except matches SQL EXCEPT on unique inputs" actual sql_out

"$sqliminal" --run select hosts.tsv --fields 1,3 > actual
sql_query 'SELECT hostname, branch FROM hosts ORDER BY hostname;' > sql_out
assert_file "select matches SQL projection" actual sql_out

"$sqliminal" --run where hosts.tsv --expr '$6 == "managed" && $5 == "-"' > actual
sql_query "SELECT hostname, role, branch, kernel, IFNULL(ticket, '-'), lifecycle
           FROM hosts WHERE lifecycle = 'managed' AND ticket IS NULL
           ORDER BY hostname;" > sql_out
assert_file "where null sentinel matches SQL IS NULL" actual sql_out

"$sqliminal" --run join hosts.tsv racks.tsv --fields 1.1,1.2,2.2 > actual
sql_query 'SELECT h.hostname, h.role, r.rack FROM hosts h
           JOIN racks r ON h.hostname = r.hostname
           ORDER BY h.hostname, r.rack;' > sql_out
assert_file "join multiplies duplicate keys like SQL JOIN" actual sql_out

"$sqliminal" --run left-join hosts.tsv rooms.tsv --fields 1.1,2.2 > actual
sql_query "SELECT h.hostname, IFNULL(r.room, '-') FROM hosts h
           LEFT JOIN rooms r ON h.hostname = r.hostname
           ORDER BY h.hostname;" > sql_out
assert_file "left-join null fill matches SQL LEFT JOIN with IFNULL" actual sql_out

"$sqliminal" --run semi-join hosts.tsv workers > actual
sql_query "SELECT hostname, role, branch, kernel, IFNULL(ticket, '-'), lifecycle
           FROM hosts WHERE hostname IN (SELECT hostname FROM workers)
           ORDER BY hostname;" > sql_out
assert_file "semi-join matches SQL IN subquery" actual sql_out

"$sqliminal" --run anti-join hosts.tsv workers > actual
sql_query "SELECT hostname, role, branch, kernel, IFNULL(ticket, '-'), lifecycle
           FROM hosts WHERE hostname NOT IN (SELECT hostname FROM workers)
           ORDER BY hostname;" > sql_out
assert_file "anti-join matches SQL NOT IN subquery" actual sql_out

"$sqliminal" --run count-by hosts.tsv --field 3 | sed 's/^ *//' > actual
sql_query "SELECT COUNT(*) || ' ' || branch FROM hosts
           GROUP BY branch ORDER BY branch;" > sql_out
assert_file "count-by matches SQL GROUP BY COUNT(*)" actual sql_out

"$sqliminal" --run order nums --by 1 > actual
sql_query 'SELECT n FROM nums ORDER BY n;' > sql_out
assert_file "order matches SQL ORDER BY under text collation" actual sql_out

# Documented divergences. These pin both behaviors so that a change on
# either side is caught. See "Documented Divergences from SQL" in SPEC.md.

"$sqliminal" --run order nums --by 1 > actual
cat > expected <<'EOF'
1
10
10
2
9
EOF
assert_file "divergence: order is bytewise, 10 sorts before 9" actual expected
sql_query 'SELECT n FROM nums ORDER BY CAST(n AS INTEGER), n;' > sql_out
cat > expected <<'EOF'
1
2
9
10
10
EOF
assert_file "divergence: SQL numeric ORDER BY sorts 9 before 10" sql_out expected

"$sqliminal" --run intersect dupa dupb > actual
cat > expected <<'EOF'
x
x
EOF
assert_file "divergence: intersect pairs duplicates (multiset)" actual expected
sql_query 'SELECT v FROM dupa INTERSECT SELECT v FROM dupb ORDER BY v;' > sql_out
cat > expected <<'EOF'
x
EOF
assert_file "divergence: SQL INTERSECT deduplicates" sql_out expected

"$sqliminal" --run except dupa dupc > actual
cat > expected <<'EOF'
x
y
EOF
assert_file "divergence: except subtracts duplicate counts (multiset)" actual expected
sql_query 'SELECT v FROM dupa EXCEPT SELECT v FROM dupc ORDER BY v;' > sql_out
cat > expected <<'EOF'
y
EOF
assert_file "divergence: SQL EXCEPT removes every matching row" sql_out expected
