# sqliminal

This is the working design specification. New here? Start with the
[README](README.md), which explains what sqliminal is (and is not) and
walks through the tool; this document records the design decisions,
operation catalog, and testing contract behind it.

`sqliminal` is a small SQL-like processing model for plain text files. It uses no
database server, no embedded database, and no runtime beyond common command-line
tools such as `sort`, `comm`, `join`, `awk`, `grep`, `cut`, `paste`, `sed`,
`uniq`, and `wc`.

The goal is approximate SQL semantics for data that is already line-oriented:
host lists, logs, inventory dumps, exports, manifests, and other operational
files. The system favors inspectable intermediate files over optimizer magic.

## Non-Goals

- No SQL parser is required for the first version.
- No query optimizer.
- No concurrent execution model.
- No transactions.
- No indexes beyond sorted files.
- No automatic type system.
- No general nested relational algebra engine.
- No support for arbitrary CSV edge cases unless an explicit CSV tool is added.

## Core Model

A relation is a text file.

A tuple is one physical line.

A field is a delimited segment within a line.

The default delimiter is tab. Whitespace-delimited input may be accepted for
ad-hoc use, but durable relations should use tabs or another explicit delimiter.

The default key is field 1.

A relation may be either:

- `set`: one-column row set, usually one key per line.
- `table`: multi-column row set with a declared schema.

All set and join operations require sorted input on the relevant key. This is
the central correctness contract.

## Design Principle

Every named operation should materialize a named file.

That gives the system its main advantages:

- Every intermediate result can be inspected with `head`, `wc -l`, `diff`, and
  `cat`.
- A failed run can resume by observing which files already exist.
- Removing a derived file invalidates only that stage.
- The working directory is both data store and execution state.

## Schemas

`sqliminal` should support lightweight schema definition. A schema names fields,
declares the delimiter, identifies key fields, and records sort requirements.

Example:

```text
relation all_data
file all-data.tsv
delimiter tab
fields hostname role puppet_branch kernel service_ticket lifecycle
key hostname
sorted_by hostname
null -
```

For one-column set files:

```text
relation hadoop_workers
file hadoop-workers
fields hostname
key hostname
sorted_by hostname
```

Schema files are metadata for humans and wrappers. They do not turn the system
into a database. The backing data remains ordinary text.

Schemas should not be limited to files. For composability, commands should
eventually accept schema information from:

- `--schema-file hosts.schema`
- `--schema 'fields=hostname,role,branch; key=hostname; delimiter=tab; null=-'`
- `--schema -` to read the schema from standard input

The file form is useful for durable relations. The string or stdin form is
better for pipelines, process substitution, generated plans, and one-off
commands.

## Nulls and Empty Fields

Durable files should not rely on empty whitespace columns. A relation should
declare a null sentinel, defaulting to `-`.

Approximate SQL semantics:

- `-` means `NULL` when the schema declares `null -`.
- `field = -` approximates `IS NULL`.
- `field != -` approximates `IS NOT NULL`.
- Empty physical fields are allowed only with explicit delimiters such as tabs.

This avoids the ambiguity of collapsed whitespace.

## Ordering Contract

The system must treat sort order as part of relation validity.

Operations based on `comm` require both inputs sorted using compatible collation.

Operations based on `join` require both inputs sorted by the join key using
compatible collation and delimiter settings.

Recommended default:

```sh
LC_ALL=C sort
```

The implementation should either:

- sort inputs before operations that require ordering, or
- validate and fail when declared sorted inputs are not sorted.

Silent wrong answers are the main failure mode this project must prevent.

## Operation Set

### SELECT

Projection maps to field selection.

Useful tools:

- `awk`
- `cut`

Example semantics:

```sql
SELECT hostname, role FROM all_data;
```

Equivalent shape:

```sh
awk -F '\t' 'BEGIN { OFS="\t" } { print $1, $2 }' all-data.tsv
```

### WHERE

Selection maps to line or field predicates.

Useful tools:

- `awk` for field-aware predicates
- `grep` for line predicates

Example semantics:

```sql
SELECT hostname
FROM all_data
WHERE lifecycle = 'managed'
  AND service_ticket IS NULL;
```

Equivalent shape:

```sh
awk -F '\t' '$6 == "managed" && $5 == "-" { print $1 }' all-data.tsv
```

Supported first-version predicates should include:

- equality
- inequality
- regex match
- regex non-match
- numeric comparisons through `awk`
- null sentinel checks
- boolean `AND`

`OR` can be supported, but should be treated cautiously because it often makes
pipeline composition less inspectable.

### DISTINCT

Approximate SQL:

```sql
SELECT DISTINCT hostname FROM all_data;
```

Command shape:

```sh
sort -u
```

### UNION

Approximate SQL:

```sql
SELECT hostname FROM hadoop_workers
UNION
SELECT hostname FROM hbase_workers;
```

Command shape:

```sh
cat hadoop-workers hbase-workers | LC_ALL=C sort -u
```

`UNION ALL` may be represented as concatenation without `sort -u`, but most
set-oriented workflows should prefer distinct union.

### INTERSECT

Approximate SQL:

```sql
SELECT hostname FROM a
INTERSECT
SELECT hostname FROM b;
```

Command shape:

```sh
comm -12 a b
```

### EXCEPT

Approximate SQL:

```sql
SELECT hostname FROM a
EXCEPT
SELECT hostname FROM b;
```

Command shape:

```sh
comm -23 a b
```

This is also the primitive for anti-joins over one-column key sets.

### JOIN

Inner equi-join maps to POSIX `join`.

Approximate SQL:

```sql
SELECT all_data.hostname, all_data.role
FROM all_data
JOIN hadoop_workers
  ON all_data.hostname = hadoop_workers.hostname;
```

Command shape:

```sh
join -t "$(printf '\t')" -1 1 -2 1 -o 1.1,1.2 all-data.tsv hadoop-workers
```

Supported first-version joins:

- inner join
- semi-join with `join` against a unique key set (`comm -12` for key sets)
- anti-join with `join -v 1` against a key set (`comm -23` for key sets)

Possible later joins:

- left join with `join -a`
- unmatched rows with `join -v`

Outer joins are possible but should not be a first-class goal unless a real use
case appears.

### LEFT JOIN

Left joins are useful enough to name, but they should not be part of the minimal
core until inner, semi, and anti joins are solid.

Approximate SQL:

```sql
SELECT left.key, left.value, right.value
FROM left
LEFT JOIN right ON left.key = right.key;
```

Command shape:

```sh
join -t "$(printf '\t')" -1 1 -2 1 -a 1 -e '-' -o 1.1,1.2,2.2 left.tsv right.tsv
```

Notes:

- `-a 1` keeps unmatched rows from the left input.
- `-e '-'` fills missing output fields with the declared null sentinel.
- explicit `-o` is strongly preferred so output columns remain stable.
- duplicate keys multiply rows, matching SQL join behavior.
- both inputs must still be sorted by join key.

Right joins should be represented by swapping inputs and using `left-join`.
Full outer joins are possible to synthesize, but they are outside the first
version. Repeated need for full joins is a signal to consider SQLite.

### UNMATCHED

Unmatched-row operations are useful for reconciliation and debugging.

Command shapes:

```sh
join -v 1 left.tsv right.tsv
join -v 2 left.tsv right.tsv
```

These approximate "left rows with no matching right key" and "right rows with no
matching left key". For one-column key sets, `except` is usually clearer.

### GROUP BY

The simple aggregation primitive is count by key.

Approximate SQL:

```sql
SELECT puppet_branch, COUNT(*)
FROM all_data
GROUP BY puppet_branch
ORDER BY COUNT(*) DESC;
```

Command shape:

```sh
awk -F '\t' '{ print $3 }' all-data.tsv | LC_ALL=C sort | uniq -c | sort -nr
```

First-version aggregate support:

- `COUNT(*)`
- `COUNT(field)` where non-null means field is not the null sentinel
- simple grouped sums through `awk`

Anything beyond that should be explicit `awk`, not hidden behind fake SQL.

### ORDER BY

Ordering maps to `sort`.

Approximate SQL:

```sql
SELECT hostname, role
FROM all_data
ORDER BY role, hostname;
```

Command shape:

```sh
sort -t "$(printf '\t')" -k2,2 -k1,1
```

Supported ordering:

- lexical ascending
- lexical descending
- numeric ascending
- numeric descending
- multi-key ordering

The implementation must distinguish display ordering from key ordering. A file
sorted for presentation may no longer be valid input for `comm` or `join` on its
original key unless the presentation order is also the key order.

### LIMIT

Approximate SQL:

```sql
SELECT hostname FROM all_hosts LIMIT 20;
```

Command shape:

```sh
head -20
```

`OFFSET` is possible with `tail` plus `head`, but it is not central to the model.

### Nested Queries

Nested queries should be represented as named intermediate files.

Approximate SQL:

```sql
SELECT hostname
FROM all_hosts
WHERE hostname NOT IN (SELECT hostname FROM excluded)
  AND hostname IN (SELECT hostname FROM responsive)
  AND hostname IN (SELECT hostname FROM puppet_ok);
```

Materialized form:

```text
candidate_step_1 = all_hosts EXCEPT excluded
candidate_step_2 = candidate_step_1 INTERSECT responsive
candidate_rekick = candidate_step_2 INTERSECT puppet_ok
```

This is the preferred expression of nesting in `sqliminal`: turn subqueries into
named files. The result is less compact than SQL, but easier to inspect and
resume.

## Query Description Format

The project may eventually define a tiny declarative format, but it should not
begin with a SQL parser. A simple recipe format is a better fit.

Example:

```text
derive candidate_step_1
from all_hosts
except excluded

derive candidate_step_2
from candidate_step_1
intersect responsive

derive candidate_rekick
from candidate_step_2
intersect puppet_ok
```

For table operations:

```text
derive managed_without_ticket
from all_data
where lifecycle = managed
where service_ticket is null
select hostname
distinct
sort hostname
```

This format is intentionally SQL-ish without pretending to be SQL.

## CLI Wrapper

A practical first implementation should be a thin CLI wrapper around the core
relational primitives. The CLI should make operations easier to spell, validate
their preconditions, and materialize named outputs.

The CLI is not a SQL parser. It is a safer vocabulary for common operations that
would otherwise be written directly as `comm`, `join`, `sort`, `awk`, and
related commands.

The CLI may be implemented as a compiler to shell. In that model, `sqliminal`
parses a small operation description, resolves schema fields, validates the
plan, and emits a Bash-compatible script or command sequence. Running the plan is
then just executing the generated shell.

This keeps the project honest: the execution engine is still the ordinary
command-line toolchain.

The subcommands also define a domain language. A `SKILL.md` implementation may
understand invocations such as `sqliminal intersect a b -o both` even before a
real `sqliminal` executable exists. In that case, the skill should compile the
domain-language invocation into ordinary shell using this catalog. These names
should not be treated as slash commands or host-specific commands.

## CLI Operation Catalog

This catalog is the source of truth for subcommands that may appear after
`sqliminal`.

The preferred name is `normalize`, not `canonize`. `normalize` is common data
processing language and describes the operation directly: convert input into the
canonical physical form required by a relation or schema.

| Subcommand | SQL-ish Meaning | Command-Line Shape | Notes |
| --- | --- | --- | --- |
| `validate` | check relation invariants | `test`, `awk`, `sort -c`, `uniq -d` | non-mutating; fails loudly |
| `normalize` | canonicalize a relation | `awk`, `grep`, `sort`, `sort -u` | validates, cleans allowed issues, sorts by declared key |
| `sort` | `ORDER BY` / key ordering | `sort` | lower-level than `normalize` |
| `distinct` | `SELECT DISTINCT` | `sort -u` | for whole-line distinctness unless schema says otherwise |
| `union` | `UNION` | `cat ... \| sort -u` | distinct union by default |
| `union-all` | `UNION ALL` | `cat ...` | preserves duplicates and order of inputs |
| `intersect` | `INTERSECT` | `comm -12` | requires sorted inputs |
| `except` | `EXCEPT` / anti-set | `comm -23` | requires sorted inputs |
| `join` | inner equi-join | `join` | requires inputs sorted by join key |
| `semi-join` | left rows with matching keys | `join` against a key set | right side must be a unique key set; for one-column lefts `comm -12` is equivalent |
| `anti-join` | left rows without matching keys | `join -v 1` against a key set | duplicate right keys are harmless; for one-column lefts `comm -23` is equivalent |
| `left-join` | `LEFT JOIN` | `join -a 1 -e <null> -o ...` | planned; useful but more fiddly than inner join |
| `unmatched` | unmatched rows from one side | `join -v 1` / `join -v 2` | useful for diagnostics and reconciliation |
| `select` | projection | `awk`, `cut` | selects fields, not rows |
| `where` | selection | `awk`, `grep` | filters rows |
| `count-by` | `GROUP BY ... COUNT(*)` | `awk \| sort \| uniq -c` | first aggregate primitive |
| `order` | presentation ordering | `sort` | may break key-sorted invariant |
| `limit` | `LIMIT` | `head` | optionally paired with `tail` for offset later |
| `import-csv` | convert CSV to native table | Python `csv`, `mlr`, or `csvkit` | adapter, not core runtime |
| `export-csv` | convert native table to CSV | Python `csv`, `mlr`, or `csvkit` | adapter, not core runtime |
| `preview` | display relation for humans | `head`, `column`, Markdown output | display only |
| `describe` | display schema/relation metadata | generated text or Markdown | no data transformation |
| `init` | create workspace layout | `mkdir` | optional convenience |
| `clean` | remove stale temp files | `find` or internal cleanup | must avoid deleting real relations |
| `status` | summarize workspace files | file checks and metadata | broader than `pc` |
| `pc` | show plan program counter | plan graph plus filesystem state | read-only resume/status aid |
| `explain` | show plan | generated shell/comments | may be a global flag or subcommand |
| `compile` | emit executable shell | generated shell | may be a global flag or subcommand |

The operations that require sorted input check it with `sort -c` by default;
`-S` / `--assume-sorted` skips the checks and lets a stdin input stream (see
Sortedness in Pipelines).

`sort` and `order` are intentionally distinct. `sort` prepares or preserves a
relation's declared key ordering. `order` is presentation-oriented and may
produce an output that is no longer safe as input to `comm` or `join` without
re-sorting by key.

`normalize` is the operation that turns input into a canonical relation.

For a one-column set relation, it may be equivalent to:

```sh
awk '/./' hosts | LC_ALL=C sort -u
```

`awk '/./'` is preferred over `grep -v '^$'` because grep exits nonzero when
it selects no lines, which turns "normalize an empty relation" into a failure
under `set -o pipefail`.

For a schema-backed table, it may also:

- check field count
- canonicalize null sentinels
- select or reorder fields into schema order
- reject malformed rows
- sort by the declared key
- deduplicate if the relation declares unique keys

`validate` is the checking counterpart to `normalize`: it reports whether a
relation already satisfies its declared invariants without rewriting it.

`right-join` should not be a first-class subcommand. Users can swap inputs and
use `left-join`. `full-join` should not be a first-version goal; if a workflow
needs full outer joins often, that is evidence that SQLite or another real
engine may be the better tool.

### Shape

General form:

```sh
sqliminal <operation> [options] <inputs...> -o <output>
```

The CLI should support `--compile` or `--explain` for every operation.
`--compile` prints executable shell. `--explain` may print the same plan with
extra comments or validation notes.

```sh
sqliminal intersect a b -o both --compile
```

Example output:

```sh
set -euo pipefail
LC_ALL=C sort -c a
LC_ALL=C sort -c b
tmp=$(mktemp both.XXXXXX)
comm -12 a b > "$tmp"
mv "$tmp" both
```

The default `sqliminal intersect a b -o both` may execute that compiled shell
directly. A cautious user can instead inspect it first:

```sh
sqliminal intersect a b -o both --compile > plan.sh
sh plan.sh
```

### Set Operations

Intersection:

```sh
sqliminal intersect a b -o both
```

Command shape:

```sh
comm -12 a b > both
```

Difference:

```sh
sqliminal except all excluded -o allowed
```

Command shape:

```sh
comm -23 all excluded > allowed
```

Union:

```sh
sqliminal union hadoop-workers hbase-workers -o all-workers
```

Command shape:

```sh
cat hadoop-workers hbase-workers | LC_ALL=C sort -u > all-workers
```

Distinct:

```sh
sqliminal distinct hosts -o unique-hosts
```

Command shape:

```sh
LC_ALL=C sort -u hosts > unique-hosts
```

### Table Operations

Project fields:

```sh
sqliminal select all-data.tsv --fields hostname,role -o host-role.tsv
```

If a schema is available, field names are resolved through the schema. Without a
schema, fields may be referenced by position:

```sh
sqliminal select all-data.tsv --fields 1,2 -o host-role.tsv
```

Filter rows:

```sh
sqliminal where all-data.tsv \
  --expr 'lifecycle == "managed" && service_ticket == "-"' \
  --select hostname \
  -o managed-without-ticket
```

The first implementation may compile simple expressions to `awk`. It should keep
the expression language intentionally small and reject unsupported constructs.

Join:

```sh
sqliminal join all-data.tsv hadoop-workers \
  --schema-file all-data.schema \
  --on hostname \
  --fields left.hostname,left.role \
  -o hadoop-workers-role.tsv
```

Without schemas:

```sh
sqliminal join all-data.tsv hadoop-workers \
  --left-key 1 \
  --right-key 1 \
  --fields 1.1,1.2 \
  -o hadoop-workers-role.tsv
```

Command shape:

```sh
join -t "$(printf '\t')" -1 1 -2 1 -o 1.1,1.2 all-data.tsv hadoop-workers > hadoop-workers-role.tsv
```

Group and count:

```sh
sqliminal count-by all-data.tsv --field puppet_branch -o hosts-by-branch.tsv
```

Command shape:

```sh
awk -F '\t' '{ print $3 }' all-data.tsv | LC_ALL=C sort | uniq -c > hosts-by-branch.tsv
```

Order:

```sh
sqliminal order all-data.tsv --by role,hostname -o all-data-by-role.tsv
```

Command shape:

```sh
sort -t "$(printf '\t')" -k2,2 -k1,1 all-data.tsv > all-data-by-role.tsv
```

Limit:

```sh
sqliminal limit all-data.tsv --rows 20 -o first-20.tsv
```

Command shape:

```sh
head -20 all-data.tsv > first-20.tsv
```

### Safety Defaults

The CLI should default to safety over convenience:

- validate sorted inputs before `comm` and `join`, unless the caller
  explicitly accepts the risk with `-S` / `--assume-sorted`
- write to a temporary file, then rename into place on success
- refuse to overwrite an existing output unless `--force` is passed
- preserve `LC_ALL=C` for sort-sensitive operations
- print the failing validation command when validation fails
- record enough metadata to know whether an output is sorted and by which key

Generated shell should be boring and readable. It should avoid clever Bash where
plain POSIX shell is enough, but Bash is an acceptable target when arrays or
safer quoting materially simplify the generated plan.

### Minimal Command Set

A useful first version could include only:

- `validate`
- `normalize`
- `sort`
- `distinct`
- `union`
- `union-all`
- `intersect`
- `except`
- `join`
- `semi-join`
- `anti-join`
- `left-join`
- `select`
- `where`
- `count-by`
- `order`
- `limit`
- `explain`

This command set maps directly to the relational table from the blog post while
remaining small enough to test thoroughly.

`left-join`, `unmatched`, import/export adapters, and workspace commands may be
implemented after the core command set. They belong in the catalog because they
are common enough to deserve stable names.

## Composability

`sqliminal` should follow the Unix model of composability. This is one of the
main reasons for the project to exist. A command should be useful both as a
file-backed relational operation and as one stage in a larger shell pipeline.

### Inputs and Outputs

Commands should support ordinary files, standard input, and standard output.

Recommended conventions:

- `-` as an input means read from standard input.
- absence of `-o` means write to standard output.
- `-o <file>` means write a durable relation file.

Examples:

```sh
sqliminal distinct hosts -o unique-hosts
sqliminal distinct < hosts > unique-hosts
sqliminal intersect a b > both
sqliminal intersect a b -o both
sqliminal intersect - b < a -o both
```

File output and standard output have different guarantees:

- file output should be written atomically and may receive metadata
- standard output is stream-friendly and composable, but carries no sidecar
  metadata

### Pipeline Use

Commands that operate on one relation should naturally compose in pipes.

Example:

```sh
sqliminal where all-data.tsv --expr 'lifecycle == "managed"' |
sqliminal select --schema all-data.schema --fields hostname |
sqliminal distinct
```

This is equivalent in spirit to:

```sql
SELECT DISTINCT hostname
FROM all_data
WHERE lifecycle = 'managed';
```

The pipeline form should remain readable shell. The CLI exists to make the
relational intent clearer, not to hide the Unix model.

### Multi-Input Operations

Operations such as `intersect`, `except`, and `join` require two inputs. They
should support standard input for either side:

```sh
sqliminal distinct raw-hosts |
sqliminal intersect - responsive -o responsive-raw-hosts
```

With Bash, process substitution should also work when the generated command
target is Bash:

```sh
sqliminal intersect \
  <(sqliminal where all-data.tsv --expr 'lifecycle == "managed"' --select hostname) \
  responsive \
  -o managed-responsive
```

Process substitution is useful, but it should not be required for basic
operation. Plain files and pipes must remain the portable baseline.

### Sortedness in Pipelines

Pipeline composability does not remove the ordering contract. `comm` and `join`
still need inputs sorted by the relevant key.

For file inputs, `sqliminal` can validate sortedness with `sort -c`.

For stream inputs, `sqliminal` has three reasonable choices:

- sort the stream internally before applying the operation
- materialize the stream to a temporary file, validate it, then run the
  operation
- require `--assume-sorted` and trust the caller

The implementation does the second by default and offers the third as
`-S` / `--assume-sorted` on every order-dependent subcommand (`intersect`,
`except`, `join`, `left-join`, `semi-join`, `anti-join`). The flag does not
change the ordering contract — inputs must be sorted either way — it changes
whether the contract is enforced or assumed. A plan compiled with the flag
contains no `sort -c` lines and records the assumption as a comment
(`# sortedness assumed (--assume-sorted), not checked`), so an inspected plan
never looks like a checked one.

The check is also what forces a stream to be materialized: a pipe cannot be
checked and then re-read. Under `--assume-sorted` a `-` input is therefore
passed directly to `comm` or `join` with no temp staging, and chained
sqliminal commands stream end to end. The one exception is the right side of
`semi-join`, which is read twice (once by the duplicate-key check, once by
the join) and is still staged; the duplicate-key check is not a sortedness
check and `--assume-sorted` does not disable it.

`--assume-sorted` is visibly named because it bypasses the project's central
safety check: on unsorted input the underlying tools produce
plausible-looking wrong answers, not errors.

Examples:

```sh
sqliminal select all-data.tsv --fields hostname |
sqliminal distinct |
sqliminal intersect - responsive -o active-responsive
```

In this pipeline, `distinct` produces sorted unique output, so the following
`intersect` can safely consume it as a sorted stream:

```sh
sqliminal select all-data.tsv --fields hostname |
sqliminal distinct |
sqliminal intersect - responsive -S -o active-responsive
```

### Output Order Guarantees

`--assume-sorted` is safe exactly when the input's order is guaranteed by
something outside the plan. The most common guarantee is sqliminal itself:

| Subcommand | Output order |
| --- | --- |
| `intersect`, `except` | `LC_ALL=C` whole-line sorted (a subsequence of the sorted inputs) |
| `union`, `distinct`, `normalize` | `LC_ALL=C` whole-line sorted |
| `union-all` | input concatenation order; no guarantee |
| `join`, `left-join` | ordered by the join key; **not** whole-line sorted in general |
| `semi-join`, `anti-join` | a subsequence of the left relation with the default key (field 1); other keys reorder fields |
| `select`, `where`, `limit` | input order preserved |
| `order` | the requested presentation order, which may not be any key order |
| `count-by` | grouped values in `LC_ALL=C` order, but each line gains a count prefix |

Whole-line `LC_ALL=C` order is what `intersect` and `except` require, so
their outputs — and those of `union`, `distinct`, and `normalize` — chain
into further set operations under `--assume-sorted` without re-sorting.
`join` output generally does not: feeding a join result into a set operation
needs a `normalize` (or `sort`) in between, with or without the flag.

### Compiled Shell and Pipes

When `--compile` is used, the generated shell should compose with ordinary shell
features where possible.

Examples:

```sh
sqliminal distinct hosts --compile
sqliminal where all-data.tsv --expr 'role == "worker"' --compile
sqliminal intersect - responsive --compile
```

Generated shell may target POSIX shell for simple operations and Bash for plans
that need arrays, process substitution, or stricter error handling. If Bash is
required, the generated script should make that explicit with an appropriate
shebang or comment.

## File Formats

`sqliminal` should distinguish native relation formats from boundary adapters.
The core model works best when durable data is line-oriented and easy for common
CLI tools to parse.

### Native Formats

One-column line files are the native format for sets.

```text
host-a
host-b
host-c
```

TSV is the preferred native format for multi-column tables. It maps cleanly to
`awk -F '\t'`, `sort -t`, and `join -t`, and it preserves empty physical fields
better than whitespace-delimited data.

Durable schema-backed tables should prefer TSV unless there is a strong reason
to do otherwise.

### Tolerated Input

Whitespace-delimited files may be accepted for ad-hoc workflows:

```text
host-a worker managed
host-b master -
```

They should not be the default durable table format because empty fields
collapse and positional schemas become fragile. If used, the schema should
explicitly declare `delimiter whitespace`, and nulls should use a sentinel such
as `-`.

### CSV

CSV should be treated as an import/export format, not the native execution
format.

Real CSV has quoting, escaped quotes, embedded delimiters, and sometimes
embedded newlines. `awk -F,` is not a CSV parser.

Possible commands:

```sh
sqliminal import-csv inventory.csv -o inventory.tsv
sqliminal export-csv inventory.tsv -o inventory.csv
```

If the implementation is in Python, the standard `csv` module is acceptable for
these adapters. If the implementation remains pure shell, CSV support should be
optional through tools such as `mlr` or `csvkit`.

### Markdown

Markdown is useful for human-facing output, not as a core input format.

Possible commands:

```sh
sqliminal describe all-data.schema --format markdown
sqliminal preview all-data.tsv --format markdown
```

Markdown tables as input are possible but brittle and should not be a first
version goal.

### XML

XML is hierarchical rather than line-relational. It should be an import adapter
only, if supported at all.

Possible future shape:

```sh
sqliminal import-xml hosts.xml \
  --row '//host' \
  --field hostname='name/text()' \
  --field role='role/text()' \
  -o hosts.tsv
```

This requires an XML-aware implementation or optional tools such as `xmllint` or
`xmlstarlet`. XML should not become part of the core relational execution model.

### Format Policy

The internal durable forms should stay boring:

- native sets are one line per key
- native tables are TSV
- whitespace files are tolerated but fragile
- CSV, XML, JSON, and Markdown belong at the edges
- imported complex formats should normalize into line files or TSV before
  relational operations

## Validation

Validation should be a first-class operation.

Useful checks:

- relation file exists
- relation has expected number of fields
- relation is sorted by declared key
- relation has unique keys when uniqueness is required
- relation has no empty physical lines
- relation has no delimiter collisions when using simple delimiters
- relation has no undeclared null representation

Suggested command shapes:

```sh
test -f relation.tsv
awk -F '\t' 'NF != 6 { print FNR ":" $0; bad = 1 } END { exit bad }' relation.tsv
LC_ALL=C sort -c relation.keys
uniq -d relation.keys
```

## File Naming

Names should read like relation names, not temporary implementation artifacts.

Good:

```text
all-hosts
excluded
responsive
managed-puppet-failing
candidate-rekick
candidate-rekick-with-role
```

Avoid:

```text
tmp1
newnew
foo
hosts2
```

Intermediate names are part of the system's audit trail.

## Workspaces and Program Counter

Directories are the grouping mechanism. `sqliminal` should define a lightweight
workspace convention rather than inventing an opaque project file.

A workspace is a directory that contains related inputs, derived relations,
schemas, plans, metadata, and temporary files. The workspace makes Beckett's
"filesystem is the program counter" insight explicit: the files on disk show how
far a plan has executed.

Example layout:

```text
breakfix-run-2026-05-18/
  schema/
    all-data.schema
    hosts.schema
  input/
    all-data.tsv
    excluded
    responsive
  derived/
    candidate-step-1
    candidate-step-2
    candidate-rekick
  meta/
    candidate-rekick.meta
  plans/
    rekick.plan
  tmp/
    candidate-rekick.48321.X9k2p
```

This layout is optional. Small workflows should still work in a flat directory:

```sh
sqliminal intersect responsive puppet-ok -o responsive-puppet-ok
```

### Workspace Commands

Useful workspace commands:

```sh
sqliminal init breakfix-run
sqliminal status --workspace breakfix-run
sqliminal clean --workspace breakfix-run
sqliminal pc --workspace breakfix-run --plan plans/rekick.plan
```

`init` creates the conventional directory structure.

`status` inventories known files, schemas, metadata, and validation state.

`clean` removes stale temporary files without touching real relations.

`pc` is a read-only command that reports the current program counter for a plan.

### `sqliminal pc`

`pc` should answer: where did this file-backed plan get to?

Given a plan, `pc` should inspect the filesystem and report:

- declared inputs that exist or are missing
- derived outputs that already exist
- outputs that are missing
- outputs that are stale relative to their inputs
- invalid derived outputs, if validation is requested
- the next runnable step
- the command that would produce the next output
- stale temp files that suggest an interrupted write

Example:

```text
Plan: rekick.plan

done     all-hosts
done     excluded
done     responsive
done     puppet-ok
done     candidate-step-1      all-hosts EXCEPT excluded
done     candidate-step-2      candidate-step-1 INTERSECT responsive
missing  candidate-rekick      candidate-step-2 INTERSECT puppet-ok

Next:
  sqliminal intersect candidate-step-2 puppet-ok -o candidate-rekick
```

`pc` is intentionally narrower than `status`. `status` describes a workspace.
`pc` describes execution position within a plan.

### Temporary Files

Temporary files should never look like real relations.

Rules:

- create temp files on the same filesystem as the final output so `mv` is atomic
- hide temp files in flat workspaces where practical
- include the target relation name
- include a process id or random suffix
- remove temp files on success
- leave interrupted temp files inspectable
- make stale temp files removable by `sqliminal clean`

Flat-directory convention:

```text
.sqliminal.tmp.candidate-rekick.48321.X9k2p
```

Workspace convention:

```text
tmp/candidate-rekick.48321.X9k2p
```

Compiled plans should write to a temporary file first, validate the result when
appropriate, then move it into place atomically.

## Widespread Tools Worth Allowing

Baseline POSIX-ish tools:

- `awk`
- `cat`
- `comm`
- `cut`
- `grep`
- `head`
- `join`
- `paste`
- `sed`
- `sort`
- `tail`
- `tee`
- `tr`
- `uniq`
- `wc`

Highly useful optional tools:

- `xargs` for controlled fan-out over result sets
- `mktemp` for safe scratch files
- `column` for display only

Potentially useful but not baseline:

- `csvkit` for serious CSV handling
- `jq` for JSON inputs
- `mlr` for richer record processing
- `sqlite3` for cases that have crossed out of `sqliminal` territory

The presence of `sqlite3` is a signpost: if the workflow needs typed columns,
indexes, robust joins, and long-lived schema evolution, use SQLite instead.

## Failure Modes

The main risks are:

- unsorted input causing wrong `comm` or `join` results
- delimiter collisions shifting columns
- positional schemas becoming unreadable
- nulls being confused with empty strings
- presentation sorting breaking later key-based operations
- pipelines growing beyond what a person can hold in their head

The implementation should make these risks visible through validation commands,
schema metadata, and named intermediate files.

## Testing Strategy

Testing should prove the documented semantics, not merely that shell commands
ran successfully. The main question is whether each operation produces the
expected relation when given valid inputs, and fails loudly when given inputs
that would make command-line tools return misleading results.

### Golden File Tests

Each operation should have small fixture relations and byte-for-byte expected
outputs.

Example layout:

```text
fixtures/sets/a
fixtures/sets/b
fixtures/tables/hosts.tsv
fixtures/tables/inventory.tsv
expected/intersect-a-b
expected/except-a-b
expected/join-hosts-inventory
```

Golden tests should cover:

- projection
- field predicates
- regex predicates
- distinct
- union
- intersect
- except
- inner join
- semi-join
- anti-join
- grouped count
- lexical ordering
- numeric ordering
- limit
- named intermediate plans that approximate nested queries

The expected files should be committed as plain text. Test output should be
compared byte-for-byte under a fixed locale, preferably `LC_ALL=C`.

### SQLite Parity Tests

SQLite should not be a runtime dependency, but it is useful as a dev-time
referee: for operations that claim SQL-like semantics, run the equivalent SQL
and require the outputs to match.

Parity tests, implemented in `tests/sqliminal_sqlite_parity_test.sh`:

- load fixture files into temporary SQLite tables
- run the equivalent SQL query
- normalize output delimiters, ordering, and null sentinels
- compare the result with the `sqliminal` output byte for byte
- skip cleanly when `sqlite3` is not installed

This is especially useful for joins, grouping, set operations, and null sentinel
behavior. It also forces every intentional divergence from SQL to be explicit:
where the two disagree, the suite pins both behaviors so a silent change on
either side fails the test.

### Documented Divergences from SQL

The parity suite pins these intentional divergences:

- `intersect` and `except` have multiset semantics. `comm -12` pairs
  duplicates off (the count of a common line is the minimum of the two
  counts) and `comm -23` subtracts counts, while SQL `INTERSECT` and
  `EXCEPT` deduplicate. Normalize inputs to unique key sets first when SQL
  set semantics are required.
- All ordering is bytewise text ordering under `LC_ALL=C`. `10` sorts before
  `9`; SQL `ORDER BY` on a numeric column sorts numerically. There are no
  numeric types anywhere in the model.

### Validation Tests

Validation tests should exercise the safety contract.

Invalid inputs should fail before producing a trusted derived relation.

Cases to test:

- relation file does not exist
- wrong field count
- unsorted input for `comm`
- unsorted input for `join`
- duplicate keys where uniqueness is declared
- empty physical lines
- delimiter collisions when a relation forbids them
- undeclared null representation
- output sorted for display but later reused as if sorted by key

These tests matter because the most dangerous failure mode is not a command
error. It is a plausible-looking wrong file.

### Property Tests

Small generated relations can test algebraic properties. These tests should use
limited sizes and simple values so failures remain easy to inspect.

Useful set properties:

- `A UNION B = B UNION A`
- `A INTERSECT B = B INTERSECT A`
- `A EXCEPT empty = A`
- `A INTERSECT A = A`
- `A UNION A = A`
- `(A EXCEPT B) INTERSECT B = empty`
- `count(A UNION B) <= count(A) + count(B)`

Useful join properties:

- joining with an empty relation returns an empty relation
- semi-join keys are a subset of the left relation keys
- anti-join keys are a subset of the left relation keys
- semi-join and anti-join partition the left relation when joining against a
  unique key set

Property tests are not a replacement for golden files. They are a way to catch
unexpected behavior around sorting, uniqueness, delimiters, and duplicate rows.

### Test Contract

The test suite should establish these guarantees:

- valid inputs produce byte-stable outputs matching documented semantics
- unsafe inputs fail before derived outputs are trusted
- outputs that claim to be sorted are actually sorted
- outputs that claim unique keys actually have unique keys
- SQL-like behavior matches SQLite where the spec says it should
- SQL divergences are intentional, documented, and covered by tests

## When To Use sqliminal

Use this model when:

- the input data is already text
- relations are small enough for ordinary command-line sorting
- every intermediate result should be auditable
- the environment is minimal
- the query is short enough to understand as a pipeline
- the team benefits from files that can be attached, diffed, and inspected

Do not use it when:

- the schema is complex or long-lived
- joins are numerous or performance-sensitive
- data contains hard CSV/quoting cases
- correctness depends on real types
- the workflow needs many branches
- the pipeline has become a program that wants tests, modules, and named columns

## SKILL.md Fit

This would make sense as a `SKILL.md` if the goal is to teach an agent how to
design or translate lightweight relational workflows into shell pipelines.

A skill should focus on operating rules rather than project vision. It should
teach the `sqliminal` subcommands as a domain language:

- prefer sorted, named intermediate files
- validate sort order before `comm` and `join`
- use tabs for durable multi-column relations
- use schema metadata to map field names to positions
- materialize nested queries as named files
- choose SQLite when the pipeline becomes branchy or schema-heavy
- if a real `sqliminal` executable exists, use it
- if no executable exists, compile `sqliminal <subcommand>` invocations to
  ordinary shell using the operation catalog

The spec belongs in `SPEC.md`. A future `SKILL.md` can be derived from it as a
short operational checklist for agents working in this style.
