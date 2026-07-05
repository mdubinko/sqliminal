#!/bin/sh
set -eu

export LC_ALL=C

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
sqliminal="$repo_root/cli/sqliminal.py"
tmp_root="${TMPDIR:-/tmp}/sqliminal-cli-tests.$$"
trap 'rm -rf "$tmp_root"' EXIT INT TERM

mkdir -p "$tmp_root"
cd "$tmp_root"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

assert_fails() {
  name="$1"
  shift

  if "$@" >/dev/null 2>&1; then
    fail "$name"
  fi

  pass "$name"
}

assert_no_temp_files() {
  if ls .sqliminal.tmp.* >/dev/null 2>&1; then
    fail "$1"
  fi

  pass "$1"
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

cat > a <<'EOF'
alpha
bravo
charlie
echo
EOF

cat > b <<'EOF'
bravo
delta
echo
foxtrot
EOF

cat > hosts.tsv <<'EOF'
host-a	worker	main	5.10	-	managed
host-b	master	dev	5.15	T123	managed
host-c	worker	main	5.10	-	decom
host-d	worker	exp	6.1	-	managed
EOF

cat > workers <<'EOF'
host-a
host-c
host-d
EOF

cat > role_info.tsv <<'EOF'
host-a	rack-1
host-b	rack-2
host-e	rack-3
EOF

cat > unsorted <<'EOF'
bravo
alpha
charlie
EOF

cat > dupes <<'EOF'
alpha
alpha
bravo
EOF

cat > repeated <<'EOF'
bravo

alpha
bravo
EOF

: > empty

"$sqliminal" intersect a b -o both > plan.sh
grep 'comm -12 a b > "$tmp"' plan.sh >/dev/null
pass "compiler emits intersect command"

"$sqliminal" --run intersect a b -o both
cat > expected <<'EOF'
bravo
echo
EOF
assert_file "intersect --run materializes output" both expected

"$sqliminal" --run except a b -o only-a
cat > expected <<'EOF'
alpha
charlie
EOF
assert_file "except --run materializes output" only-a expected

"$sqliminal" --run union a b -o all
cat > expected <<'EOF'
alpha
bravo
charlie
delta
echo
foxtrot
EOF
assert_file "union --run materializes sorted output" all expected

"$sqliminal" --run union a b > all-stdout
assert_file "union --run writes stdout without -o" all-stdout expected

cat b | "$sqliminal" --run intersect a - > both-stdout
cat > expected <<'EOF'
bravo
echo
EOF
assert_file "intersect accepts stdin for one side" both-stdout expected

"$sqliminal" --run select hosts.tsv --fields 1,2 -o host-role.tsv
cat > expected <<'EOF'
host-a	worker
host-b	master
host-c	worker
host-d	worker
EOF
assert_file "select --run projects positional fields" host-role.tsv expected

cat hosts.tsv | "$sqliminal" --run select - --fields 1,2 > host-role-stdout.tsv
assert_file "select accepts stdin and writes stdout" host-role-stdout.tsv expected

"$sqliminal" --run where hosts.tsv --expr '$6 == "managed" && $5 == "-"' -o managed.tsv
cat > expected <<'EOF'
host-a	worker	main	5.10	-	managed
host-d	worker	exp	6.1	-	managed
EOF
assert_file "where --run filters rows" managed.tsv expected

cat hosts.tsv | "$sqliminal" --run where - --expr '$6 == "managed" && $5 == "-"' > managed-stdout.tsv
assert_file "where accepts stdin and writes stdout" managed-stdout.tsv expected

"$sqliminal" --run join hosts.tsv workers --fields 1.1,1.2 -o worker-roles.tsv
cat > expected <<'EOF'
host-a	worker
host-c	worker
host-d	worker
EOF
assert_file "join --run joins on field one" worker-roles.tsv expected

cat workers | "$sqliminal" --run join hosts.tsv - --fields 1.1,1.2 > worker-roles-stdout.tsv
assert_file "join accepts stdin for one side" worker-roles-stdout.tsv expected

"$sqliminal" --run semi-join hosts.tsv workers -o worker-rows.tsv
cat > expected <<'EOF'
host-a	worker	main	5.10	-	managed
host-c	worker	main	5.10	-	decom
host-d	worker	exp	6.1	-	managed
EOF
assert_file "semi-join --run keeps left rows with matching keys" worker-rows.tsv expected

"$sqliminal" --run anti-join hosts.tsv workers -o non-worker-rows.tsv
cat > expected <<'EOF'
host-b	master	dev	5.15	T123	managed
EOF
assert_file "anti-join --run keeps left rows without matching keys" non-worker-rows.tsv expected

cat workers | "$sqliminal" --run anti-join hosts.tsv - > non-worker-stdout.tsv
assert_file "anti-join accepts stdin for the key set" non-worker-stdout.tsv expected

cat worker-rows.tsv non-worker-rows.tsv | sort > partition-actual
sort hosts.tsv > partition-expected
assert_file "semi-join and anti-join partition the left relation" partition-actual partition-expected

"$sqliminal" --run count-by hosts.tsv --field 3 -o branch-counts
# POSIX leaves uniq -c count padding unspecified (BSD and GNU differ),
# so strip leading blanks before comparing.
sed 's/^ *//' branch-counts > branch-counts.stripped
cat > expected <<'EOF'
1 dev
1 exp
2 main
EOF
assert_file "count-by --run groups values" branch-counts.stripped expected

"$sqliminal" --run distinct dupes -o distinct-out
cat > expected <<'EOF'
alpha
bravo
EOF
assert_file "distinct --run removes duplicates" distinct-out expected

"$sqliminal" --run normalize repeated -o normalized
cat > expected <<'EOF'
alpha
bravo
EOF
assert_file "normalize --run drops empty lines, sorts, dedupes" normalized expected

"$sqliminal" --run normalize empty -o normalized-empty
assert_file "normalize --run of empty relation is empty" normalized-empty empty

"$sqliminal" --run union-all a b -o all-rows
cat a b > expected
assert_file "union-all --run preserves duplicates and order" all-rows expected

"$sqliminal" --run left-join hosts.tsv role_info.tsv --fields 1.1,1.2,2.2 -o hosts-racks.tsv
cat > expected <<'EOF'
host-a	worker	rack-1
host-b	master	rack-2
host-c	worker	-
host-d	worker	-
EOF
assert_file "left-join --run fills unmatched rows with null sentinel" hosts-racks.tsv expected

"$sqliminal" --run order hosts.tsv --by 2,3 -o by-role.tsv
cat > expected <<'EOF'
host-b	master	dev	5.15	T123	managed
host-d	worker	exp	6.1	-	managed
host-a	worker	main	5.10	-	managed
host-c	worker	main	5.10	-	decom
EOF
assert_file "order --run sorts by multiple keys" by-role.tsv expected

"$sqliminal" --run limit hosts.tsv --rows 2 -o first-two.tsv
head -n 2 hosts.tsv > expected
assert_file "limit --run truncates rows" first-two.tsv expected

"$sqliminal" --run validate a --sorted --unique
pass "validate --run accepts a sorted unique relation"

printf 'x\ny\n' | "$sqliminal" --run validate - --sorted --unique
pass "validate --run accepts a sorted unique stream"

assert_no_temp_files "no temp files remain after successful runs"

assert_fails "validate --run rejects unsorted input" \
  "$sqliminal" --run validate unsorted --sorted
assert_fails "validate --run rejects duplicate keys" \
  "$sqliminal" --run validate dupes --unique
assert_fails "validate --run rejects a missing relation" \
  "$sqliminal" --run validate no-such-file --sorted

assert_fails "intersect --run rejects unsorted input" \
  "$sqliminal" --run intersect unsorted b -o never-written
assert_fails "except --run rejects unsorted input" \
  "$sqliminal" --run except unsorted b -o never-written
assert_fails "join --run rejects input unsorted by key" \
  "$sqliminal" --run join unsorted b --fields 1.1 -o never-written
assert_fails "semi-join --run rejects an unsorted key set" \
  "$sqliminal" --run semi-join hosts.tsv unsorted -o never-written
cat workers workers | sort > workers-dupes
assert_fails "semi-join --run rejects duplicate right keys" \
  "$sqliminal" --run semi-join hosts.tsv workers-dupes -o never-written
"$sqliminal" --run anti-join hosts.tsv workers-dupes -o anti-dupes.tsv
assert_file "anti-join tolerates duplicate right keys" anti-dupes.tsv non-worker-rows.tsv
assert_fails "semi-join rejects injected key arguments" \
  "$sqliminal" semi-join hosts.tsv workers --key '1 -k9'
test ! -f never-written
pass "failed runs do not materialize output"

assert_fails "two-input operations reject stdin on both sides" \
  "$sqliminal" intersect - -
assert_fails "select rejects non-numeric fields" \
  "$sqliminal" select hosts.tsv --fields hostname
assert_fails "order rejects non-numeric keys" \
  "$sqliminal" order hosts.tsv --by role
assert_fails "join rejects injected key arguments" \
  "$sqliminal" join a b --left-key '1 -k9' --fields 1.1
assert_fails "count-by rejects injected field arguments" \
  "$sqliminal" count-by a --field '1 }; system("id"); {'
assert_fails "limit rejects negative row counts" \
  "$sqliminal" limit hosts.tsv --rows -1

cat > rekick.plan <<'EOF'
derive only-a
from a
except b

derive only-a-unique
from only-a
distinct
EOF

rm -f only-a only-a-unique
status=0
"$sqliminal" pc rekick.plan > pc-out || status=$?
test "$status" -eq 1
grep -E '^done +a$' pc-out >/dev/null
grep -E '^missing +only-a ' pc-out >/dev/null
grep 'sqliminal except a b -o only-a' pc-out >/dev/null
pass "pc reports missing outputs and the next command"

"$sqliminal" --run except a b -o only-a
"$sqliminal" --run distinct only-a -o only-a-unique
"$sqliminal" pc rekick.plan > pc-out
grep -E '^done +only-a-unique ' pc-out >/dev/null
grep 'All derived outputs exist and are fresh' pc-out >/dev/null
pass "pc exits 0 when every output is fresh"

touch -t 202001010000 only-a
status=0
"$sqliminal" pc rekick.plan > pc-out || status=$?
test "$status" -eq 1
grep -E '^stale +only-a ' pc-out >/dev/null
grep 'sqliminal except a b -o only-a' pc-out >/dev/null
pass "pc flags outputs older than their inputs as stale"

cat > blocked.plan <<'EOF'
derive never
from no-such-source
distinct
EOF
status=0
"$sqliminal" pc blocked.plan > pc-out || status=$?
test "$status" -eq 2
grep 'Blocked: never needs missing input(s): no-such-source' pc-out >/dev/null
pass "pc exits 2 when the next step is blocked on a missing source"

touch .sqliminal.tmp.leftover.abc123
"$sqliminal" pc rekick.plan > pc-out || true
grep '\.sqliminal\.tmp\.leftover\.abc123' pc-out >/dev/null
rm -f .sqliminal.tmp.leftover.abc123
pass "pc lists stale temp files"

assert_fails "pc rejects a malformed plan" sh -c 'printf "except b\n" > bad.plan && exec "$0" pc bad.plan' "$sqliminal"

schema='fields=hostname,role,branch,kernel,ticket,lifecycle; key=hostname; delimiter=tab; null=-'

"$sqliminal" --run select hosts.tsv --schema "$schema" --fields hostname,role -o named-select.tsv
cat > expected <<'EOF'
host-a	worker
host-b	master
host-c	worker
host-d	worker
EOF
assert_file "select resolves schema field names" named-select.tsv expected

"$sqliminal" --run where hosts.tsv --schema "$schema" \
  --expr 'lifecycle == "managed" && ticket == "-"' -o named-where.tsv
cat > expected <<'EOF'
host-a	worker	main	5.10	-	managed
host-d	worker	exp	6.1	-	managed
EOF
assert_file "where rewrites schema field names in expressions" named-where.tsv expected

"$sqliminal" --run where hosts.tsv --schema "$schema" --expr 'role == "role"' -o quoted-where.tsv
assert_file "where leaves quoted strings untouched" quoted-where.tsv empty

"$sqliminal" --run count-by hosts.tsv --schema "$schema" --field branch -o named-counts
sed 's/^ *//' named-counts > named-counts.stripped
cat > expected <<'EOF'
1 dev
1 exp
2 main
EOF
assert_file "count-by resolves a schema field name" named-counts.stripped expected

"$sqliminal" --run order hosts.tsv --schema "$schema" --by role,branch -o named-order.tsv
cat > expected <<'EOF'
host-b	master	dev	5.15	T123	managed
host-d	worker	exp	6.1	-	managed
host-a	worker	main	5.10	-	managed
host-c	worker	main	5.10	-	decom
EOF
assert_file "order resolves schema field names" named-order.tsv expected

cat > hosts.schema <<'EOF'
relation hosts
file hosts.tsv
delimiter tab
fields hostname role branch kernel ticket lifecycle
key hostname
sorted_by hostname
null -
EOF
"$sqliminal" --run select hosts.tsv --schema-file hosts.schema --fields hostname,branch -o file-select.tsv
cat > expected <<'EOF'
host-a	main
host-b	dev
host-c	main
host-d	exp
EOF
assert_file "select resolves fields from a schema file" file-select.tsv expected

assert_fails "select rejects unknown schema field names" \
  "$sqliminal" select hosts.tsv --schema "$schema" --fields hostname,rolle
assert_fails "schema and schema-file are mutually exclusive" \
  "$sqliminal" select hosts.tsv --schema "$schema" --schema-file hosts.schema --fields hostname
assert_fails "non-tab delimiters are rejected" \
  "$sqliminal" select hosts.tsv --schema 'fields=a,b; delimiter=comma' --fields a
assert_fails "schema key must be a declared field" \
  "$sqliminal" select hosts.tsv --schema 'fields=a,b; key=c' --fields a

"$sqliminal" --run join hosts.tsv role_info.tsv --on hostname \
  --schema "$schema" --right-schema 'fields=hostname,rack' \
  --fields left.hostname,left.role,right.rack -o joined-named.tsv
cat > expected <<'EOF'
host-a	worker	rack-1
host-b	master	rack-2
EOF
assert_file "join --on resolves keys and fields through schemas" joined-named.tsv expected

"$sqliminal" --run left-join hosts.tsv role_info.tsv --on hostname \
  --schema "$schema" --right-schema 'fields=hostname,rack' \
  --fields left.hostname,right.rack -o lj-named.tsv
cat > expected <<'EOF'
host-a	rack-1
host-b	rack-2
host-c	-
host-d	-
EOF
assert_file "left-join --on fills missing right fields via schemas" lj-named.tsv expected

"$sqliminal" --run join hosts.tsv workers --on hostname --schema "$schema" \
  --fields 1.1,1.2 -o on-keyset.tsv
cat > expected <<'EOF'
host-a	worker
host-c	worker
host-d	worker
EOF
assert_file "join --on treats a schemaless right side as a key set" on-keyset.tsv expected

assert_fails "join rejects --on combined with explicit keys" \
  "$sqliminal" join hosts.tsv workers --on hostname --left-key 1 --schema "$schema" --fields 1.1
assert_fails "join --on requires a schema for named keys" \
  "$sqliminal" join hosts.tsv workers --on hostname --fields 1.1
assert_fails "join rejects unknown --fields sides" \
  "$sqliminal" join hosts.tsv workers --fields 3.1
assert_fails "join rejects named right fields without a right schema" \
  "$sqliminal" join hosts.tsv role_info.tsv --schema "$schema" --fields left.hostname,right.rack

"$sqliminal" --run distinct dupes -o force-out
assert_fails "refuses to overwrite an existing output" \
  "$sqliminal" --run distinct dupes -o force-out
"$sqliminal" --run --force distinct dupes -o force-out
pass "--force allows overwriting an existing output"

mkdir -p subdir
"$sqliminal" distinct dupes -o subdir/nested-out > nested-plan
grep -F 'mktemp subdir/.sqliminal.tmp.nested-out.XXXXXX' nested-plan >/dev/null
pass "temp files are created in the output's directory"
"$sqliminal" --run distinct dupes -o subdir/nested-out
test -s subdir/nested-out
assert_no_temp_files "no temp files remain in the working directory after a nested-output run"

"$sqliminal" --explain intersect a - -o explained-out < b > explain-plan
grep '^# check: input is sorted$' explain-plan >/dev/null
grep '^# check: do not overwrite an existing output (use --force)$' explain-plan >/dev/null
grep '^# stage the output in a temp file beside the target' explain-plan >/dev/null
grep '^# materialize stdin to a temp file' explain-plan >/dev/null
grep '^# remove stdin temp files on success$' explain-plan >/dev/null
pass "explain annotates checks, staging, and cleanup"

"$sqliminal" intersect a b -S > assume-plan
if grep 'sort -c' assume-plan >/dev/null; then
  fail "--assume-sorted drops the sort -c checks"
fi
grep '^# sortedness assumed (--assume-sorted), not checked$' assume-plan >/dev/null
pass "--assume-sorted drops the sort -c checks and records the assumption"

"$sqliminal" intersect a - --assume-sorted > assume-stream-plan
if grep 'mktemp' assume-stream-plan >/dev/null; then
  fail "--assume-sorted streams stdin without temp staging"
fi
grep -F 'comm -12 a -' assume-stream-plan >/dev/null
pass "--assume-sorted streams stdin without temp staging"

cat b | "$sqliminal" --run intersect a - -S > assume-stdout
cat > expected <<'EOF'
bravo
echo
EOF
assert_file "intersect --assume-sorted streams stdin end to end" assume-stdout expected

"$sqliminal" --run except a b | "$sqliminal" --run intersect - a -S > chained
cat > expected <<'EOF'
alpha
charlie
EOF
assert_file "set-op outputs chain under --assume-sorted without re-sorting" chained expected

cat workers | "$sqliminal" --run join hosts.tsv - --fields 1.1,1.2 -S > assume-join.tsv
cat > expected <<'EOF'
host-a	worker
host-c	worker
host-d	worker
EOF
assert_file "join --assume-sorted streams the right side" assume-join.tsv expected

cat workers | "$sqliminal" --run anti-join hosts.tsv - -S > anti-assume.tsv
assert_file "anti-join --assume-sorted streams the key set" anti-assume.tsv non-worker-rows.tsv

assert_no_temp_files "no temp files remain after --assume-sorted runs"

"$sqliminal" semi-join hosts.tsv - -S > semi-assume-plan
grep 'mktemp' semi-assume-plan >/dev/null
pass "semi-join still stages a stdin key set for the duplicate-key check"

assert_fails "semi-join --assume-sorted still rejects duplicate right keys" \
  sh -c 'exec "$0" --run semi-join hosts.tsv - -S < workers-dupes' "$sqliminal"
# The failed run leaves its staged temp file inspectable by design.
rm -f .sqliminal.tmp.right.*

assert_fails "run and explain are mutually exclusive" \
  "$sqliminal" --run --explain distinct dupes
