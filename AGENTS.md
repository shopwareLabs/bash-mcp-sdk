# bash-mcp-sdk — Agent Guide

The SDK is one vendored file, `lib/mcpserver_core.sh`; `README.md` is the human-facing reference. Read the section a task touches rather than working from this file alone.

## Before editing

- Stdout carries the JSON-RPC stream. Only the response path writes to it; anything else corrupts the protocol (§Stdout discipline).
- Classify every change to a public name, argument order, or stdout shape before writing it (§Compatibility contract).
- `lib/mcpserver_core.sh` sources nothing and serves the protocol alone (§Scope).
- Every change to the file extends its BATS suite in the same commit (§Testing).
- The pre-flight block at the top of `lib/mcpserver_core.sh` must parse and run under every version it rejects (§Pre-flight guards).
- A public-surface change updates the API and configuration tables (`README.md` §API).
- The same change adds a `CHANGELOG.md` entry classified per §Compatibility contract.
- A change to what a server script can rely on or has to do updates `docs/server-contract.md`.

## Navigation

| Path | Role |
|---|---|
| `lib/mcpserver_core.sh` | The SDK, the only file consumers vendor; every unprefixed function is public API (`README.md` §API) |
| `docs/server-contract.md` | The consumer contract: tool dispatch and schema enforcement, the before-tool hook, per-call files, cancellation and shutdown, and a consumer's `EXIT` handler |
| `docs/architecture.md` | The cross-function runtime design: request lifecycle, tool containment, the lifeline, cancellation, shutdown, and the partial-line handoff |
| `docs/deliberate-patterns.md` | Deliberate kept patterns and accepted non-fixes, with the reason for each and the surface that owns its behavior |
| `tests/` | The BATS suites and their helpers; every change to `lib/mcpserver_core.sh` extends them in the same commit |
| `.github/workflows/ci.yml` | CI: ShellCheck, the BATS container matrix, and the `old-bash-preflight` job |
| `scripts/test-linux.sh` | Runs the BATS suite in the distro and `bash-<major>.<minor>` containers and ShellCheck in the `koalaman/shellcheck-alpine` image, locally |
| `scripts/shellcheck.sh` | Runs ShellCheck over `lib`, `tests`, `scripts` and `.github/scripts`; CI and `scripts/test-linux.sh` call it |
| `.agents/extensions/software-writer/` | Project conventions delivered to the software-writer extension files |
| `CHANGELOG.md` | Keep a Changelog record; an entry accompanies every released change |

## Scope

The repository carries the MCP protocol layer and nothing else. Config discovery, environment detection, and container command wrapping are consumer concerns and live in the consuming repositories. A change that needs a helper from outside `lib/mcpserver_core.sh` does not belong here — `tests/core_standalone.bats` fails when one is introduced.

## Compatibility contract

`lib/mcpserver_core.sh` is a public API. Consumers have vendored copies pinned to a tag, so:

- Renaming or removing a function, or changing its argument order, is a **major** bump.
- Changing what a function writes to stdout is a **major** bump — servers pipe that into tool results.
- Adding a function, a handled method, or a schema keyword the validator enforces is a **minor** bump.
- The variables consumers set — `MCP_TOOLS_LIST_FILE`, `MCP_CONFIG_FILE`, `MCP_LOG_FILE`, `MCP_EXTRA_LOG_FILE`, `MCP_LOG_STDERR`, `PROJECT_ROOT` — are part of that API. Names prefixed `_MCP_` are internal: they carry no guarantee and can change in any release.
- Sourcing the file with no other file present is guaranteed across majors.

Tightening the validator is a **major** bump even though it fixes a hole: arguments a consumer's clients send today start returning `isError` after the upgrade.

## Stdout discipline

Stdout carries the JSON-RPC stream. Sourcing the file copies the process's stdout to a private descriptor held in `_MCP_PROTOCOL_FD` and points fd 1 at stderr. A server's own writes to fd 1 after the `source` line therefore stay off the stream. `process_request` in the server loop, the cancel-hook subshell and `_server_teardown` close that descriptor, so no tool or hook `run_mcp_server` starts inherits it.

`run_mcp_server` captures each dispatch's stdout and writes it to that descriptor. Only response construction therefore writes there: `create_response`, `create_error_response`, and the deferred responses `handle_tools_call` replays for requests that arrived mid-call. Diagnostics go to `log`. `read_json_file` prints the parsed document, and every call site captures it in a command substitution, so that output never reaches the protocol stream.

`_mcp_tool_schema` and `_mcp_validate_against_schema` print a schema or a diagnostic to stdout the same way. Every call site captures that in a command substitution except the one inside `validate_tool_arguments`. `_mcp_tool_text_result` prints a tool result the same way, and every call site captures it in a command substitution. `_mcp_tool_text_response` prints the response `create_response` builds around such a result, and its one caller, `handle_tools_call`, passes it through as that call's response.

`_mcp_install_hint` prints its remediation lines to stdout so the function stays pure and directly testable. Every call site redirects them to stderr with `>&2`, which keeps them off the protocol stream. A new call site has to add that redirect. `validate_tool_arguments` is the one deliberate exception: it prints a human-readable message and returns 1.

`handle_tools_call` turns a message of that shape, built by the `_mcp_validate_against_schema` call it makes itself, into an `isError` result. `run_mcp_server` also takes over the process's EXIT trap and expects to be that process's last call. The handler it displaces is not lost. `_server_teardown` runs it after the SDK's own cleanup, with its stdout redirected to stderr so it stays off the protocol stream.

The consumer contract is stated in `docs/server-contract.md` §Cancelling and shutting down.

## Pre-flight guards

The top of `lib/mcpserver_core.sh` enforces the dependency floors in `README.md` §Requirements, before `set -euo pipefail` and before anything else runs.

Two constraints bind every edit to that block. It must parse and run under every version it rejects, so it uses no construct newer than Bash 3.2 — a rejected version that cannot parse the guard never reaches it. And its diagnostics go to stderr, both because stdout carries the protocol (§Stdout discipline) and because no protocol error is constructible there: `create_error_response` builds every envelope with `jq`.

Bash arithmetic and the `jq` version comparison sit in `_mcp_`-prefixed helpers that take their input as arguments, which is what makes them testable. `BASH_VERSINFO` is readonly, so a suite cannot fake a version in-process. The Bash arm is covered end to end only where the machine carries a Bash below 5.1. The `old-bash-preflight` CI job runs `tests/preflight.bats` on `bash:3.2` and `bash:5.0` with `REQUIRE_OLD_BASH=1`.

That makes the end-to-end case fail instead of skipping when no Bash below 5.1 is found at `/bin/bash`, `/usr/bin/bash` or `/usr/local/bin/bash`. The job installs a current Bash at `/bin/bash` with `apk`, which runs BATS. The image's old Bash stays at `/usr/local/bin/bash`, which the case probes. The job fails when that Bash does not match the matrix version.

The case also fails when the old Bash's stderr holds a syntax error, a bad substitution, an invalid option or a missing command. That catches run-time failures of constructs newer than 3.2 beyond the parse errors. The other CI legs (Debian, Alpine, `bash:5.1`, `bash:5.3`) carry no such Bash and skip that case. The job's two images are 3.2 and 5.0.

Bash 3.2 is the newest Bash whose constructs the block may use and the Bash stock macOS ships. Bash 5.0 is the newest version below the floor.

## Testing

Setup and run commands live in `README.md` §Testing. On top of them, two conventions apply. Every change to `lib/mcpserver_core.sh` extends its suite in the same commit, and `tests/` is the only place the validator's diagnostic precedence (missing > unknown > type > pattern > length > range > items > enum > oneOf) is pinned. Suites locate the repository through `tests/test_helper/common_setup.bash`, which walks up to the directory containing `.bats/`, so they work from any invocation directory but fail confusingly when `setup-bats.sh` has never run.

## Releasing

1. Land the change on `main` with tests.
2. Update `CHANGELOG.md`.
3. Tag `vX.Y.Z` per §Compatibility contract and publish a GitHub release — consumers' Renovate configs watch `github-releases`.
