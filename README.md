# sqliminal

`sqliminal` is an experiment in SQL-like thinking without a database.

It treats plain text files as relations, lines as rows, fields as columns, and
ordinary Unix tools as the execution engine. The point is not to replace SQL.
The point is to recognize that a surprising amount of useful relational work can
be done with files you can inspect, sort, diff, pipe, resume, and hand to another
person.

This project owes a lot to the designers of Unix and the Unix way: small tools,
plain text, pipes, files, composability, and the idea that powerful systems can
emerge from simple programs with clear contracts.

It also owes its immediate inspiration to Dave Beckett's excellent post,
["Text files as tables"](https://www.dajobe.org/blog/2026/05/01/text-files-as-tables/).
Dave did the hard and practical thing: he recognized the relational shape inside
an operational shell workflow, used it to solve real infrastructure problems,
and then wrote it up clearly enough that the rest of us could see the pattern.
`sqliminal` is an attempt to name that pattern and make it easier to reuse.

## The Idea

A `sqliminal` workflow is a line-oriented relational algebra:

- a file is a table
- a line is a row
- a field is a column
- the first field is usually the key
- sortedness is the main correctness contract
- intermediate files are named, inspectable relations

The execution engine is still the ordinary command-line toolchain: `sort`,
`comm`, `join`, `awk`, `grep`, `uniq`, `wc`, and friends.

## Domain Language

`sqliminal` subcommands are a domain language. They describe operations that can
be implemented by a real CLI, compiled to shell, or simply used as vocabulary
when designing file-backed workflows.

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

Example:

```sh
sqliminal intersect responsive puppet-ok -o responsive-puppet-ok
```

May compile to:

```sh
LC_ALL=C sort -c responsive
LC_ALL=C sort -c puppet-ok
comm -12 responsive puppet-ok > responsive-puppet-ok
```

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

That last point is one of Dave Beckett's sharpest observations: the filesystem
can act as the program counter. If every step materializes a named output, the
working directory tells you how far the computation got.

## Native Formats

Native set format:

```text
host-a
host-b
host-c
```

Native table format is TSV:

```text
host-a	worker	main
host-b	master	dev
host-c	worker	main
```

CSV, XML, JSON, and Markdown can be useful at the edges, but the durable internal
form should stay line-oriented and easy for common command-line tools to parse.

## Safety

The sharp edge is sortedness.

`comm` and `join` require sorted input. If the input is not sorted on the right
key, they can produce plausible-looking wrong answers. A real `sqliminal` tool,
or an agent using the `SKILL.md`, should validate or normalize before relying on
those operations.

Recommended default:

```sh
LC_ALL=C sort
```

## Micro Demo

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

Describe the table schema. `select`, `where`, `count-by`, and `order` accept it
inline with `--schema`, from a file with `--schema-file`, or from standard
input with `--schema -`; positional fields keep working without one:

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

Output:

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

Output:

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

Output:

```text
host-a	worker	main
host-c	worker	main
host-d	worker	exp
```

Count hosts by branch:

```sh
python3 cli/sqliminal.py --run count-by hosts.tsv --field 3 -o branch-counts
cat branch-counts
```

Output:

```text
   1 dev
   1 exp
   2 main
```

Inspect the shell instead of running it:

```sh
python3 cli/sqliminal.py join hosts.tsv workers --fields 1.1,1.2,1.3 -o worker-summary.tsv
```

The prototype prints the generated shell plan. That keeps the compiled form
visible, reviewable, and easy to paste into a normal Unix pipeline.
`--explain` prints the same plan with a comment above each validation,
staging, and cleanup line. Durable outputs are staged in a temp file inside
the output's own directory (so the final `mv` is atomic) and are never
overwritten unless `--force` is passed.

Use it in a pipeline by omitting `-o` and using `-` for standard input:

```sh
python3 cli/sqliminal.py --run where hosts.tsv --expr '$2 == "worker"' |
python3 cli/sqliminal.py --run select - --fields 1,3 |
python3 cli/sqliminal.py --run distinct -
```

Output:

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

`sqliminal pc` makes "the filesystem is the program counter" concrete. It reads
a plan written in the recipe format from [SPEC.md](SPEC.md), inspects the
working directory, and reports how far the plan has executed.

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
(`intersect`, `except`, `union`, `union-all`, `distinct`, or `normalize`).
`pc` is read-only. It reports derived outputs as `done`, `missing`, or `stale`
(older than an input), lists leftover `.sqliminal.tmp.*` files, and exits 0
when everything is fresh, 1 when work remains, and 2 when the next step is
blocked on a missing source file.

## Current State

This repository currently contains:

- [cli/sqliminal.py](cli/sqliminal.py), a small Python sketch compiler for the
  domain language
- [SPEC.md](SPEC.md), the working specification
- [SKILL.md](SKILL.md), an agent-facing domain-language guide
- [tests/sqliminal_semantics_test.sh](tests/sqliminal_semantics_test.sh), shell
  tests for the core operation mappings
- [tests/sqliminal_cli_test.sh](tests/sqliminal_cli_test.sh), tests for the
  prototype compiler
- [tests/sqliminal_sqlite_parity_test.sh](tests/sqliminal_sqlite_parity_test.sh),
  parity tests that compare each operation with the SQL it approximates,
  using SQLite as a dev-time referee (skipped if `sqlite3` is absent)
- [Dave_Beckett_posting.md](Dave_Beckett_posting.md), the local copy of the
  motivating post

Run the current semantic tests with:

```sh
sh tests/sqliminal_semantics_test.sh
sh tests/sqliminal_cli_test.sh
sh tests/sqliminal_sqlite_parity_test.sh
```
