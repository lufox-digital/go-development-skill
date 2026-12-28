<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Go Mutation Testing

> `${CLAUDE_SKILL_DIR}` is a placeholder in this file: Claude Code replaces it only in `SKILL.md`, and the shell does not set it. Before you run a command or open a path from this file, replace it with the absolute path of the directory that holds this skill's `SKILL.md`. Claude Code prints that path as "Base directory for this skill" when the skill loads.

Mutation testing measures test quality by introducing small code changes (mutations) and verifying tests detect them. Higher scores indicate more effective tests.

## Tool: Gremlins

[go-gremlins](https://github.com/go-gremlins/gremlins) is the recommended mutation testing tool for Go.

```bash
# Install
go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.6.0

# Run
gremlins unleash --config=.gremlins.yaml
```

## Configuration

Create `.gremlins.yaml` in project root. gremlins v0.6.0 reads only the keys of
its [reference configuration](https://gremlins.dev/latest/usage/configuration/):
settings for `gremlins unleash` go under `unleash:`, mutators under `mutants:`.

```yaml
unleash:
  # Machine-readable report (JSON; gremlins writes no HTML report)
  output: mutation-report.json
  # Multiplier for the per-mutant test timeout (default 3)
  timeout-coefficient: 5
  # gremlins exits with code 10 when the efficacy is at or below this value
  threshold:
    efficacy: 60
  # Regular expressions on the path relative to the module root.
  # Test files (_test.go) are always excluded.
  exclude-files:
    - "(^|/)test/"         # Test helpers
    - "(^|/)mock/"         # Mock implementations
    - "(^|/)generated/"    # Generated code

mutants:
  arithmetic-base:
    enabled: false           # on by default
  conditionals-boundary:
    enabled: true            # < to <=, > to >=
  conditionals-negation:
    enabled: true            # == to !=
  increment-decrement:
    enabled: true            # ++ to --
  invert-logical:
    enabled: true            # && to || (off by default)
  invert-negatives:
    enabled: true            # -x to x
  invert-loopctrl:
    enabled: true            # break to continue (off by default)
```

gremlins has no package list: it mutates the module below the path given to
`gremlins unleash [path]`. Narrow the scope with `exclude-files`. Go's regexp
has no lookahead, so name each excluded directory (`"^cmd/"`).

### gremlins v0.6.0 traps

- **Unknown keys are ignored without a warning.** A top-level `threshold:`,
  `exclude:`, `mutators:`, `coverage:` or `test-packages:` changes nothing,
  and gremlins runs with its defaults: in two repositories this went unnoticed
  for months. The shared `go-mutation-testing.yml` fails on such keys; check
  another setup against `gremlins unleash --help`, whose flag names are the
  `unleash.` keys. The JSON schema on gremlins.dev is no check: it allows
  unknown keys and lacks `diff` and `exclude-files`.
- **`exclude-files` takes regular expressions, not globs.** `"**/mock/**"` stops
  gremlins with `error parsing regexp`; write `"(^|/)mock/"`.
- **An empty diff means "everything changed".** With `--diff <ref>` and no
  change against the ref, gremlins mutates every line. Skip the run when
  `git diff --quiet --merge-base <ref> -- '*.go'` exits 0.
- **Diff ranges are per hunk.** gremlins treats the added lines of one hunk as
  one contiguous range from the first added line on, so added lines further
  down the same hunk can fall outside it.
- **`No results to report.`** is all gremlins prints, with exit 0, when it
  finds no mutant at all; there are no count lines to parse.
- **Exit codes:** 0 for a finished run, 10 or 11 when the efficacy or mutant
  coverage is at or below its threshold, 1 for an error.

## Understanding Results

| Metric | Meaning |
|--------|---------|
| **Killed** | Tests detected the mutation (good!) |
| **Lived** | Tests missed the mutation (needs improvement) |
| **Not covered** | No test covers the line; gremlins does not run it |
| **Timed out** | The tests did not finish within the timeout |
| **Skipped** | Outside the diff in `--diff` mode |

**Test Efficacy** = Killed / (Killed + Lived). Timed-out and not-covered
mutants do not count, so a run with Killed 0 and Lived 0 prints 0.00% without
having measured anything.

Target: **60%+ for production code**

## CI Integration

### GitHub Actions Workflow

```yaml
name: Mutation Testing

on:
  push:
    branches: [main]
  pull_request:
    paths:
      - '**.go'
      - '.gremlins.yaml'

jobs:
  mutation:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-go@v5
        with:
          go-version-file: go.mod

      - name: Install gremlins
        run: go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.6.0

      - name: Run mutation tests
        run: |
          gremlins unleash --config=.gremlins.yaml 2>&1 | tee output.txt
          SCORE=$(grep -oP 'Test efficacy: \K[\d.]+' output.txt || echo "0")
          echo "Mutation Score: ${SCORE}%"
          if (( $(echo "$SCORE < 60" | bc -l) )); then
            echo "::warning::Mutation score below 60%"
          fi

      # The `|| echo "0"` above is load-bearing in a way that hides failure:
      # gremlins compiles the packages it mutates, and one it cannot build is
      # reported as "[build failed]" — after which it stops without printing
      # "Test efficacy" at all. The fallback then makes the job publish 0% and
      # pass, which reads as a measured result rather than a run that never
      # happened. Check for it explicitly.
      - name: Fail on packages gremlins could not build
        if: always()
        run: |
          [ -f output.txt ] || exit 0
          grep -q '\[build failed\]' output.txt || exit 0
          echo "::error::gremlins could not build these packages:"
          grep '\[build failed\]' output.txt
          exit 1

      - name: Upload reports
        uses: actions/upload-artifact@v4
        with:
          name: mutation-reports
          path: mutation-report.json
```

### Diff-Based Testing (PRs only)

For efficiency, only test mutations in changed files on PRs:

```yaml
- name: Run mutation tests (diff only)
  if: github.event_name == 'pull_request'
  run: |
    BASE_REF="${{ github.event.pull_request.base.sha }}"
    gremlins unleash --config=.gremlins.yaml --diff "$BASE_REF"
```

## A Score of 0% Means "Nothing Ran"

gremlins does not partially degrade. If any package it mutates fails to
compile, it prints `[build failed]` for that package and stops — no efficacy
line is emitted at all. Every score-extraction idiom in the wild falls back to
`0` when the line is missing, so the job publishes **0%** and passes.

This is easy to ship and hard to notice, because a low score looks like a
test-quality problem rather than a run that never happened.

Two things cause it in practice:

- **Generated sources that are not committed.** templ, sqlc, mockgen and
  friends produce `*.go` files that CI must generate before gremlins runs.
  A repo where `go test` works locally (generated files present) fails here.
  Pass the codegen command in a pre-build step.
- **Build tags.** A package that only compiles under `integration` or `e2e`
  fails the default build.

Put the `[build failed]` check in its **own step**. The run step usually
carries `continue-on-error: true` so a low score does not fail the workflow —
and that would swallow the build check too. A missing score is a threshold
question; a package that does not compile is not.

## Makefile Integration

```makefile
.PHONY: mutation
mutation:
	@rm -f mutation-report.json mutation-output.txt
	@echo "Running mutation tests..."
	@gremlins unleash --config=.gremlins.yaml > mutation-output.txt 2>&1; rc=$$?; \
	cat mutation-output.txt; \
	if [ $$rc -eq 10 ] || [ $$rc -eq 11 ]; then \
	  echo "mutation score at or below the threshold (exit $$rc)"; \
	elif [ $$rc -ne 0 ]; then exit $$rc; fi

.PHONY: mutation-report
mutation-report: mutation
	@if [ -f mutation-report.json ]; then \
	  jq '{test_efficacy, mutations_coverage, mutants_killed, mutants_lived}' mutation-report.json; \
	elif grep -qx 'No results to report.' mutation-output.txt; then \
	  echo "no mutation-report.json: gremlins found no mutant"; \
	else echo "gremlins wrote no mutation-report.json; see its output above"; exit 1; fi
```

gremlins writes the report before it exits 10 or 11 on a score at or below
the threshold, so `mutation` reports such a run and fails only on an error
(exit 1). Without any mutant gremlins prints `No results to report.` and writes
no report. When it cannot write the report it logs the error and still exits
0, so `mutation-report` fails unless the log shows the no-mutant case. The
stale files are removed first so `jq` never reads an old run.

## Improving Mutation Score

### Common Surviving Mutations

1. **Boundary conditions** - Add tests for `<` vs `<=`, `>` vs `>=`
2. **Error paths** - Test both success and failure cases
3. **Loop controls** - Verify break/continue behavior
4. **Negation** - Test both true and false conditions
5. **Increment/Decrement** - Check exact values, not just "changed"

### Example: Fixing a Survivor

```go
// Original code
func IsValid(x int) bool {
    return x > 0  // Mutation: x >= 0 survives
}

// Original test (insufficient)
func TestIsValid(t *testing.T) {
    assert.True(t, IsValid(1))   // x > 0 and x >= 0 both pass
    assert.False(t, IsValid(-1)) // x > 0 and x >= 0 both fail
}

// Fixed test (kills the mutation)
func TestIsValid(t *testing.T) {
    assert.True(t, IsValid(1))
    assert.False(t, IsValid(-1))
    assert.False(t, IsValid(0))  // Boundary case kills x >= 0
}
```

## Hand-rolled mutations: a build failure is not a caught defect

Gremlins is the tool, but a targeted question — "does anything actually pin this
one line?" — is usually answered faster by injecting the defect yourself. That
loop has a failure mode the tool does not have, and it reports the wrong answer
in the reassuring direction.

Removing a call often orphans its import. `go test ./...` then exits non-zero on
`"slices" imported and not used`, the loop sees a non-zero exit, and prints
CAUGHT for a mutation no assertion ever saw. The run measured the compiler.

`scripts/mutate.py` runs a list of such defects and does not have this failure
mode. Write the defects as JSON; each `old` text must occur exactly once in its
file:

```json
[
  {"name": "limit ignored", "file": "pool.go", "old": "n >= max", "new": "false"}
]
```

```bash
PY=$(env -u VIRTUAL_ENV -u CONDA_PREFIX uv python find --system --directory "${CLAUDE_SKILL_DIR}" ">=3.11") && env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --python "$PY" "${CLAUDE_SKILL_DIR}/scripts/mutate.py" --tree . --mutations mutations.json --build 'go test -exec true ./...' --test 'go test -v -p 1 -timeout 120s -count=1 -run TestPool ./...'
```

- **Each mutation gets a fresh copy without `.git`,** so an uncommitted guard is
  safe, an interrupted run leaves no mutation behind, and a file that a failing
  test writes does not make the next mutation look caught. A loop that restores
  with `git checkout -- <file>` discards an uncommitted guard, because that
  command goes back to the last commit.
- **It checks every `old` text before the first run, and runs the unchanged copy
  first.** A list with a wrong anchor, a suite that is red already, or a `-run`
  pattern that selects no test gives exit status 2 and no result.
- **`caught` needs the name of a failed test.** The other results are
  `SURVIVED`, `DOES NOT BUILD` and `UNCLEAR` (the command failed and named no
  test, for example after `panic: test timed out`, or it was stopped). A command
  is stopped after `--timeout` seconds (900 by default) or `--max-output` MB of
  output (50 by default). The exit status is 0 only when every mutation was
  caught.
- **Keep `-v -p 1` in the test command.** Without them, `go test` holds the
  output of a package in memory until the package ends, so `--max-output` cannot
  stop a mutation that prints without an end.
- Where a mutation orphans a symbol, keep the symbol in use
  (`_ = slices.Clone(x)`, `_ = uuid.New()`), so that the defect is the only
  change.
- For a runner in a container, write `{tree}` in both commands where the path of
  the copy belongs: `--test 'docker run --rm -v {tree}:/src:ro …'`. The time
  limit ends only the `docker` command, not the container, so give the tests a
  limit of their own (`go test -timeout`).
- **`--tree` must hold everything that the tests read,** and `TMPDIR` must be
  outside it. A `replace` or a link with a relative path out of the tree is not
  found in the copy, so the run ends with exit status 2.
- Write a `replace` that points into the tree with a relative path. With an
  absolute path, Go compiles the original, and a mutation there counts as
  `SURVIVED`.
- The test command must print plain text, so do not use `go test -json`.
- A process that a test starts in a process group or session of its own
  (`Setpgid`, `Setsid`) is not ended. If it keeps a port, the next mutation can
  count as `caught`: read the name of the failed test.

`go test -exec true` is the gate, because it compiles the packages with their
tests and applies the same vet checks as the test run, but starts `true` instead
of the test binaries. `-run '^$'` still runs `init` and `TestMain`, so a
mutation that breaks their setup would count as not built. A mutation that
builds and only trips one of these checks — a `%d` verb given a string, say —
passes a `go build` guard and then produces the identical
`FAIL [build failed]` the section is about. `go vet ./...` is too strict: it runs
more checks than `go test`, so a mutation that the tests can run, such as an
early `return`, counts as not built.

A mutation that survives is the finding. Before writing the test that catches it,
check the assertion will reach the mutated code at all: a test that rebuilds the
production expression in its own body holds whatever production does, so it stays
green through every mutation of the real thing. Extract the expression into a
named function and have production call it.

Then have the test call it for the **actual** value only. The expected value must
come from somewhere the mutation cannot move: a literal, or an invariant of the
result. Calling the extracted function on both sides reproduces the original
defect one level up — a mutation shifts both sides together and the test stays
green. "The id splits into two parts on the underscore, the first is this literal
GUID, the second parses as a GUID, and two calls differ" are invariants; "equals
`membershipID(group)`" is not an assertion at all.

## Best Practices

1. **Start with 60% threshold** - Increase as tests mature
2. **Exclude generated code** - Focus on hand-written logic
3. **Check the config keys** - gremlins ignores unknown keys without a warning
4. **Run on CI** - Catch regressions early
5. **Diff mode for PRs** - Full runs on main branch only

## Related

- `references/testing.md` - General testing patterns
- `references/fuzz-testing.md` - Complementary input validation testing
- [go-gremlins documentation](https://github.com/go-gremlins/gremlins)
