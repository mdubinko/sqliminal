#!/usr/bin/env python3
"""Sketch compiler for the sqliminal domain language.

This is intentionally small: parse a sqliminal subcommand and emit the shell
plan that implements it. By default it prints the plan. With --run it executes
the generated shell.
"""

from __future__ import annotations

import argparse
import os
import shlex
import subprocess
import sys
from dataclasses import dataclass
from typing import Callable


TAB = '"$(printf \'\\t\')"'


@dataclass(frozen=True)
class Plan:
    lines: list[str]

    def script(self) -> str:
        return "\n".join(["set -euo pipefail", *self.lines, ""])


def q(value: str) -> str:
    return shlex.quote(value)


def tmp_template(output: str) -> str:
    return f".sqliminal.tmp.{os.path.basename(output)}.XXXXXX"


def input_arg(path: str) -> str:
    return "" if path == "-" else f" {q(path)}"


def emit(command: str, output: str | None) -> list[str]:
    if output is None:
        return [command]
    return [
        f"tmp=$(mktemp {q(tmp_template(output))})",
        f"{command} > \"$tmp\"",
        f"mv \"$tmp\" {q(output)}",
    ]


def prepare_file_input(path: str, name: str) -> tuple[list[str], str]:
    if path != "-":
        return [], q(path)
    var = f"{name}_input"
    return [
        f"{var}=$(mktemp {q(f'.sqliminal.tmp.{name}.XXXXXX')})",
        f"cat > \"${var}\"",
    ], f"\"${var}\""


def prepare_two_inputs(left: str, right: str) -> tuple[list[str], str, str]:
    if left == "-" and right == "-":
        raise SystemExit("only one input may be '-' for two-input operations")
    lines, left_ref = prepare_file_input(left, "left")
    right_lines, right_ref = prepare_file_input(right, "right")
    return [*lines, *right_lines], left_ref, right_ref


def compile_intersect(args: argparse.Namespace) -> Plan:
    setup, left, right = prepare_two_inputs(args.left, args.right)
    return Plan(
        [
            *setup,
            f"LC_ALL=C sort -c {left}",
            f"LC_ALL=C sort -c {right}",
            *emit(f"comm -12 {left} {right}", args.output),
        ]
    )


def compile_except(args: argparse.Namespace) -> Plan:
    setup, left, right = prepare_two_inputs(args.left, args.right)
    return Plan(
        [
            *setup,
            f"LC_ALL=C sort -c {left}",
            f"LC_ALL=C sort -c {right}",
            *emit(f"comm -23 {left} {right}", args.output),
        ]
    )


def compile_union(args: argparse.Namespace) -> Plan:
    inputs = " ".join(q(path) for path in args.inputs if path != "-")
    cat = "cat" if "-" in args.inputs and not inputs else f"cat {inputs}"
    if "-" in args.inputs and inputs:
        cat = f"cat {inputs} -"
    return Plan(emit(f"{cat} | LC_ALL=C sort -u", args.output))


def compile_union_all(args: argparse.Namespace) -> Plan:
    inputs = " ".join(q(path) for path in args.inputs if path != "-")
    cat = "cat" if "-" in args.inputs and not inputs else f"cat {inputs}"
    if "-" in args.inputs and inputs:
        cat = f"cat {inputs} -"
    return Plan(emit(cat, args.output))


def compile_distinct(args: argparse.Namespace) -> Plan:
    return Plan(emit(f"LC_ALL=C sort -u{input_arg(args.input)}", args.output))


def compile_normalize(args: argparse.Namespace) -> Plan:
    return Plan(emit(f"grep -v '^$'{input_arg(args.input)} | LC_ALL=C sort -u", args.output))


def compile_validate(args: argparse.Namespace) -> Plan:
    setup, input_ref = prepare_file_input(args.input, "validate")
    lines = [*setup]
    if args.input != "-":
        lines.append(f"test -f {input_ref}")
    if args.sorted:
        lines.append(f"LC_ALL=C sort -c {input_ref}")
    if args.unique:
        lines.append(f"! LC_ALL=C sort {input_ref} | uniq -d | grep .")
    return Plan(lines)


def compile_select(args: argparse.Namespace) -> Plan:
    fields = [field.strip() for field in args.fields.split(",") if field.strip()]
    if not fields:
        raise SystemExit("select: --fields must name at least one field")
    if not all(field.isdigit() for field in fields):
        raise SystemExit("select: this sketch only supports positional fields")
    prints = ", ".join(f"${field}" for field in fields)
    return Plan(emit(f"awk -F '\\t' 'BEGIN {{ OFS=\"\\t\" }} {{ print {prints} }}'{input_arg(args.input)}", args.output))


def compile_where(args: argparse.Namespace) -> Plan:
    return Plan(emit(f"awk -F '\\t' {q(args.expr + ' { print $0 }')}{input_arg(args.input)}", args.output))


def compile_join(args: argparse.Namespace) -> Plan:
    setup, left, right = prepare_two_inputs(args.left, args.right)
    return Plan(
        [
            *setup,
            f"LC_ALL=C sort -c -t {TAB} -k{args.left_key},{args.left_key} {left}",
            f"LC_ALL=C sort -c -t {TAB} -k{args.right_key},{args.right_key} {right}",
            *emit(f"join -t {TAB} -1 {args.left_key} -2 {args.right_key} -o {q(args.fields)} {left} {right}", args.output),
        ]
    )


def compile_left_join(args: argparse.Namespace) -> Plan:
    setup, left, right = prepare_two_inputs(args.left, args.right)
    return Plan(
        [
            *setup,
            f"LC_ALL=C sort -c -t {TAB} -k{args.left_key},{args.left_key} {left}",
            f"LC_ALL=C sort -c -t {TAB} -k{args.right_key},{args.right_key} {right}",
            *emit(f"join -t {TAB} -1 {args.left_key} -2 {args.right_key} -a 1 -e {q(args.null)} -o {q(args.fields)} {left} {right}", args.output),
        ]
    )


def compile_count_by(args: argparse.Namespace) -> Plan:
    return Plan(emit(f"awk -F '\\t' '{{ print ${args.field} }}'{input_arg(args.input)} | LC_ALL=C sort | uniq -c", args.output))


def compile_order(args: argparse.Namespace) -> Plan:
    keys = []
    for key in args.by.split(","):
        key = key.strip()
        if not key.isdigit():
            raise SystemExit("order: this sketch only supports positional fields")
        keys.append(f"-k{key},{key}")
    return Plan(emit(f"LC_ALL=C sort -t {TAB} {' '.join(keys)}{input_arg(args.input)}", args.output))


def compile_limit(args: argparse.Namespace) -> Plan:
    return Plan(emit(f"head -{args.rows}{input_arg(args.input)}", args.output))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="sqliminal")
    parser.add_argument("--run", action="store_true", help="execute the compiled shell")
    subparsers = parser.add_subparsers(dest="command", required=True)

    def add_output(subparser: argparse.ArgumentParser) -> None:
        subparser.add_argument("-o", "--output")

    def register(name: str, compiler: Callable[[argparse.Namespace], Plan]) -> argparse.ArgumentParser:
        subparser = subparsers.add_parser(name)
        subparser.set_defaults(compiler=compiler)
        return subparser

    for name, compiler in [("intersect", compile_intersect), ("except", compile_except)]:
        subparser = register(name, compiler)
        subparser.add_argument("left")
        subparser.add_argument("right")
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
    add_output(subparser)

    subparser = register("where", compile_where)
    subparser.add_argument("input")
    subparser.add_argument("--expr", required=True)
    add_output(subparser)

    for name, compiler in [("join", compile_join), ("left-join", compile_left_join)]:
        subparser = register(name, compiler)
        subparser.add_argument("left")
        subparser.add_argument("right")
        subparser.add_argument("--left-key", default="1")
        subparser.add_argument("--right-key", default="1")
        subparser.add_argument("--fields", required=True)
        subparser.add_argument("--null", default="-")
        add_output(subparser)

    subparser = register("count-by", compile_count_by)
    subparser.add_argument("input")
    subparser.add_argument("--field", required=True)
    add_output(subparser)

    subparser = register("order", compile_order)
    subparser.add_argument("input")
    subparser.add_argument("--by", required=True)
    add_output(subparser)

    subparser = register("limit", compile_limit)
    subparser.add_argument("input")
    subparser.add_argument("--rows", required=True, type=int)
    add_output(subparser)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    plan = args.compiler(args)
    script = plan.script()
    if args.run:
        return subprocess.run(["bash", "-c", script], check=False).returncode
    sys.stdout.write(script)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
