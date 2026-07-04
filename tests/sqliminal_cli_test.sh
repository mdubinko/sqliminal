#!/bin/sh
set -eu

export LC_ALL=C

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
sqliminal="$repo_root/cli/sqliminal.py"
tmp_root="${TMPDIR:-/tmp}/sqliminal-cli-tests.$$"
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

"$sqliminal" --run count-by hosts.tsv --field 3 -o branch-counts
{
  printf '%4d %s\n' 1 dev
  printf '%4d %s\n' 1 exp
  printf '%4d %s\n' 2 main
} > expected
assert_file "count-by --run groups values" branch-counts expected
