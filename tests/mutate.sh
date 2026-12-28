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
    local expectation="$1" status="$2"
    count=$((count + 1))
    if [[ "$status" -eq 0 ]]; then
        echo "ok   $expectation"
    else
        echo "FAIL $expectation"
        echo "$out"
        fail=1
    fi
}
has() {
    local pattern="$1"
    grep -qE -- "$pattern" <<<"$out"
}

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
    local name="$1" old="$2" new="$3"
    printf '{"name":"%s","file":"code.txt","old":"%s","new":"%s"}' "$name" "$old" "$new"
}

mutate "[$(one limit limit=3 limit=4)]"
check "every mutation caught: exit 0" "$((rc != 0))"
has '^caught +limit$' && has '^    TestLimit$'; check "a caught mutation names the failed test" $?

mutate "[$(one limit limit=3 limit=4),$(one color color=red color=blue)]"
check "a survivor: exit 1" "$((rc != 1))"
has '^SURVIVED +color$'; check "a survivor is reported" $?
has '^1 SURVIVED, 1 caught$'; check "the last line counts the results" $?

mutate "[$(one word limit=3 syntax)]"
[[ "$rc" -eq 1 ]] && has '^DOES NOT BUILD +word$'; check "a mutation that does not build is not caught" $?

mutate "[$(one hang color=red crash)]"
[[ "$rc" -eq 1 ]] && has '^UNCLEAR +hang$' && has 'timed out'; check "a failure without a failed test is unclear" $?

# Without the restore, the second mutation runs with the first one in place.
printf 'size=1\n' >"$TREE/other.txt"
mutate "[$(one first limit=3 limit=4),{\"name\":\"second\",\"file\":\"other.txt\",\"old\":\"size=1\",\"new\":\"size=2\"}]"
has '^caught +first$' && has '^SURVIVED +second$'; check "the file is restored between mutations" $?

mutate "[$(one good limit=3 limit=4),$(one gone missing x),$(one twice = :),$(one same red red)]"
[[ "$rc" -eq 2 ]] && has 'gone: .* 0 times' && has 'twice: .* 2 times' && has 'same: .* equal' && ! has '^caught'
check "a bad anchor stops the run before the first mutation" $?

printf 'size=1\n' >"$WORK/outside.txt"
mutate '[{"name":"out","file":"../outside.txt","old":"size=1","new":"size=2"}]'
check "a file outside the tree is refused" "$((rc != 2))"

mutate '[{"name":"null","file":"code.txt","old":"limit=3","new":null}]'
[[ "$rc" -eq 2 ]] && has 'mutation 1: TypeError'; check "a mutation without a text is refused" $?

mkfifo "$TREE/pipe"
mutate "[$(one limit limit=3 limit=4)]"
[[ "$rc" -eq 2 ]] && has 'copy of .*pipe'; check "a tree that cannot be copied is no measurement" $?
rm "$TREE/pipe"

mutate "[$(one limit limit=3 limit=4)]" --test 'exit 1'
[[ "$rc" -eq 2 ]] && has 'unchanged copy does not pass'; check "a red start is no measurement" $?

# shellcheck disable=SC2016 # the script's own shell expands it
mutate "[$(one limit limit=3 limit=4)]" --test 'test -d {tree} && test ! -e {tree}/.git && test "$(pwd)" = {tree}'
check "{tree} is the copy, without .git" "$((rc != 1))"

# A failing test can leave files that make every later run fail.
mutate "[$(one first limit=3 limit=4),$(one second color=red color=blue)]" \
    --test 'test ! -e left && { grep -q limit=3 code.txt || { touch left; echo "--- FAIL: TestLimit"; exit 1; }; }'
has '^caught +first$' && has '^SURVIVED +second$'; check "files of an earlier run do not stay" $?

mutate "[$(one limit limit=3 limit=4)]" --test 'echo "ok  	example.org/a	0.01s [no tests to run]"'
[[ "$rc" -eq 2 ]] && has 'no test ran'; check "a filter that selects no test is no measurement" $?

mutate "[$(one color color=red color=blue)]" \
    --test 'echo "ok  	example.org/a	0.01s"; echo "ok  	example.org/b	0.01s [no tests to run]"'
[[ "$rc" -eq 1 ]] && has '^SURVIVED +color$'; check "one package without a selected test is fine" $?

chmod 444 "$TREE/code.txt"
mutate "[$(one limit limit=3 limit=4)]"
[[ "$rc" -eq 0 ]] && has '^caught +limit$'; check "a read-only file can be mutated" $?
chmod 644 "$TREE/code.txt"

mutate '[{"name":"git","file":".git/config","old":"a","new":"b"}]'
[[ "$rc" -eq 2 ]] && has 'mutation 1: ValueError'; check "a file below .git is refused" $?

mutate '[{"name":"bytes","file":"code.txt","old":"limit=3","new":"\ud800"}]'
[[ "$rc" -eq 2 ]] && has 'mutation 1: UnicodeEncodeError'; check "a text that UTF-8 cannot hold is refused" $?

ln -s "$TREE/code.txt" "$TREE/link"
mutate "[$(one limit limit=3 limit=4)]" --test 'grep -q limit=3 link || { echo "--- FAIL: TestLink"; exit 1; }'
[[ "$rc" -eq 0 ]] && has 'TestLink'; check "an absolute link into the tree points into the copy" $?
rm "$TREE/link"

mutate "[$(one limit limit=3 limit=4)]" --timeout 1 \
    --test 'grep -q limit=3 code.txt || { echo loop; sleep 20; exit 1; }'
[[ "$rc" -eq 1 ]] && has '^UNCLEAR +limit$' && has 'stopped after 1 s'; check "a command that hangs ends after the time limit" $?

SECONDS=0
mutate "[$(one limit limit=3 limit=4)]" --test "{ sleep 3; touch $WORK/late; } & $TEST"
check "a process left in the background does not hold the run" "$((rc != 0 || SECONDS >= 3))"
sleep 3
late=0
[[ -e "$WORK/late" ]] && late=1
check "a process left in the background is ended" "$late"

mutate "[$(one limit limit=3 limit=4)]" --failed-re '^(?:FAIL (\S+)|ERROR)' \
    --test 'grep -q limit=3 code.txt || { echo ERROR; exit 1; }'
[[ "$rc" -eq 1 ]] && has '^UNCLEAR +limit$'; check "a match without a name is unclear" $?

mutate "[$(one limit limit=3 limit=4)]" \
    --test 'grep -q limit=3 code.txt || { echo "x--- FAIL: TestLimit (0.00s)"; exit 1; }'
check "output without a line end before the marker" "$((rc != 0))"

BUILD_OK="$BUILD"
# shellcheck disable=SC2016 # the script's own shell expands it
BUILD='! grep -q syntax code.txt || { echo "# example.org/a"; echo "./a.go:3:9: undefined: y"
for i in 1 2 3 4 5 6 7 8 9; do echo "ok  	example.org/p$i	0.01s [no tests to run]"; done; echo FAIL; false; }'
mutate "[$(one word limit=3 syntax)]"
has 'a.go:3:9: undefined: y' && ! has 'example.org/p9'
check "the compiler message is shown, without the packages that passed" $?
BUILD="$BUILD_OK"

# shellcheck disable=SC2016 # the script's own shell expands it
mutate "[$(one limit limit=3 limit=4)]" --test 'grep -q limit=3 code.txt || {
for i in 1 2 3 4 5 6 7 8 9 10; do echo "=== RUN   Test$i"; echo "    --- PASS: Test$i/sub (0.00s)"; done
echo "panic: test timed out after 2m"; for i in 1 2 3 4 5 6; do echo "goroutine $i"; done; exit 2; }'
[[ "$rc" -eq 1 ]] && has '^UNCLEAR +limit$' && has 'panic: test timed out' && ! has 'RUN|PASS'
check "the reason is shown with the output of go test -v" $?

printf '%s' "[$(one first limit=3 limit=4),$(one second color=red color=blue)]" >"$WORK/mutations.json"
out="$(PYTHONIOENCODING=ascii python3 "$SCRIPT" --tree "$TREE" --mutations "$WORK/mutations.json" \
    --test 'grep -q limit=3 code.txt || { echo "--- FAIL: TestÜ"; exit 1; }' 2>&1)"
has '^caught +first$' && has '^SURVIVED +second$'; check "a name that the terminal cannot print does not end the run" $?

mkdir "$TREE/cache"
touch "$TREE/cache/module"
chmod 555 "$TREE/cache"
# shellcheck disable=SC2016 # the script's own shell expands it
mutate "[$(one limit limit=3 limit=4),$(one color color=red color=blue)]" \
    --test '[ "$(find .. -name module | wc -l)" -eq 1 ] || { echo "--- FAIL: TestCopies"; exit 1; }'
check "a read-only folder of an earlier copy does not stay" "$((rc != 1))"
has '^2 SURVIVED$'; check "each mutation finds one copy only" $?
chmod 755 "$TREE/cache"
rm -r "$TREE/cache"

mutate "[$(one limit limit=3 limit=4)]" --timeout 1 \
    --test 'grep -q limit=3 code.txt || { echo "--- FAIL: TestA"; sleep 20; exit 1; }'
[[ "$rc" -eq 1 ]] && has '^UNCLEAR +limit$'; check "the time limit wins over a named failure" $?

# 2 MB are enough to pass the limit of 1 MB. Never write an endless loop here:
# with a defect in the limit, it fills the memory and the disk of the machine.
mutate "[$(one limit limit=3 limit=4)]" --max-output 1 --timeout 10 \
    --test 'grep -q limit=3 code.txt || { echo "--- FAIL: TestA"; head -c 2000000 /dev/zero | tr "\0" x; sleep 20; }'
[[ "$rc" -eq 1 ]] && has '^UNCLEAR +limit$' && has 'stopped after 1 MB of output'
check "a command that prints too much is ended" $?

mutate "[$(one first limit=3 limit=4),$(one second color=red color=blue)]" \
    --test "grep -q limit=3 code.txt || { mkfifo '$TREE/pipe'; echo '--- FAIL: TestA'; exit 1; }"
[[ "$rc" -eq 2 ]] && has '^caught +first$' && has 'aborted'; check "a copy that fails later ends the run with 2" $?
rm -f "$TREE/pipe"

mkdir "$WORK/tmp"
printf '%s' "[$(one limit limit=3 limit=4)]" >"$WORK/mutations.json"
out="$(TMPDIR="$WORK/tmp" timeout 2 python3 "$SCRIPT" --tree "$TREE" --mutations "$WORK/mutations.json" \
    --test "sleep 4; touch $WORK/orphan" 2>&1)"
sleep 3
left="$(find "$WORK/tmp" -mindepth 1 -maxdepth 1; find "$WORK" -maxdepth 1 -name orphan)"
out="$left"
check "a stopped runner leaves no process and no copy" "$((${#left} > 0))"

[[ "$(sha256sum "$TREE/code.txt")" = "$before" ]]; check "the tree itself is unchanged" $?

echo "$count checks"
exit "$fail"
