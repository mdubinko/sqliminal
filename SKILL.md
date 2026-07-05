---
name: sqliminal
description: Use when designing, explaining, testing, or compiling sqliminal workflows: SQL-like operations over plain text files using common CLI tools such as sort, comm, join, awk, grep, uniq, and wc. Trigger when the user asks for sqliminal commands, line-oriented relational algebra, file-backed query plans, sorted text table operations, or shell pipelines with approximate SQL semantics and no database.
---

# sqliminal

(Reading this as a human? This file is written for AI agents — see the
[README](README.md) for orientation and how to install it as a skill. It
also works as a one-page cheat sheet for the pattern.)

Use this skill to work in the `sqliminal` domain language: SQL-like relational
operations over plain text files, with no database. If a real `sqliminal`
executable exists, use it. If it does not, compile `sqliminal <subcommand>`
invocations into ordinary shell using the mappings below.

Do not treat subcommands as slash commands. They are vocabulary for planning and
compiling shell.

## Core Rules

- A relation is a text file.
- A row is one physical line.
- Native sets are one key per line.
- Native tables are TSV.
- The default key is field 1.
- Durable intermediate results should be named files.
- Use `LC_ALL=C` for sort-sensitive operations.
- Validate sortedness before `comm` and `join`, unless the user explicitly uses
  `-S` / `--assume-sorted`.
- Prefer `normalize` when converting raw input into a canonical relation.
- Prefer SQLite when the workflow needs complex schemas, typed values, indexes,
  many branches, or full outer joins.

## Operation Catalog

| sqliminal | Compile to | Notes |
| --- | --- | --- |
| `validate` | `test`, `awk`, `sort -c`, `uniq -d` | check invariants without rewriting |
| `normalize` | `awk`/`grep` plus `sort` or `sort -u` | canonical relation output |
| `sort` | `sort` | key/invariant ordering |
| `distinct` | `sort -u` | whole-line distinct by default |
| `union` | `cat ... \| sort -u` | distinct union |
| `union-all` | `cat ...` | preserve duplicates |
| `intersect` | `comm -12` | sorted inputs required |
| `except` | `comm -23` | sorted inputs required |
| `join` | `join` | sorted by join key |
| `semi-join` | `join` with a unique key set | keep left rows with matching keys |
| `anti-join` | `join -v 1` with a key set | keep left rows without matching keys |
| `left-join` | `join -a 1 -e <null> -o ...` | planned; use explicit output fields |
| `unmatched` | `join -v 1` or `join -v 2` | reconciliation/debugging |
| `select` | `awk` or `cut` | projection |
| `where` | `awk` or `grep` | row filtering |
| `count-by` | `awk \| sort \| uniq -c` | grouped count |
| `order` | `sort` | presentation ordering |
| `limit` | `head` | row limit |
| `pc` | inspect plan outputs and inputs | filesystem program counter |

## Compilation Patterns

Intersection:

```sh
LC_ALL=C sort -c a
LC_ALL=C sort -c b
comm -12 a b > both
```

Difference:

```sh
LC_ALL=C sort -c all
LC_ALL=C sort -c excluded
comm -23 all excluded > allowed
```

Union:

```sh
cat hadoop-workers hbase-workers | LC_ALL=C sort -u > all-workers
```

Normalize a one-column set (`awk '/./'` drops empty lines but, unlike
`grep -v '^$'`, still exits 0 when the input is empty):

```sh
awk '/./' raw-hosts | LC_ALL=C sort -u > hosts
```

Project TSV fields:

```sh
awk -F '\t' 'BEGIN { OFS="\t" } { print $1, $2 }' all-data.tsv > host-role.tsv
```

Filter TSV rows:

```sh
awk -F '\t' '$6 == "managed" && $5 == "-" { print $1 }' all-data.tsv > managed-without-ticket
```

Inner join:

```sh
LC_ALL=C sort -c -t "$(printf '\t')" -k1,1 all-data.tsv
LC_ALL=C sort -c hadoop-workers
join -t "$(printf '\t')" -1 1 -2 1 -o 1.1,1.2 all-data.tsv hadoop-workers > hadoop-workers-role.tsv
```

Left join:

```sh
join -t "$(printf '\t')" -1 1 -2 1 -a 1 -e '-' -o 1.1,1.2,2.2 left.tsv right.tsv > joined.tsv
```

Semi-join (right side must be a sorted, unique key set; duplicate keys would
multiply left rows):

```sh
LC_ALL=C sort -c -t "$(printf '\t')" -k1,1 all-data.tsv
LC_ALL=C sort -c hadoop-workers
LC_ALL=C join -t "$(printf '\t')" -1 1 -2 1 all-data.tsv hadoop-workers > worker-rows.tsv
```

Anti-join (duplicate right keys are harmless here):

```sh
LC_ALL=C join -t "$(printf '\t')" -1 1 -2 1 -v 1 all-data.tsv hadoop-workers > non-worker-rows.tsv
```

Count by field:

```sh
awk -F '\t' '{ print $3 }' all-data.tsv | LC_ALL=C sort | uniq -c > hosts-by-branch
```

Order for display:

```sh
sort -t "$(printf '\t')" -k2,2 -k1,1 all-data.tsv > all-data-by-role.tsv
```

Limit:

```sh
head -20 all-data.tsv > first-20.tsv
```

## Safety Defaults

When compiling to shell:

- write durable outputs to a temp file, then `mv` into place
- create temp files on the same filesystem as the target
- refuse to overwrite existing outputs unless the user asks for it
- make validation failures loud
- keep generated shell readable
- use POSIX shell where practical; use Bash only when it materially helps

Example durable output pattern:

```sh
set -euo pipefail
LC_ALL=C sort -c a
LC_ALL=C sort -c b
tmp=$(mktemp .sqliminal.tmp.both.XXXXXX)
comm -12 a b > "$tmp"
mv "$tmp" both
```

## Composability

Support Unix composition:

- `-` as input means stdin.
- absence of `-o` means stdout.
- `-o file` means durable file output.
- stdout output is composable but carries no sidecar metadata.

For stream inputs to `comm` or `join`, either sort/materialize the stream first
or require the user to opt into `-S` / `--assume-sorted`. With the flag, skip
the `sort -c` checks and pass a `-` input straight to `comm`/`join` with no
temp staging, so chained commands stream. Exception: `semi-join` still stages a
stdin key set, because the duplicate-key check must read it before the join
does — that check is not a sortedness check and the flag does not disable it.

`-S` is safe exactly when the input order is guaranteed outside the plan —
usually because it is the output of `intersect`, `except`, `union`,
`distinct`, or `normalize`, which is always `LC_ALL=C` whole-line sorted.
`join`/`left-join` output is ordered by the join key but not whole-line
sorted; `normalize` it before chaining into a set operation. If the
assumption is wrong, `comm` and `join` produce plausible wrong answers, not
errors.

## Workspaces and `pc`

Use directories as workspaces when a plan has many files:

```text
schema/
input/
derived/
meta/
plans/
tmp/
```

`sqliminal pc` means inspect the filesystem as a program counter for a plan.
Report existing inputs, completed outputs, missing outputs, stale outputs, stale
temp files, and the next runnable command. It is read-only and narrower than
`status`.

## Formats

- Native set format: one key per line.
- Native table format: TSV.
- Whitespace-delimited files are ad-hoc only.
- CSV is import/export, not native execution.
- Markdown is for preview/describe output.
- XML is import-adapter territory, not core relational execution.

## Testing

Before changing the operation mappings, run:

```sh
sh tests/sqliminal_semantics_test.sh
sh tests/sqliminal_sqlite_parity_test.sh
```

Use SQLite only as a parity-test referee or an explicit escape hatch, not as
the runtime engine for sqliminal workflows. Remember the documented
divergences: `intersect`/`except` are multiset operations, and all ordering
is bytewise text ordering.
