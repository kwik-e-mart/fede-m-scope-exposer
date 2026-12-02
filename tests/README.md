# Tests

[BATS](https://github.com/bats-core/bats-core) tests for the repository scripts.
They need `bats`, `jq`, `yq` and `gomplate`; no network, cluster or credentials.

```bash
tests/run                      # bats -r tests/
tests/run --filter 'updating'  # extra arguments go to bats
```

## Layout

| Path | Purpose |
|------|---------|
| `tests/helpers/common.bash` | Shared helpers. Load with `load '../helpers/common'` (adjust the depth). |
| `tests/helpers/alb.bash` | ALB mocks for `verify_ingress_reconciliation`: `alb_setup`, `https_rules <domain> '<specs>'` (also tags its target groups as this ingress's), `alb_calls`, `alb_tags_call <names>`. |
| `tests/helpers/lease.bash` | Lease fixtures and a fake clock: `lease_setup [epoch]` puts `date -u +%s` and `sleep` (which advances the clock and records `sleep N`) first in `PATH`; `lease_is <holder> <renewed-epoch> <transitions> [resourceVersion]`, `lease_missing`, `lease_time`. |
| `tests/helpers/workflows.bash` | Resolves a deployment workflow as the engine does: base fixture, its `include`s, then the override. |
| `tests/fixtures/scopes/<ref>/` | Base deployment workflows of `nullplatform/scopes` at each version Spin runs. |
| `tests/fixtures/ingress/` | Ingresses rendered from the scopes v1.17.0 templates and the exposer's `empty.yaml.tpl`. |
| `tests/mocks/` | One generic mock; `np`, `kubectl`, `aws` and `sleep` point to it. |
| `tests/<area>/*.bats` | Tests, mirroring the path of the script under test. |

## Helpers

| Helper | Behavior |
|--------|----------|
| `setup_common` | Call from `setup`. Uses `$BATS_TEST_TMPDIR` (`$TEST_TMP`), puts `tests/mocks` first in `PATH`, exports `REPO_ROOT`, `CALLS_FILE` and `MOCK_DIR`. |
| `mock_on <cmd> '<glob>' [--stdout <text>\|--stdout-file <path>] [--rc N] [--stderr <text>]` | Registers a response for calls whose arguments (`$*`) match the glob. Repeated registrations of the same glob form a queue; the last one repeats. Globs are tried in first-registration order, so register specific ones first. |
| `mock_reset <cmd> '<glob>'` | Drops the queued responses of a glob, so the next `mock_on` replaces them and keeps its position. |
| `calls_of <cmd>` | Prints the recorded arguments of each call to `<cmd>`, one per line. |
| `run_step <file> [previous files...]` | Runs like the workflow engine, `bash -c 'source previous && source file && echo NEXT'`, through `run`. |
| `assert_next` / `assert_no_next` | Whether the step let the next one run (`NEXT` printed and status 0). |
| `assert_output [<text>]` / `assert_calls [<text>]` | Compares the whole `$output` / every recorded call (`<cmd> <args>`, in order) with `<text>` or stdin (a heredoc); prints a diff on mismatch. |
| `resolved_step_names <ref> <workflow> [override.yaml]` | Final top-level step order, one per line (`workflows.bash`). |
| `missing_anchors <ref> <workflow> [override.yaml]` | Override steps whose `before`/`after` matched nothing, as `<step> after: <anchor>` (`workflows.bash`). |

A call with no matching glob exits 127 with `mock <cmd>: no response registered for: <args>`
on stderr. `sleep` never waits and succeeds when nothing is registered.

Model real CLI behavior in fixtures: `np` prints API errors to stdout as
`{"error": "request failed with status 400: <body>"}` and exits 1.

## Conventions

- Write the test first and confirm it fails against the unchanged script.
- Assert the complete output and call list with `assert_output` and `assert_calls`, not substrings.
- End every `[[ ]]` that is not the last line of a test with `|| false`; Bash does
  not fail the test on it otherwise.
- No `bats-assert` or submodules.
