#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Run hand-written mutations against a test command and say which ones survive.

Usage:
  mutate.py --tree DIR --mutations FILE --test CMD [--build CMD]
            [--timeout SEC] [--failed-re RE]

FILE is a JSON list. "old" must occur exactly once in "file" (relative to DIR):
  [{"name": "limit ignored", "file": "pool.go", "old": "n >= max", "new": "false"}]

Each mutation gets a fresh copy of DIR without .git, always at the same path.
CMD runs there with "sh -c". {tree} in CMD becomes the path of the copy, for a
runner that mounts it. An absolute link into DIR points into the copy instead.

Result per mutation:
  caught          the test command failed and named a failed test
  SURVIVED        the test command passed
  DOES NOT BUILD  the build command failed, so no test saw the mutation
  UNCLEAR         the test command failed without naming a failed test, or a
                  command ran longer than the time limit
Exit status: 0 all caught, 1 at least one other result, 2 nothing was measured
(bad input, or the unchanged copy does not build, does not pass or runs no test).
"""

import argparse
import contextlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path


def fail(message):
    print(f"mutate: {message}", file=sys.stderr)
    sys.exit(2)


def check(item, tree):
    """One mutation as (name, file, old, new, text of the file)."""
    name, file, old, new = (item[k] for k in ("name", "file", "old", "new"))
    source = (tree / file).resolve()
    relative = source.relative_to(tree)
    if ".git" in relative.parts:
        raise ValueError("a file below .git is not in the copy")
    if not isinstance(new, str):
        raise TypeError('"new" is no text')
    new.encode("utf-8")
    text = source.read_bytes().decode("utf-8")
    count = text.count(old) if old else 0
    if count != 1:
        raise LookupError(f'"old" occurs {count} times in {file}, not once')
    if old == new:
        raise LookupError('"old" and "new" are equal')
    return name, relative, old, new, text


def load(path, tree):
    """The mutations of the file; every bad one is named before the first run."""
    try:
        items = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        fail(f"{path}: {error}")
    if not isinstance(items, list) or not items:
        fail(f"{path}: not a list with at least one mutation")
    bad, mutations = [], []
    for number, item in enumerate(items, 1):
        try:
            mutations.append(check(item, tree))
        except KeyError as error:
            bad.append(f"mutation {number}: no {error}")
        except LookupError as error:
            bad.append(f"{item['name']}: {error}")
        except (TypeError, ValueError, OSError) as error:
            bad.append(f"mutation {number}: {type(error).__name__}: {error}")
    if bad:
        fail("nothing was run\n  " + "\n  ".join(bad))
    return mutations


def fresh_copy(tree, scratch):
    """A new copy of tree. The path stays the same, so that build caches work."""
    copy = scratch / "tree"
    if copy.exists():
        # A container can leave files of another user, which only a move removes.
        used = Path(tempfile.mkdtemp(dir=scratch)) / "tree"
        copy.rename(used)
        shutil.rmtree(used, ignore_errors=True)
    shutil.copytree(tree, copy, symlinks=True, ignore=shutil.ignore_patterns(".git"))
    for folder, folders, files in os.walk(copy):
        for path in (Path(folder, name) for name in folders + files):
            if not path.is_symlink() or not path.readlink().is_absolute():
                continue
            target = path.readlink().resolve()
            if target.is_relative_to(tree):
                path.unlink()
                path.symlink_to(copy / target.relative_to(tree))
    return copy


def run(command, copy, limit):
    """Exit status (None after the time limit) and output of the command."""
    with tempfile.TemporaryFile() as output:
        process = subprocess.Popen(
            ["sh", "-c", command.replace("{tree}", shlex.quote(str(copy)))],
            cwd=copy,
            stdin=subprocess.DEVNULL,
            stdout=output,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        try:
            status = process.wait(limit)
        except subprocess.TimeoutExpired:
            status = None
        finally:
            # Also ends what the command left in the background.
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        output.seek(0)
        return status, output.read().decode("utf-8", errors="replace")


def tail(output, lines=5):
    return "\n".join("    " + line for line in output.strip().splitlines()[-lines:])


def unclear(args, status, output):
    reason = f"exit status {status}"
    if status is None:
        reason = f"stopped after {args.timeout:g} s"
    return "UNCLEAR", f"    {reason}\n" + tail(output)


def judge(args, copy, failed_re):
    """Result, detail and test output for the state of the copy."""
    if args.build:
        status, output = run(args.build, copy, args.timeout)
        if status is None:
            return *unclear(args, status, output), output
        if status:
            return "DOES NOT BUILD", tail(output), output
    status, output = run(args.test, copy, args.timeout)
    if status == 0:
        return "SURVIVED", "", output
    failed = [m.group(1) for m in failed_re.finditer(output) if m.group(1)]
    if failed:
        return "caught", "    " + ", ".join(dict.fromkeys(failed)), output
    return *unclear(args, status, output), output


def ran_no_test(output):
    """Whether go test reports only packages without a selected test."""
    none = re.search(r"\[no tests? (to run|files)\]", output)
    some = re.search(r"^ok\s(?!.*\[no tests to run\])", output, re.MULTILINE)
    return bool(none) and not some


def parse():
    parser = argparse.ArgumentParser(description="Run hand-written mutations.")
    parser.add_argument("--tree", required=True)
    parser.add_argument("--mutations", required=True)
    parser.add_argument("--test", required=True)
    parser.add_argument(
        "--build", default="", help="for Go: go test -run '^$' and the packages"
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=900,
        help="limit for each command in seconds (default: %(default)s)",
    )
    parser.add_argument(
        "--failed-re",
        default=r"--- FAIL: (\S+)",
        help="group 1 is the name of a failed test",
    )
    return parser.parse_args()


def main():
    args = parse()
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
    with tempfile.TemporaryDirectory(
        prefix="mutate-", ignore_cleanup_errors=True
    ) as directory:
        scratch = Path(directory).resolve()
        try:
            copy = fresh_copy(tree, scratch)
        except OSError as error:  # shutil.Error is one
            fail(f"copy of {tree}: {error}")
        result, detail, output = judge(args, copy, failed_re)
        if result != "SURVIVED":
            fail(f"the unchanged copy does not pass ({result})\n{detail}")
        if ran_no_test(output):
            fail(f"no test ran in the unchanged copy\n{tail(output)}")
        for name, file, old, new, text in mutations:
            target = fresh_copy(tree, scratch) / file
            target.chmod(target.stat().st_mode | 0o200)
            target.write_bytes(text.replace(old, new).encode("utf-8"))
            result, detail, _ = judge(args, copy, failed_re)
            counts[result] = counts.get(result, 0) + 1
            print(f"{result:<14}  {name}", flush=True)
            if detail:
                print(detail, flush=True)
    print(", ".join(f"{n} {result}" for result, n in sorted(counts.items())))
    sys.exit(0 if set(counts) == {"caught"} else 1)


if __name__ == "__main__":
    main()
