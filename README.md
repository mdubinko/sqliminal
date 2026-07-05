# sqliminal

Do database-style work — filtering, joining, counting, comparing — on plain
text files, using standard Unix tools that are already on your machine.

`sqliminal` is three small things:

1. **A vocabulary** for talking about text files as if they were database
   tables: `intersect`, `except`, `join`, `count-by`, and friends.
2. **A command-line tool**, [cli/sqliminal.py](cli/sqliminal.py), that turns
   that vocabulary into short, readable shell scripts built from `sort`,
   `comm`, `join`, `awk`, and `grep` — and can run them for you.
3. **Documentation** that teaches the pattern: [SPEC.md](SPEC.md) for people
   designing with it, [SKILL.md](SKILL.md) for AI agents working in it.

## What it is not

- **Not a database server.** Nothing runs in the background. There is
  nothing to install beyond Python 3, nothing to start, nothing to connect
  to.
- **Not a storage engine, and not a database generator.** Your data stays
  in ordinary text files you can open in any editor, `cat`, `diff`, or
  email to a colleague. sqliminal never converts them into a special
  format.
- **Not a SQL implementation.** You never write SQL. The subcommands
  *approximate* what SQL operations do, and every place they intentionally
  differ is documented in [SPEC.md](SPEC.md) and pinned by tests.

If you already have a real database and it is working, keep it. sqliminal
lives in the gap below that: lists and tables that are already text files,
where standing up a database would be more machinery than the job deserves.

## Sixty seconds

Two lists of server names, one name per line, both alphabetically sorted:

```sh
cat > responsive <<'EOF'
web-1
web-2
web-3
EOF

cat > on-call-plan <<'EOF'
web-2
web-3
web-9
EOF
```

Which servers are on both lists?

```sh
python3 cli/sqliminal.py --run intersect responsive on-call-plan -o both
cat both
```

```text
web-2
web-3
```

Drop the `--run` and sqliminal prints, instead of executing, the exact shell
script it would have run:

```sh
python3 cli/sqliminal.py intersect responsive on-call-plan -o both
```

```text
set -euo pipefail
LC_ALL=C sort -c responsive
LC_ALL=C sort -c on-call-plan
test ! -e both || { echo 'sqliminal: refusing to overwrite both (use --force)' >&2; exit 1; }
tmp=$(mktemp .sqliminal.tmp.both.XXXXXX)
comm -12 responsive on-call-plan > "$tmp"
mv "$tmp" both
```

That script *is* the whole tool. sqliminal is a compiler, not an engine:
`--run` executes exactly the plan it prints and nothing else, and
`--explain` prints the same plan with a comment above every check. The
work is always done by the ordinary Unix tools, in a script short enough
to read before you trust it.

## The Idea

A `sqliminal` workflow treats the pieces you already have as a tiny
database:

- a file is a table
- a line is a row
- a field is a column (tab-separated)
- the first field is usually the key
- sorted order is the main correctness contract
- intermediate results are named files you can inspect

In database terms, this is a line-oriented relational algebra. The
execution engine is the ordinary command-line toolchain: `sort`, `comm`,
`join`, `awk`, `grep`, `uniq`, `wc`, and friends.

## Domain Language

Each subcommand names one operation. If you know SQL, the middle column
maps the vocabulary; if you don't, ignore it — the first and last columns
are the whole story.

| sqliminal concept | SQL-ish syntax | POSIX CLI shape |
| --- | --- | --- |
| `validate` | check table constraints | `test`, `awk`, `sort -c`, `uniq -d` |
| `normalize` | canonical relation form | `awk '/./' input \| LC_ALL=C sort -u` |
| `sort` | key ordering | `LC_ALL=C sort -t "$tab" -k1,1` |
| `distinct` | `SELECT DISTINCT row FROM t` | `LC_ALL=C sort -u t` |
| `union` | `SELECT ... UNION SELECT ...` | `cat a b \| LC_ALL=C sort -u` |
| `union-all` | `SELECT ... UNION ALL SELECT ...` | `cat a b` |
| `intersect` | `SELECT ... INTERSECT SELECT ...` | `comm -12 a b` |
| `except` | `SELECT ... EXCEPT SELECT ...` | `comm -23 a b` |
| `join` | `FROM a JOIN b ON a.k = b.k` | `join -t "$tab" -1 1 -2 1 a b` |
| `semi-join` | `WHERE k IN (SELECT k FROM b)` | `join -t "$tab" a keys` (unique key set) |
| `anti-join` | `WHERE k NOT IN (SELECT k FROM b)` | `join -t "$tab" -v 1 a keys` |
| `left-join` | `FROM a LEFT JOIN b ON a.k = b.k` | `join -a 1 -e '-' -o ... a b` |
| `unmatched` | rows with no matching key | `join -v 1 a b` or `join -v 2 a b` |
| `select` | `SELECT col1, col2 FROM t` | `awk -F '\t' '{ print $1, $2 }'` |
| `where` | `WHERE predicate` | `awk -F '\t' 'predicate'` or `grep` |
| `count-by` | `GROUP BY col COUNT(*)` | `awk '{ print key }' \| sort \| uniq -c` |
| `order` | `ORDER BY col1, col2` | `sort -t "$tab" -k2,2 -k1,1` |
| `limit` | `LIMIT n` | `head -n` |
| `pc` | execution state of a plan | inspect existing, missing, and stale files |

## Why Files?

Files make the query plan visible.

You can:

- `cat` an intermediate relation
- `wc -l` it
- `head` it
- `diff` it against yesterday's run
- attach it to a ticket
- delete one derived file and recompute only that step
- stop a run, inspect the directory, and resume

That last point is one of Dave Beckett's sharpest observations: the
filesystem can act as the program counter. If every step materializes a
named output, the working directory tells you how far the computation got.
The `pc` subcommand below makes that concrete.

## Safety

The sharp edge of this whole style is sortedness. `comm` and `join`
require sorted input, and if the input is not sorted on the right key they
do not error — they produce plausible-looking wrong answers.

sqliminal treats that as the failure mode the tool exists to prevent, and
the protections are compiled into every plan rather than left as advice:

- every `comm`/`join` plan begins with `LC_ALL=C sort -c` checks and fails
  loudly on unsorted input
- durable outputs are staged in a temp file in the output's own directory
  and renamed into place, so an interrupted run never leaves a
  half-written relation
- plans refuse to overwrite an existing output unless you pass `--force`
- `semi-join` rejects duplicate keys in its key set, because duplicates
  would silently multiply rows

The sortedness checks are the default, not a mandate. Every
order-dependent subcommand also accepts `-S` / `--assume-sorted`, which
compiles a plan with no `sort -c` lines; the plan records the assumption
as a comment instead, so an inspected plan never looks like a checked one.
Use it when sortedness is guaranteed by something outside the plan — most
often because the input is the output of another sqliminal set operation,
which is always `LC_ALL=C` sorted. As a bonus, a trusted `-` input is
passed straight to `comm`/`join` instead of being materialized to a temp
file first, so chained commands truly stream:

```sh
python3 cli/sqliminal.py --run except all-hosts excluded |
python3 cli/sqliminal.py --run intersect - responsive -S -o candidates
```

The trade-off is exactly the failure mode described above: if the
assumption is wrong, you get plausible-looking wrong answers, not an
error. The "Output Order Guarantees" table in [SPEC.md](SPEC.md) lists
which outputs are safe to chain this way.

Generated plans target `bash` (they use `set -euo pipefail`), which is why
`--run` invokes bash rather than `sh`.

## Native Formats

Native set format, one key per line:

```text
host-a
host-b
host-c
```

Native table format is TSV (tab-separated):

```text
host-a	worker	main
host-b	master	dev
host-c	worker	main
```

A `-` by convention means "no value" (what SQL calls NULL). CSV, XML,
JSON, and Markdown can be useful at the edges, but the durable internal
form should stay line-oriented and easy for common command-line tools to
parse.

## Tour of the CLI

Create a tiny native TSV table:

```sh
cat > hosts.tsv <<'EOF'
host-a	worker	main	5.10	-	managed
host-b	master	dev	5.15	T123	managed
host-c	worker	main	5.10	-	decom
host-d	worker	exp	6.1	-	managed
EOF
```

Create a one-column set relation:

```sh
cat > workers <<'EOF'
host-a
host-c
host-d
EOF
```

Describe the table schema. `select`, `where`, `count-by`, and `order`
accept it inline with `--schema`, from a file with `--schema-file`, or from
standard input with `--schema -`; positional fields keep working without
one:

```sh
schema='fields=hostname,role,branch,kernel,ticket,lifecycle; key=hostname; delimiter=tab; null=-'
```

With that schema, field `1` is `hostname`, field `2` is `role`, field `3` is
`branch`, field `5` is `ticket`, and field `6` is `lifecycle`.

Project host and role:

```sh
python3 cli/sqliminal.py --run select hosts.tsv --fields 1,2 -o host-role.tsv
cat host-role.tsv
```

```text
host-a	worker
host-b	master
host-c	worker
host-d	worker
```

Find managed hosts without a service ticket:

```sh
python3 cli/sqliminal.py --run where hosts.tsv \
  --expr '$6 == "managed" && $5 == "-"' \
  -o managed-without-ticket.tsv
cat managed-without-ticket.tsv
```

```text
host-a	worker	main	5.10	-	managed
host-d	worker	exp	6.1	-	managed
```

Join the table to the worker set and export a smaller relation:

```sh
python3 cli/sqliminal.py --run join hosts.tsv workers \
  --fields 1.1,1.2,1.3 \
  -o worker-summary.tsv
cat worker-summary.tsv
```

```text
host-a	worker	main
host-c	worker	main
host-d	worker	exp
```

Or schema-aware, joining by name. `--fields` sides are `left`/`right` (or
`1`/`2`), and a right side without a schema is treated as a key set:

```sh
python3 cli/sqliminal.py --run --force join hosts.tsv workers \
  --schema "$schema" --on hostname \
  --fields left.hostname,left.role,left.branch \
  -o worker-summary.tsv
```

`--force` is needed here because the file already exists: plans refuse to
overwrite an existing output without it.

Count hosts by branch:

```sh
python3 cli/sqliminal.py --run count-by hosts.tsv --field 3 -o branch-counts
cat branch-counts
```

```text
   1 dev
   1 exp
   2 main
```

Use it in a pipeline by omitting `-o` and using `-` for standard input:

```sh
python3 cli/sqliminal.py --run where hosts.tsv --expr '$2 == "worker"' |
python3 cli/sqliminal.py --run select - --fields 1,3 |
python3 cli/sqliminal.py --run distinct -
```

```text
host-a	main
host-c	main
host-d	exp
```

The schema-aware form works today:

```sh
python3 cli/sqliminal.py --run where hosts.tsv \
  --schema "$schema" \
  --expr 'role == "worker"' |
python3 cli/sqliminal.py --run select - --schema "$schema" --fields hostname,branch |
python3 cli/sqliminal.py --run distinct -
```

## Program Counter

`sqliminal pc` makes "the filesystem is the program counter" concrete. It
reads a plan written in the recipe format from [SPEC.md](SPEC.md), inspects
the working directory, and reports how far the plan has executed.

```text
derive candidate-step-1
from all-hosts
except excluded

derive candidate-rekick
from candidate-step-1
intersect responsive
```

```sh
python3 cli/sqliminal.py pc rekick.plan
```

```text
Plan: rekick.plan

done     all-hosts
done     excluded
done     responsive
done     candidate-step-1    all-hosts EXCEPT excluded
missing  candidate-rekick    candidate-step-1 INTERSECT responsive

Next:
  sqliminal intersect candidate-step-1 responsive -o candidate-rekick
```

Each `derive` block names one output, one `from` input, and one operation
(`intersect`, `except`, `union`, `union-all`, `semi-join`, `anti-join`,
`distinct`, or `normalize`). `pc` is read-only. It reports derived outputs
as `done`, `missing`, or `stale` (older than an input), lists leftover
`.sqliminal.tmp.*` files, and exits 0 when everything is fresh, 1 when work
remains, and 2 when the next step is blocked on a missing source file.

## Using SKILL.md with an AI Agent

[SKILL.md](SKILL.md) is an instruction file for AI coding agents, in the
format used by Claude Code and similar tools. You don't run it — you give
it to an agent:

- **Claude Code:** copy it into a project as
  `.claude/skills/sqliminal/SKILL.md`. The agent loads it automatically
  when a task matches its description.
- **Anything else:** paste its contents into the agent's context.

An agent with the skill loaded speaks the sqliminal vocabulary and follows
its safety rules: it validates sort order before `comm` and `join`, prefers
named intermediate files, and can compile `sqliminal <subcommand>`
invocations into plain shell even on machines where this CLI is not
installed. It reads equally well as a one-page cheat sheet for humans.

## When To Use It — And When Not To

Reach for sqliminal when the inputs are already line-oriented text — host
lists, logs, exports, inventories — the pipeline is short enough to hold in
your head, and you want every intermediate result inspectable, diffable,
and attachable to a ticket.

Reach for SQLite or another real database when the schema is complex or
long-lived, joins are numerous or performance-sensitive, the data has hard
CSV/quoting cases, correctness depends on real types, or the workflow has
grown into a program that wants tests, modules, and named columns.
[SPEC.md](SPEC.md) keeps the full version of both lists, along with the
documented ways sqliminal's semantics intentionally differ from SQL.

## Credits

The pattern comes from Dave Beckett's post
["Text files as tables"](https://www.dajobe.org/blog/2026/05/01/text-files-as-tables/),
which distilled years of operating real infrastructure on sorted text files
into a clear mental model. Dave did the hard and practical thing: he
recognized the relational shape inside an operational shell workflow, used
it to solve real problems, and wrote it up clearly enough that the rest of
us could see the pattern. sqliminal is an attempt to name that pattern and
make it easier to reuse — the load-bearing ideas here (sortedness as the
correctness contract, `-` as the null sentinel, named inspectable
intermediates, the filesystem as program counter) are his observations,
implemented.

A copy of the post is archived in
[Dave_Beckett_posting.md](Dave_Beckett_posting.md) with attribution; the
text remains © Dave Beckett and the copy will be removed or replaced with a
summary on request.

This project also owes the obvious debt to the designers of Unix and the
Unix way: small tools, plain text, pipes, files, and the idea that powerful
systems can emerge from simple programs with clear contracts.

## Current State

Suggested reading order: this README, then try the demos above, then
[SPEC.md](SPEC.md) for the design and its SQL divergences,
[SKILL.md](SKILL.md) for the agent-facing rules, and
[Dave_Beckett_posting.md](Dave_Beckett_posting.md) for where it all came
from.

This repository contains:

- [cli/sqliminal.py](cli/sqliminal.py), a small Python compiler for the
  domain language
- [SPEC.md](SPEC.md), the working specification
- [SKILL.md](SKILL.md), an agent-facing domain-language guide
- [tests/sqliminal_semantics_test.sh](tests/sqliminal_semantics_test.sh), shell
  tests for the core operation mappings
- [tests/sqliminal_cli_test.sh](tests/sqliminal_cli_test.sh), tests for the
  compiler and its safety contract
- [tests/sqliminal_sqlite_parity_test.sh](tests/sqliminal_sqlite_parity_test.sh),
  parity tests that compare each operation with the SQL it approximates,
  using SQLite as a dev-time referee (skipped if `sqlite3` is absent)
- [Dave_Beckett_posting.md](Dave_Beckett_posting.md), the local copy of the
  motivating post

Run the tests with:

```sh
sh tests/sqliminal_semantics_test.sh
sh tests/sqliminal_cli_test.sh
sh tests/sqliminal_sqlite_parity_test.sh
```
