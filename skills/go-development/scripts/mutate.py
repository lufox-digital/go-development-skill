#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Run hand-written mutations against a test command and say which ones survive.

Usage:
  mutate.py --tree DIR --mutations FILE --test CMD [--build CMD] [--failed-re RE]

FILE is a JSON list. "old" must occur exactly once in "file" (relative to DIR):
  [{"name": "limit ignored", "file": "pool.go", "old": "n >= max", "new": "false"}]

CMD runs with "sh -c" in a copy of DIR without .git; DIR itself is never written.
{tree} in CMD becomes the path of the copy, for a runner that mounts it.

Result per mutation:
  caught          the test command failed and named a failed test
  SURVIVED        the test command passed
  DOES NOT BUILD  the build command failed, so no test saw the mutation
  UNCLEAR         the test command failed without naming a failed test
Exit status: 0 all caught, 1 at least one other result, 2 nothing was measured
(bad input, or the unchanged copy does not build or does not pass).
"""

import argparse
import json
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def fail(message):
    print(f"mutate: {message}", file=sys.stderr)
    sys.exit(2)


def load(path, tree):
    """The mutations with the original text of their file; every bad one is named."""
    try:
        items = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        fail(f"{path}: {error}")
    if not isinstance(items, list) or not items:
        fail(f"{path}: not a list with at least one mutation")
    bad, mutations = [], []
    for number, item in enumerate(items, 1):
        try:
            name, file, old, new = (item[k] for k in ("name", "file", "old", "new"))
            source = (tree / file).resolve()
            source.relative_to(tree)
            text = source.read_bytes().decode("utf-8")
            if not isinstance(new, str):
                raise TypeError('"new" is no text')
            count = text.count(old) if old else 0
        except (KeyError, TypeError, ValueError, OSError) as error:
            bad.append(f"mutation {number}: {type(error).__name__}: {error}")
            continue
        if count != 1:
            bad.append(f'{name}: "old" occurs {count} times in {file}, not once')
        elif old == new:
            bad.append(f'{name}: "old" and "new" are equal')
        else:
            mutations.append((name, source.relative_to(tree), old, new, text))
    if bad:
        fail("nothing was run\n  " + "\n  ".join(bad))
    return mutations


def run(command, copy):
    done = subprocess.run(
        ["sh", "-c", command.replace("{tree}", shlex.quote(str(copy)))],
        cwd=copy,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
        text=True,
        errors="replace",
        check=False,
    )
    return done.returncode, done.stdout


def tail(output, lines=5):
    return "\n".join("    " + line for line in output.strip().splitlines()[-lines:])


def judge(args, copy, failed_re):
    if args.build:
        status, output = run(args.build, copy)
        if status:
            return "DOES NOT BUILD", tail(output)
    status, output = run(args.test, copy)
    if status == 0:
        return "SURVIVED", ""
    failed = list(dict.fromkeys(m.group(1) for m in failed_re.finditer(output)))
    if failed:
        return "caught", "    " + ", ".join(failed)
    return "UNCLEAR", f"    exit status {status}\n" + tail(output)


def main():
    parser = argparse.ArgumentParser(description="Run hand-written mutations.")
    parser.add_argument("--tree", required=True)
    parser.add_argument("--mutations", required=True)
    parser.add_argument("--test", required=True)
    parser.add_argument("--build", default="", help='for Go: "go vet ./..."')
    parser.add_argument(
        "--failed-re",
        default=r"^\s*--- FAIL: (\S+)",
        help="group 1 is the name of a failed test",
    )
    args = parser.parse_args()
    tree = Path(args.tree).resolve()
    if not tree.is_dir():
        fail(f"{args.tree}: no directory")
    try:
        failed_re = re.compile(args.failed_re, re.MULTILINE)
    except re.error as error:
        fail(f"--failed-re: {error}")
    if failed_re.groups < 1:
        fail("--failed-re needs one group for the name of the test")
    mutations = load(args.mutations, tree)

    counts = {}
    # A container can leave files of another user in the copy.
    with tempfile.TemporaryDirectory(
        prefix="mutate-", ignore_cleanup_errors=True
    ) as scratch:
        copy = Path(scratch) / "tree"
        try:
            shutil.copytree(
                tree, copy, symlinks=True, ignore=shutil.ignore_patterns(".git")
            )
        except OSError as error:  # shutil.Error is one
            fail(f"copy of {tree}: {error}")
        result, detail = judge(args, copy, failed_re)
        if result != "SURVIVED":
            fail(f"the unchanged copy does not pass ({result})\n{detail}")
        for name, file, old, new, text in mutations:
            target = copy / file
            target.write_bytes(text.replace(old, new).encode("utf-8"))
            try:
                result, detail = judge(args, copy, failed_re)
            finally:
                target.write_bytes(text.encode("utf-8"))
            counts[result] = counts.get(result, 0) + 1
            print(f"{result:<14}  {name}", flush=True)
            if detail:
                print(detail, flush=True)
    print(", ".join(f"{n} {result}" for result, n in sorted(counts.items())))
    sys.exit(0 if set(counts) == {"caught"} else 1)


if __name__ == "__main__":
    main()
