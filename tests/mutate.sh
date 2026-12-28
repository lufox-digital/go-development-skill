#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# tests/mutate.sh — behavioural tests for skills/go-development/scripts/mutate.py.
#
# The project under mutation is one text file. "Build" and "test" are small
# shell commands that read it, so no Go toolchain is needed.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../skills/go-development/scripts/mutate.py"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0
count=0
check() { # check <expectation> <status>
    count=$((count + 1))
    if [ "$2" -eq 0 ]; then
        echo "ok   $1"
    else
        echo "FAIL $1"
        echo "$out"
        fail=1
    fi
}
has() { grep -qE -- "$1" <<<"$out"; }

TREE="$WORK/project"
mkdir -p "$TREE/.git"
printf 'limit=3\r\ncolor=red\n' >"$TREE/code.txt"
touch "$TREE/.git/config"
before="$(sha256sum "$TREE/code.txt")"

# The test names TestLimit when the limit is wrong and fails without a name
# when the file says "crash". The build refuses the word "syntax".
BUILD='! grep -q syntax code.txt'
TEST='if grep -q crash code.txt; then echo "panic: timed out"; exit 2; fi
grep -q "limit=3" code.txt || { echo "--- FAIL: TestLimit (0.00s)"; exit 1; }'

mutate() { # mutate <json> [options...] — sets out and rc
    printf '%s' "$1" >"$WORK/mutations.json"
    shift
    out="$(python3 "$SCRIPT" --tree "$TREE" --mutations "$WORK/mutations.json" \
        --build "$BUILD" --test "$TEST" "$@" 2>&1)"
    rc=$?
}
one() { # one <name> <old> <new>
    printf '{"name":"%s","file":"code.txt","old":"%s","new":"%s"}' "$1" "$2" "$3"
}

mutate "[$(one limit limit=3 limit=4)]"
check "every mutation caught: exit 0" "$((rc != 0))"
has '^caught +limit$' && has '^    TestLimit$'; check "a caught mutation names the failed test" $?

mutate "[$(one limit limit=3 limit=4),$(one color color=red color=blue)]"
check "a survivor: exit 1" "$((rc != 1))"
has '^SURVIVED +color$'; check "a survivor is reported" $?
has '^1 SURVIVED, 1 caught$'; check "the last line counts the results" $?

mutate "[$(one word limit=3 syntax)]"
[ "$rc" -eq 1 ] && has '^DOES NOT BUILD +word$'; check "a mutation that does not build is not caught" $?

mutate "[$(one hang color=red crash)]"
[ "$rc" -eq 1 ] && has '^UNCLEAR +hang$' && has 'timed out'; check "a failure without a failed test is unclear" $?

# Without the restore, the second mutation runs with the first one in place.
printf 'size=1\n' >"$TREE/other.txt"
mutate "[$(one first limit=3 limit=4),{\"name\":\"second\",\"file\":\"other.txt\",\"old\":\"size=1\",\"new\":\"size=2\"}]"
has '^caught +first$' && has '^SURVIVED +second$'; check "the file is restored between mutations" $?

mutate "[$(one good limit=3 limit=4),$(one gone missing x),$(one twice = :),$(one same red red)]"
[ "$rc" -eq 2 ] && has 'gone: .* 0 times' && has 'twice: .* 2 times' && has 'same: .* equal' && ! has '^caught'
check "a bad anchor stops the run before the first mutation" $?

printf 'size=1\n' >"$WORK/outside.txt"
mutate '[{"name":"out","file":"../outside.txt","old":"size=1","new":"size=2"}]'
check "a file outside the tree is refused" "$((rc != 2))"

mutate '[{"name":"null","file":"code.txt","old":"limit=3","new":null}]'
[ "$rc" -eq 2 ] && has 'mutation 1: TypeError'; check "a mutation without a text is refused" $?

mkfifo "$TREE/pipe"
mutate "[$(one limit limit=3 limit=4)]"
[ "$rc" -eq 2 ] && has 'copy of .*pipe'; check "a tree that cannot be copied is no measurement" $?
rm "$TREE/pipe"

mutate "[$(one limit limit=3 limit=4)]" --test 'exit 1'
[ "$rc" -eq 2 ] && has 'unchanged copy does not pass'; check "a red start is no measurement" $?

# shellcheck disable=SC2016 # the script's own shell expands it
mutate "[$(one limit limit=3 limit=4)]" --test 'test -d {tree} && test ! -e {tree}/.git && test "$(pwd)" = {tree}'
check "{tree} is the copy, without .git" "$((rc != 1))"

[ "$(sha256sum "$TREE/code.txt")" = "$before" ]; check "the tree itself is unchanged" $?

echo "$count checks"
exit "$fail"
