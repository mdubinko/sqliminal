#!/usr/bin/env python3
"""Sketch compiler for the sqliminal domain language.

This is intentionally small: parse a sqliminal subcommand and emit the shell
plan that implements it. By default it prints the plan. With --run it executes
the generated shell.
"""

from __future__ import annotations

import argparse
import os
import re
import shlex
import subprocess
import sys
from dataclasses import dataclass, field
from typing import Callable


TAB = '"$(printf \'\\t\')"'


def annotate_line(line: str) -> str | None:
    if line.startswith("test ! -e"):
        return "# check: do not overwrite an existing output (use --force)"
    if line.startswith("test -f"):
        return "# check: input file exists"
    if "sort -c" in line:
        if "-k" in line:
            return "# check: input is sorted by the join key"
        return "# check: input is sorted"
    if "uniq -d" in line:
        return "# check: keys are unique"
    if line.startswith("tmp=$(mktemp"):
        return "# stage the output in a temp file beside the target, then publish atomically"
    if "=$(mktemp" in line:
        return "# materialize stdin to a temp file so it can be validated"
    if line.startswith("rm -f"):
        return "# remove stdin temp files on success"
    return None


@dataclass(frozen=True)
class Plan:
    lines: list[str]
    cleanup: list[str] = field(default_factory=list)

    def script(self, explain: bool = False) -> str:
        body = [*self.lines, *self.cleanup]
        if explain:
            annotated = []
            for line in body:
                comment = annotate_line(line)
                if comment:
                    annotated.append(comment)
                annotated.append(line)
            body = annotated
        return "\n".join(["set -euo pipefail", *body, ""])


def q(value: str) -> str:
    return shlex.quote(value)


def field_number(value: str, context: str) -> str:
    if not value.isdigit() or int(value) == 0:
        raise SystemExit(
            f"{context}: '{value}' is not a positive field number; pass --schema to use field names"
        )
    return value


@dataclass(frozen=True)
class Schema:
    fields: list[str]
    key: str | None = None
    delimiter: str = "tab"
    null: str = "-"

    def position(self, name: str, context: str) -> str:
        if name.isdigit():
            return field_number(name, context)
        if name in self.fields:
            return str(self.fields.index(name) + 1)
        raise SystemExit(
            f"{context}: unknown field '{name}' (schema fields: {', '.join(self.fields)})"
        )


def build_schema(entries: dict[str, str], source: str) -> Schema:
    if "fields" not in entries:
        raise SystemExit(f"{source}: schema must declare fields")
    fields = entries.pop("fields").replace(",", " ").split()
    if not fields:
        raise SystemExit(f"{source}: schema fields may not be empty")
    schema = Schema(
        fields,
        key=entries.pop("key", None),
        delimiter=entries.pop("delimiter", "tab"),
        null=entries.pop("null", "-"),
    )
    entries.pop("relation", None)
    entries.pop("file", None)
    entries.pop("sorted_by", None)
    if entries:
        raise SystemExit(f"{source}: unknown schema entries: {', '.join(sorted(entries))}")
    if schema.delimiter != "tab":
        raise SystemExit(f"{source}: this sketch only supports 'delimiter tab'")
    if schema.key is not None and schema.key not in schema.fields:
        raise SystemExit(f"{source}: key '{schema.key}' is not a declared field")
    return schema


def parse_schema_string(text: str) -> Schema:
    entries: dict[str, str] = {}
    for part in text.split(";"):
        part = part.strip()
        if not part:
            continue
        name, separator, value = part.partition("=")
        if not separator:
            raise SystemExit(f"--schema: expected name=value, got '{part}'")
        entries[name.strip()] = value.strip()
    return build_schema(entries, "--schema")


def parse_schema_file(path: str) -> Schema:
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except OSError as error:
        raise SystemExit(f"--schema-file: cannot read schema: {error}")
    entries: dict[str, str] = {}
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, _, value = line.partition(" ")
        entries[name] = value.strip()
    return build_schema(entries, path)


def schema_from_options(text: str | None, path: str | None, stdin_taken: bool, label: str) -> Schema | None:
    if text and path:
        raise SystemExit(f"use either --{label} or --{label}-file, not both")
    if text == "-":
        if stdin_taken:
            raise SystemExit(f"--{label} - and a - input cannot both read standard input")
        text = sys.stdin.read()
    if text:
        return parse_schema_string(text)
    if path:
        return parse_schema_file(path)
    return None


def resolve_schema(args: argparse.Namespace) -> Schema | None:
    return schema_from_options(
        getattr(args, "schema", None),
        getattr(args, "schema_file", None),
        getattr(args, "input", None) == "-",
        "schema",
    )


def field_ref(name: str, schema: Schema | None, context: str) -> str:
    if schema is None or name.isdigit():
        return field_number(name, context)
    return schema.position(name, context)


def substitute_expr_fields(expr: str, schema: Schema) -> str:
    # Rewrite bare schema field names to $N, leaving double-quoted string
    # literals and unknown identifiers (awk builtins, functions) untouched.
    pattern = re.compile(r'"[^"]*"|[A-Za-z_][A-Za-z0-9_]*')

    def replace(match: re.Match[str]) -> str:
        token = match.group(0)
        if token.startswith('"') or token not in schema.fields:
            return token
        return f"${schema.position(token, 'where')}"

    return pattern.sub(replace, expr)


def tmp_template(output: str) -> str:
    # The temp file lives in the output's directory so the final mv cannot
    # cross a filesystem boundary and stays atomic.
    directory = os.path.dirname(output)
    template = f".sqliminal.tmp.{os.path.basename(output)}.XXXXXX"
    return os.path.join(directory, template) if directory else template


def input_arg(path: str) -> str:
    return "" if path == "-" else f" {q(path)}"


def emit(command: str, args: argparse.Namespace) -> list[str]:
    output = args.output
    if output is None:
        return [command]
    lines = []
    if not args.force:
        message = f"sqliminal: refusing to overwrite {output} (use --force)"
        lines.append(f"test ! -e {q(output)} || {{ echo {q(message)} >&2; exit 1; }}")
    return [
        *lines,
        f"tmp=$(mktemp {q(tmp_template(output))})",
        f"{command} > \"$tmp\"",
        f"mv \"$tmp\" {q(output)}",
    ]


def prepare_file_input(path: str, name: str, stream: bool = False) -> tuple[list[str], str, list[str]]:
    if path != "-":
        return [], q(path), []
    if stream:
        # A trusted stream needs no sort -c pass, and the check is the only
        # reason stdin is staged (a pipe cannot be checked and then re-read),
        # so pass '-' straight to comm/join.
        return [], "-", []
    var = f"{name}_input"
    return (
        [
            f"{var}=$(mktemp {q(f'.sqliminal.tmp.{name}.XXXXXX')})",
            f"cat > \"${var}\"",
        ],
        f"\"${var}\"",
        [f"rm -f \"${var}\""],
    )


def prepare_two_inputs(
    left: str, right: str, stream_left: bool = False, stream_right: bool = False
) -> tuple[list[str], str, str, list[str]]:
    if left == "-" and right == "-":
        raise SystemExit("only one input may be '-' for two-input operations")
    lines, left_ref, left_cleanup = prepare_file_input(left, "left", stream_left)
    right_lines, right_ref, right_cleanup = prepare_file_input(right, "right", stream_right)
    return [*lines, *right_lines], left_ref, right_ref, [*left_cleanup, *right_cleanup]


ASSUME_SORTED_NOTE = "# sortedness assumed (--assume-sorted), not checked"


def sort_checks(args: argparse.Namespace, *checks: str) -> list[str]:
    if args.assume_sorted:
        return [ASSUME_SORTED_NOTE]
    return [*checks]


def compile_intersect(args: argparse.Namespace) -> Plan:
    stream = args.assume_sorted
    setup, left, right, cleanup = prepare_two_inputs(args.left, args.right, stream, stream)
    return Plan(
        [
            *setup,
            *sort_checks(args, f"LC_ALL=C sort -c {left}", f"LC_ALL=C sort -c {right}"),
            *emit(f"comm -12 {left} {right}", args),
        ],
        cleanup,
    )


def compile_except(args: argparse.Namespace) -> Plan:
    stream = args.assume_sorted
    setup, left, right, cleanup = prepare_two_inputs(args.left, args.right, stream, stream)
    return Plan(
        [
            *setup,
            *sort_checks(args, f"LC_ALL=C sort -c {left}", f"LC_ALL=C sort -c {right}"),
            *emit(f"comm -23 {left} {right}", args),
        ],
        cleanup,
    )


def compile_union(args: argparse.Namespace) -> Plan:
    inputs = " ".join(q(path) for path in args.inputs if path != "-")
    cat = "cat" if "-" in args.inputs and not inputs else f"cat {inputs}"
    if "-" in args.inputs and inputs:
        cat = f"cat {inputs} -"
    return Plan(emit(f"{cat} | LC_ALL=C sort -u", args))


def compile_union_all(args: argparse.Namespace) -> Plan:
    inputs = " ".join(q(path) for path in args.inputs if path != "-")
    cat = "cat" if "-" in args.inputs and not inputs else f"cat {inputs}"
    if "-" in args.inputs and inputs:
        cat = f"cat {inputs} -"
    return Plan(emit(cat, args))


def compile_distinct(args: argparse.Namespace) -> Plan:
    return Plan(emit(f"LC_ALL=C sort -u{input_arg(args.input)}", args))


def compile_normalize(args: argparse.Namespace) -> Plan:
    # awk '/./' matches grep -v '^$' semantics but exits 0 on empty input,
    # so normalizing an empty relation yields an empty relation.
    return Plan(emit(f"awk '/./'{input_arg(args.input)} | LC_ALL=C sort -u", args))


def compile_validate(args: argparse.Namespace) -> Plan:
    setup, input_ref, cleanup = prepare_file_input(args.input, "validate")
    lines = [*setup]
    if args.input != "-":
        lines.append(f"test -f {input_ref}")
    if args.sorted:
        lines.append(f"LC_ALL=C sort -c {input_ref}")
    if args.unique:
        # An if with an explicit exit keeps the failure loud regardless of
        # where this line sits in the plan; a trailing `! pipeline` is exempt
        # from set -e and would be masked by any lines emitted after it.
        lines.append(f"if LC_ALL=C sort {input_ref} | uniq -d | grep . >&2; then exit 1; fi")
    return Plan(lines, cleanup)


def compile_select(args: argparse.Namespace) -> Plan:
    schema = resolve_schema(args)
    fields = [field.strip() for field in args.fields.split(",") if field.strip()]
    if not fields:
        raise SystemExit("select: --fields must name at least one field")
    prints = ", ".join(f"${field_ref(name, schema, 'select')}" for name in fields)
    return Plan(emit(f"awk -F '\\t' 'BEGIN {{ OFS=\"\\t\" }} {{ print {prints} }}'{input_arg(args.input)}", args))


def compile_where(args: argparse.Namespace) -> Plan:
    schema = resolve_schema(args)
    expr = substitute_expr_fields(args.expr, schema) if schema else args.expr
    return Plan(emit(f"awk -F '\\t' {q(expr + ' { print $0 }')}{input_arg(args.input)}", args))


def join_output_fields(spec: str, left_schema: Schema | None, right_schema: Schema | None, context: str) -> str:
    resolved = []
    for item in spec.split(","):
        item = item.strip()
        if not item:
            continue
        if item == "0":
            resolved.append("0")
            continue
        side, separator, name = item.partition(".")
        if not separator or not name:
            raise SystemExit(f"{context}: --fields entries must look like 1.2, left.name, or 0")
        if side in ("1", "left"):
            resolved.append(f"1.{field_ref(name, left_schema, context)}")
        elif side in ("2", "right"):
            resolved.append(f"2.{field_ref(name, right_schema, context)}")
        else:
            raise SystemExit(f"{context}: --fields side must be 1/left or 2/right, got '{item}'")
    if not resolved:
        raise SystemExit(f"{context}: --fields must name at least one field")
    return ",".join(resolved)


def resolve_join_args(args: argparse.Namespace, context: str) -> tuple[str, str, str]:
    stdin_taken = args.left == "-" or args.right == "-"
    left_schema = schema_from_options(args.schema, args.schema_file, stdin_taken, "schema")
    right_schema = schema_from_options(args.right_schema, args.right_schema_file, stdin_taken, "right-schema")
    if args.on:
        if args.left_key or args.right_key:
            raise SystemExit(f"{context}: use --on or --left-key/--right-key, not both")
        left_key = field_ref(args.on, left_schema, context)
        # Without a right schema the right side is treated as a key set.
        right_key = field_ref(args.on, right_schema, context) if right_schema else "1"
    else:
        left_key = field_number(args.left_key or "1", context)
        right_key = field_number(args.right_key or "1", context)
    fields = join_output_fields(args.fields, left_schema, right_schema, context)
    return left_key, right_key, fields


def compile_join(args: argparse.Namespace) -> Plan:
    left_key, right_key, fields = resolve_join_args(args, "join")
    stream = args.assume_sorted
    setup, left, right, cleanup = prepare_two_inputs(args.left, args.right, stream, stream)
    return Plan(
        [
            *setup,
            *sort_checks(
                args,
                f"LC_ALL=C sort -c -t {TAB} -k{left_key},{left_key} {left}",
                f"LC_ALL=C sort -c -t {TAB} -k{right_key},{right_key} {right}",
            ),
            *emit(f"LC_ALL=C join -t {TAB} -1 {left_key} -2 {right_key} -o {fields} {left} {right}", args),
        ],
        cleanup,
    )


def compile_left_join(args: argparse.Namespace) -> Plan:
    left_key, right_key, fields = resolve_join_args(args, "left-join")
    stream = args.assume_sorted
    setup, left, right, cleanup = prepare_two_inputs(args.left, args.right, stream, stream)
    return Plan(
        [
            *setup,
            *sort_checks(
                args,
                f"LC_ALL=C sort -c -t {TAB} -k{left_key},{left_key} {left}",
                f"LC_ALL=C sort -c -t {TAB} -k{right_key},{right_key} {right}",
            ),
            *emit(f"LC_ALL=C join -t {TAB} -1 {left_key} -2 {right_key} -a 1 -e {q(args.null)} -o {fields} {left} {right}", args),
        ],
        cleanup,
    )


def compile_semi_join(args: argparse.Namespace) -> Plan:
    key = field_number(args.key, "semi-join")
    # The right side is read twice (duplicate-key check, then join), so a
    # stdin key set is staged even under --assume-sorted; the duplicate-key
    # check is not a sortedness check and the flag does not disable it.
    setup, left, right, cleanup = prepare_two_inputs(
        args.left, args.right, args.assume_sorted, False
    )
    return Plan(
        [
            *setup,
            *sort_checks(
                args,
                f"LC_ALL=C sort -c -t {TAB} -k{key},{key} {left}",
                f"LC_ALL=C sort -c {right}",
            ),
            # Duplicate right keys would multiply left rows, which is inner-join
            # behavior, not semi-join behavior.
            f"if uniq -d {right} | grep . >&2; then echo 'semi-join: right key set has duplicate keys' >&2; exit 1; fi",
            *emit(f"LC_ALL=C join -t {TAB} -1 {key} -2 1 {left} {right}", args),
        ],
        cleanup,
    )


def compile_anti_join(args: argparse.Namespace) -> Plan:
    key = field_number(args.key, "anti-join")
    stream = args.assume_sorted
    setup, left, right, cleanup = prepare_two_inputs(args.left, args.right, stream, stream)
    return Plan(
        [
            *setup,
            *sort_checks(
                args,
                f"LC_ALL=C sort -c -t {TAB} -k{key},{key} {left}",
                f"LC_ALL=C sort -c {right}",
            ),
            *emit(f"LC_ALL=C join -t {TAB} -1 {key} -2 1 -v 1 {left} {right}", args),
        ],
        cleanup,
    )


def compile_count_by(args: argparse.Namespace) -> Plan:
    schema = resolve_schema(args)
    count_field = field_ref(args.field, schema, "count-by")
    return Plan(emit(f"awk -F '\\t' '{{ print ${count_field} }}'{input_arg(args.input)} | LC_ALL=C sort | uniq -c", args))


def compile_order(args: argparse.Namespace) -> Plan:
    schema = resolve_schema(args)
    keys = []
    for key in args.by.split(","):
        key = field_ref(key.strip(), schema, "order")
        keys.append(f"-k{key},{key}")
    return Plan(emit(f"LC_ALL=C sort -t {TAB} {' '.join(keys)}{input_arg(args.input)}", args))


def compile_limit(args: argparse.Namespace) -> Plan:
    if args.rows < 0:
        raise SystemExit("limit: --rows must be zero or greater")
    return Plan(emit(f"head -n {args.rows}{input_arg(args.input)}", args))


SINGLE_INPUT_PLAN_OPS = {"distinct", "normalize"}
MULTI_INPUT_PLAN_OPS = {"intersect", "except", "union", "union-all", "semi-join", "anti-join"}


@dataclass(frozen=True)
class Derivation:
    output: str
    op: str
    inputs: list[str]

    def command(self) -> str:
        arguments = " ".join(q(path) for path in self.inputs)
        return f"sqliminal {self.op} {arguments} -o {q(self.output)}"

    def describe(self) -> str:
        label = self.op.replace("-", " ").upper()
        if len(self.inputs) == 1:
            return f"{label} {self.inputs[0]}"
        return f" {label} ".join(self.inputs)


def parse_plan(path: str) -> list[Derivation]:
    try:
        with open(path, encoding="utf-8") as handle:
            raw_lines = handle.read().splitlines()
    except OSError as error:
        raise SystemExit(f"pc: cannot read plan: {error}")

    derivations: list[Derivation] = []
    output: str | None = None
    op: str | None = None
    inputs: list[str] = []

    def flush(line_number: int) -> None:
        nonlocal output, op, inputs
        if output is None:
            return
        if op is None or not inputs:
            raise SystemExit(f"{path}:{line_number}: derive {output} has no complete operation")
        derivations.append(Derivation(output, op, inputs))
        output, op, inputs = None, None, []

    for line_number, raw in enumerate(raw_lines, start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            flush(line_number)
            continue
        word, _, rest = line.partition(" ")
        arguments = rest.split()
        if word == "derive":
            flush(line_number)
            if len(arguments) != 1:
                raise SystemExit(f"{path}:{line_number}: derive takes exactly one output name")
            output = arguments[0]
        elif output is None:
            raise SystemExit(f"{path}:{line_number}: expected 'derive <output>' before '{line}'")
        elif word == "from":
            if len(arguments) != 1 or inputs:
                raise SystemExit(f"{path}:{line_number}: from takes exactly one input and must come first")
            inputs.append(arguments[0])
        elif word in SINGLE_INPUT_PLAN_OPS or word in MULTI_INPUT_PLAN_OPS:
            if op is not None:
                raise SystemExit(f"{path}:{line_number}: derive {output} already has an operation")
            if not inputs:
                raise SystemExit(f"{path}:{line_number}: '{word}' needs a preceding 'from' line")
            if word in SINGLE_INPUT_PLAN_OPS and arguments:
                raise SystemExit(f"{path}:{line_number}: '{word}' takes no arguments")
            if word in MULTI_INPUT_PLAN_OPS and not arguments:
                raise SystemExit(f"{path}:{line_number}: '{word}' needs at least one input")
            op = word
            inputs.extend(arguments)
        else:
            raise SystemExit(f"{path}:{line_number}: unknown plan line '{line}'")
    flush(len(raw_lines) + 1)
    return derivations


def run_pc(args: argparse.Namespace) -> int:
    derivations = parse_plan(args.plan)
    if not derivations:
        raise SystemExit(f"pc: no derivations in {args.plan}")

    derived_names = {derivation.output for derivation in derivations}
    sources: list[str] = []
    for derivation in derivations:
        for name in derivation.inputs:
            if name not in derived_names and name not in sources:
                sources.append(name)

    rows: list[tuple[str, str, str]] = []
    for name in sources:
        rows.append(("done" if os.path.exists(name) else "missing", name, ""))

    statuses: dict[str, str] = {}
    for derivation in derivations:
        if not os.path.exists(derivation.output):
            status = "missing"
        else:
            existing = [name for name in derivation.inputs if os.path.exists(name)]
            newest_input = max((os.path.getmtime(name) for name in existing), default=None)
            output_time = os.path.getmtime(derivation.output)
            status = "stale" if newest_input is not None and output_time < newest_input else "done"
        statuses[derivation.output] = status
        rows.append((status, derivation.output, derivation.describe()))

    name_width = max(len(name) for _, name, _ in rows) + 2
    print(f"Plan: {args.plan}\n")
    for status, name, description in rows:
        print(f"{status:<9}{name:<{name_width}}{description}".rstrip())

    stale_temps = sorted(name for name in os.listdir(".") if name.startswith(".sqliminal.tmp."))
    if stale_temps:
        print("\nStale temp files:")
        for name in stale_temps:
            print(f"  {name}")

    next_step = next(
        (derivation for derivation in derivations if statuses[derivation.output] != "done"),
        None,
    )
    if next_step is None:
        print("\nAll derived outputs exist and are fresh.")
        return 0
    missing_inputs = [name for name in next_step.inputs if not os.path.exists(name)]
    if missing_inputs:
        print(f"\nBlocked: {next_step.output} needs missing input(s): {', '.join(missing_inputs)}")
        return 2
    print(f"\nNext:\n  {next_step.command()}")
    return 1


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="sqliminal")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--run", action="store_true", help="execute the compiled shell")
    mode.add_argument("--explain", action="store_true", help="print the plan with explanatory comments")
    parser.add_argument("--force", action="store_true", help="allow overwriting an existing output")
    subparsers = parser.add_subparsers(dest="command", required=True)

    def add_output(subparser: argparse.ArgumentParser) -> None:
        subparser.add_argument("-o", "--output")

    def add_schema(subparser: argparse.ArgumentParser) -> None:
        subparser.add_argument("--schema", help="inline schema: 'fields=a,b,c; key=a; delimiter=tab; null=-'")
        subparser.add_argument("--schema-file", help="schema file in the SPEC.md line format")

    def add_assume_sorted(subparser: argparse.ArgumentParser) -> None:
        subparser.add_argument(
            "-S",
            "--assume-sorted",
            action="store_true",
            help="trust that inputs are already sorted: skip the sort -c checks and stream stdin",
        )

    def register(name: str, compiler: Callable[[argparse.Namespace], Plan]) -> argparse.ArgumentParser:
        subparser = subparsers.add_parser(name)
        subparser.set_defaults(compiler=compiler)
        return subparser

    for name, compiler in [("intersect", compile_intersect), ("except", compile_except)]:
        subparser = register(name, compiler)
        subparser.add_argument("left")
        subparser.add_argument("right")
        add_assume_sorted(subparser)
        add_output(subparser)

    subparser = register("union", compile_union)
    subparser.add_argument("inputs", nargs="+")
    add_output(subparser)

    subparser = register("union-all", compile_union_all)
    subparser.add_argument("inputs", nargs="+")
    add_output(subparser)

    for name, compiler in [("distinct", compile_distinct), ("normalize", compile_normalize)]:
        subparser = register(name, compiler)
        subparser.add_argument("input")
        add_output(subparser)

    subparser = register("validate", compile_validate)
    subparser.add_argument("input")
    subparser.add_argument("--sorted", action="store_true")
    subparser.add_argument("--unique", action="store_true")

    subparser = register("select", compile_select)
    subparser.add_argument("input")
    subparser.add_argument("--fields", required=True)
    add_schema(subparser)
    add_output(subparser)

    subparser = register("where", compile_where)
    subparser.add_argument("input")
    subparser.add_argument("--expr", required=True)
    add_schema(subparser)
    add_output(subparser)

    for name, compiler in [("join", compile_join), ("left-join", compile_left_join)]:
        subparser = register(name, compiler)
        subparser.add_argument("left")
        subparser.add_argument("right")
        subparser.add_argument("--on", help="join key as a schema field name (right side defaults to a key set)")
        subparser.add_argument("--left-key")
        subparser.add_argument("--right-key")
        subparser.add_argument("--fields", required=True)
        subparser.add_argument("--null", default="-")
        add_schema(subparser)
        subparser.add_argument("--right-schema", help="inline schema for the right relation")
        subparser.add_argument("--right-schema-file", help="schema file for the right relation")
        add_assume_sorted(subparser)
        add_output(subparser)

    for name, compiler in [("semi-join", compile_semi_join), ("anti-join", compile_anti_join)]:
        subparser = register(name, compiler)
        subparser.add_argument("left")
        subparser.add_argument("right")
        subparser.add_argument("--key", default="1")
        add_assume_sorted(subparser)
        add_output(subparser)

    subparser = register("count-by", compile_count_by)
    subparser.add_argument("input")
    subparser.add_argument("--field", required=True)
    add_schema(subparser)
    add_output(subparser)

    subparser = register("order", compile_order)
    subparser.add_argument("input")
    subparser.add_argument("--by", required=True)
    add_schema(subparser)
    add_output(subparser)

    subparser = register("limit", compile_limit)
    subparser.add_argument("input")
    subparser.add_argument("--rows", required=True, type=int)
    add_output(subparser)

    subparser = subparsers.add_parser("pc")
    subparser.add_argument("plan")
    subparser.set_defaults(action=run_pc)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    action = getattr(args, "action", None)
    if action is not None:
        return action(args)
    plan = args.compiler(args)
    script = plan.script(explain=args.explain)
    if args.run:
        return subprocess.run(["bash", "-c", script], check=False).returncode
    sys.stdout.write(script)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
