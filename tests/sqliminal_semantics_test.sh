#!/bin/sh
set -eu

export LC_ALL=C

tmp_root="${TMPDIR:-/tmp}/sqliminal-tests.$$"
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

assert_fails() {
  name="$1"
  shift

  if "$@" >/dev/null 2>&1; then
    fail "$name"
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

cat > empty <<'EOF'
EOF

cat > unsorted <<'EOF'
bravo
alpha
charlie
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

cat > expected <<'EOF'
bravo
echo
EOF
comm -12 a b > actual
assert_file "intersect maps to comm -12" actual expected

cat > expected <<'EOF'
alpha
charlie
EOF
comm -23 a b > actual
assert_file "except maps to comm -23" actual expected

cat > expected <<'EOF'
alpha
bravo
charlie
delta
echo
foxtrot
EOF
cat a b | sort -u > actual
assert_file "union maps to cat plus sort -u" actual expected

cat > repeated <<'EOF'
bravo
alpha
bravo
alpha
EOF
cat > expected <<'EOF'
alpha
bravo
EOF
sort -u repeated > actual
assert_file "distinct maps to sort -u" actual expected

cat > expected <<'EOF'
host-a	worker
host-b	master
host-c	worker
host-d	worker
EOF
awk -F '\t' 'BEGIN { OFS="\t" } { print $1, $2 }' hosts.tsv > actual
assert_file "select projects fields" actual expected

cat > expected <<'EOF'
host-a
host-d
EOF
awk -F '\t' '$6 == "managed" && $5 == "-" { print $1 }' hosts.tsv > actual
assert_file "where filters rows with null sentinel" actual expected

cat > expected <<'EOF'
host-a	worker	main	5.10	-	managed
host-c	worker	main	5.10	-	decom
host-d	worker	exp	6.1	-	managed
EOF
join -t "$(printf '\t')" -1 1 -2 1 hosts.tsv workers > actual
assert_file "join maps to inner equi-join" actual expected

cat > expected <<'EOF'
host-a	worker	rack-1
host-b	master	rack-2
host-c	worker	-
host-d	worker	-
EOF
join -t "$(printf '\t')" -1 1 -2 1 -a 1 -e '-' -o 1.1,1.2,2.2 hosts.tsv role_info.tsv > actual
assert_file "left-join keeps unmatched left rows" actual expected

cat > expected <<'EOF'
host-c	worker	main	5.10	-	decom
host-d	worker	exp	6.1	-	managed
EOF
join -t "$(printf '\t')" -1 1 -2 1 -v 1 hosts.tsv role_info.tsv > actual
assert_file "unmatched reports left rows with no right key" actual expected

cat > expected <<'EOF'
host-a	worker	main	5.10	-	managed
host-c	worker	main	5.10	-	decom
host-d	worker	exp	6.1	-	managed
EOF
join -t "$(printf '\t')" -1 1 -2 1 hosts.tsv workers > actual
assert_file "semi-join maps to join against a key set" actual expected

cat > expected <<'EOF'
host-b	master	dev	5.15	T123	managed
EOF
join -t "$(printf '\t')" -1 1 -2 1 -v 1 hosts.tsv workers > actual
assert_file "anti-join maps to join -v 1 against a key set" actual expected

join -t "$(printf '\t')" -1 1 -2 1 hosts.tsv workers > semi
join -t "$(printf '\t')" -1 1 -2 1 -v 1 hosts.tsv workers > anti
cat semi anti | sort > actual
sort hosts.tsv > expected
assert_file "property: semi-join and anti-join partition the left relation" actual expected

# POSIX leaves uniq -c count padding unspecified (BSD and GNU differ),
# so strip leading blanks before comparing.
cat > expected <<'EOF'
1 dev
1 exp
2 main
EOF
awk -F '\t' '{ print $3 }' hosts.tsv | sort | uniq -c | sed 's/^ *//' > actual
assert_file "count-by maps to sort plus uniq -c" actual expected

cat > expected <<'EOF'
host-b	master	dev	5.15	T123	managed
host-d	worker	exp	6.1	-	managed
host-a	worker	main	5.10	-	managed
host-c	worker	main	5.10	-	decom
EOF
sort -t "$(printf '\t')" -k2,2 -k3,3 hosts.tsv > actual
assert_file "order supports multiple sort keys" actual expected

cat > expected <<'EOF'
host-a	worker	main	5.10	-	managed
host-b	master	dev	5.15	T123	managed
EOF
head -2 hosts.tsv > actual
assert_file "limit maps to head" actual expected

awk '/./' repeated | sort -u > actual
cat > expected <<'EOF'
alpha
bravo
EOF
assert_file "normalize for set removes duplicates and sorts" actual expected

awk '/./' empty | sort -u > actual
assert_file "normalize of an empty relation is empty" actual empty

sort -c a
assert_fails "validation catches unsorted set input" sort -c unsorted

comm -23 a b | comm -12 - b > actual
assert_file "property: (A except B) intersect B is empty" actual empty

cat > expected <<'EOF'
host-a
host-c
host-d
EOF
awk -F '\t' '$2 == "worker" { print $1 }' hosts.tsv | sort -u > actual
assert_file "pipeline composition produces sorted key stream" actual expected
