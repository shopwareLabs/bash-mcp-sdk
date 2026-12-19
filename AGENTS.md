# bash-mcp-sdk — Agent Guide

Source of truth for one file, `lib/mcpserver_core.sh`, the Bash MCP server framework. Consumers vendor the file and pin a tagged release. Nothing here is installed or executed in place. Human-facing documentation lives in `README.md`. Read the section a task touches rather than working from this file alone.

## Before editing

- Stdout carries the JSON-RPC stream. Only the response path writes to it; anything else corrupts the protocol (§Stdout discipline).
- Classify every change to a public name, argument order, or stdout shape before writing it (§Compatibility contract).
- `lib/mcpserver_core.sh` sources nothing and serves the protocol alone (§Scope).
- Every change to the file extends its BATS suite in the same commit (§Testing).
- The pre-flight block at the top of `lib/mcpserver_core.sh` must parse and run under every version it rejects (§Pre-flight guards).
- A public-surface change also updates the API and configuration tables (`README.md` §API) and gets a `CHANGELOG.md` entry classified per §Compatibility contract. A change to what a server script can rely on or has to do also updates `docs/server-contract.md`.

## Navigation

| Path | Role |
|---|---|
| `lib/mcpserver_core.sh` | The SDK — the only file consumers vendor; every unprefixed function is public API (`README.md` §API) |
| `docs/server-contract.md` | The consumer contract: tool dispatch and schema enforcement, the before-tool hook, per-call files, cancellation and shutdown, and a consumer's `EXIT` handler |
| `docs/deliberate-patterns.md` | Deliberate kept patterns and accepted non-fixes, with the reason for each and the surface that owns its behavior |
| `tests/preflight.bats` | Pins the dependency guards: the Bash and `jq` floor comparisons, the refusals a missing, unrunnable or too-old dependency produces, the per-platform install hint, and that the block sits above the file's own `set -euo pipefail` so a refusal leaves the caller's shell options untouched; its end-to-end old-Bash case is described in §Pre-flight guards |
| `tests/core_standalone.bats` | Pins the boundary: the file sources nothing, a server needs no other file |
| `tests/exit_trap_isolation.bats` | Pins the post-loop reset of `_MCP_IN_SERVER_LOOP`, observed inside the subshell that isolates the call |
| `tests/exit_trap_chaining.bats` | Pins that the teardown runs the EXIT handler a caller installed before `run_mcp_server`: on clean exit and on `SIGTERM`, with `/dev/null` as its stdin, a failing handler logged and leaving the exit status alone, a `;`-joined handler run whole, the handler's stdout off the protocol stream, an overrunning handler killed and logged, and a signal it raises still ending the server; and that a call isolated in a subshell runs the caller's handler once |
| `tests/mcp_argument_validation.bats` | Pins the validator, including its diagnostic precedence, and the refusal of a schema keyword of the wrong type, naming each keyword's path, with an unknown keyword's message taking precedence |
| `tests/tool_declaration.bats` | Pins that the tools list decides which tools a `tools/call` reaches: an undeclared `tool_*` function or cancel hook answers `-32601`, an entry with no or a `null` `inputSchema` and a name declared twice answer `isError`, an unreadable list answers `isError` rather than `-32601`, and an executable on `PATH` runs neither as a tool nor as a cancel hook |
| `tests/resource_discovery.bats` | Pins the empty resources discovery under `run_mcp_server`: `resources/list` and `resources/templates/list` answer `{"resources":[]}` and `{"resourceTemplates":[]}` only when the configuration holds a `capabilities.resources` object, one with members included, with `params` omitted or an object without a `cursor` member and an integer or string request id echoed back; once declared, a `params` of `null`, an array, a string, a number or a boolean answers `-32602 Invalid params: expected an object` and a `cursor` member, a `null` one included, answers `-32602`; without that object they answer `-32601`, whatever the `params`, and log a refusal instead of an unknown method, for a missing, `null`, boolean, number, string or array `resources`, for a missing, `null`, string, number or array `capabilities`, and for a `resources` object at the top level, under `capabilities.tools` or under `serverInfo.capabilities`; a missing, empty, multi-document or non-object configuration, and a jq failure or an output other than `true` or `false` on the capability check, answer `-32603` naming the file; the configuration is read on every request; `resources/read`, `resources/subscribe` and `prompts/list` stay `-32601`; and `initialize` still echoes the declared capabilities |
| `tests/before_tool_hook.bats` | Pins `mcp_before_tool_call`: run before every dispatched tool in the tool's own shell with errexit off and stdin `/dev/null`, its output discarded when it returns 0 and what it sets — variables, working directory, functions, traps, environment — passed on to the tool while its shell options are put back, a variable it assigns changing neither the tool function that runs, its arguments nor how the call is reported, a function or `PATH` change reaching the tool but not the SDK's own steps, an `isError` result carrying its output and no tool run when it fails, the call ended when the errexit or nounset it turned on stops it, a `return N` under errexit with no `ERR` trap of its own answered as a refusal, a status above 128 answered without claiming a signal, the server's errtrace and `ERR` trap reaching the tool, and with errtrace on an `ERR` trap of its own reaching the tool, not run for an undeclared tool, rejected arguments or a `PATH` executable, run again for a nested dispatch, stopped by a cancellation, and leaving a tool's background child in the call's process group, where the end of the call, a cancellation, a server shutdown and the lifeline sentinel after a SIGKILL of the server each kill it |
| `tests/call_tmpdir.bats` | Pins `MCP_CALL_TMPDIR`: one empty, owner-only directory per call, shared with the hook and the tool's children, its own for a nested dispatch, removed on return, on failure, on a cancellation that SIGKILLs the group and on shutdown, readable by the cancel hook, and an uncreatable directory answering `isError` without running the tool and leaving no dispatch signal trap behind; the dispatch signal handler writing the in-flight record once a wrapper has started, removing a relative root against the working directory, and leaving a failed `mktemp`'s error text alone; also a tool's own EXIT trap, which runs on return and on the SIGTERM step but not after SIGKILL |
| `tests/startup_stdout.bats` | Pins that only responses reach the stream once the core is sourced: a server's write to fd 1 between `source` and `run_mcp_server` lands on stderr, a second source keeps responses on the real stdout, and a tool's write to `_MCP_PROTOCOL_FD` fails |
| `tests/tools_call_params.bats` | Pins that a `tools/call` whose `params` is not an object, `null` and `false` included, answers `-32602 Invalid params` without ending the server under `set -o posix` and with nothing written to stderr; that a non-string or absent `name` answers `-32602` without dispatching; that a request with a non-string or absent `method` answers `-32600` while a notification with a numeric `method` is logged as dropped and gets no response; and that a tool name ending in a newline or holding a NUL answers `-32602` naming it JSON-encoded without running the tool, a `method` doing either answers `-32601` naming it JSON-encoded, and a `jsonrpc` of the number `2.0` or of `"2.0\n"` answers `-32600` |
| `tests/tool_output.bats` | Pins the separation of a tool's stdout and stderr under direct `process_request` and under `run_mcp_server`: a successful tool's result carries stdout only and non-empty stderr is logged at `WARN` as `Tool <name> wrote to stderr: <stderr text>`, a failing tool's result carries stdout followed by stderr and logs no `WARN` line, a tool's `EXIT` trap follows the same rule on success and failure, and a successful before-tool hook's stderr stays out of the result and the log |
| `tests/error_response.bats` | Pins the error envelope builder, including its optional `data` argument |
| `tests/large_payloads.bats` | Pins that data past the OS argument limit is answered: a tool's output on the success, failure and before-tool-hook paths and in multibyte text straddling a read boundary, `arguments` the schema accepts or rejects, a tools list and a tool schema, and a server configuration, each over 1 MB, plus `create_response` and `create_error_response` building 1.1 MB exactly and exiting 5 with nothing on stdout for a result, or a non-empty data, that is not one JSON document, and `validate_tool_arguments` refusing arguments that hold two JSON documents as not evaluable |
| `tests/read_json_file.bats` | Pins `read_json_file`: one JSON object per file, and the `-32603` each handler answers with when its configuration file is missing, empty, multi-document, unparseable, or holds a document that is not a JSON object |
| `tests/extra_log_file.bats` | Pins the logging surface (`log`, `_configure_extra_log_file`), including that a failed log-file write leaves the server answering with a stderr note, and that newlines and carriage returns in a logged message are escaped |
| `tests/cancellation.bats` | Pins cancellation: the in-flight kill, the absent response, ignored cancellations, the cancel hook, tool stdin, and the EOF drain |
| `tests/lifecycle.bats` | Pins server teardown: group and pid signals, an idle server ended by SIGHUP to its pid without another stdin line, the SIGKILL sentinel, and that no tool process outlives the server; a teardown given a tombstone in-flight record releasing the call's files without running the cancel hook, and one given a record naming a path outside a call root removing nothing and handing the cancel hook no `MCP_CALL_TMPDIR`; that `TERM`, `HUP`, `INT` or `PIPE` landing between call-root creation and the wrapper spawn removes the root, including for a replayed deferred call and during the `mktemp` that creates it, where the signal is held until `mktemp` returns; and that the harness's process count leaves out a server another test started |
| `tests/client_harness.bats` | Pins the FIFO client harness: start a server, send one line, wait for a response, assert silence and fail on an answered id, tear down; that a start fails when the server exits during startup or writes to the protocol stream before the readiness ping's answer, leaves the capture file empty otherwise, that `mcp_send` to a dead server fails with status 1 and its pid, and that `mcp_assert_tool_result` and `mcp_assert_tool_result_file` accept one response with a result and no error key and refuse an error key, even a null one, and a response whose first of several documents is wrong |
| `tests/fixtures/` | The fixture server (`cancellation_server.sh`) with its config and tools list for the cancellation and lifecycle suites, and `argument_validation_tools_list.json` loaded by `tests/mcp_argument_validation.bats` |
| `tests/test_helper/common_setup.bash` | `REPO_ROOT` resolution; loads bats-support and bats-assert; `mcp_test_env <config-file> <tools-list-file>` exports the `MCP_*` environment a suite's `setup()` hands the SDK and unsets `MCP_EXTRA_LOG_FILE` and `MCP_LOG_STDERR`; `put_stub_on_path <name> <body>` writes a `#!/bin/sh` stub into the per-test directory `stub_bin_dir` prints and puts that directory at the front of `PATH` when it is not on `PATH` yet, leaving it where it is otherwise |
| `tests/test_helper/mcp_client.bash` | The client harness: the server's FIFO stdin, its capture files (the stdout file emptied after the start's own readiness `ping`, whose response must be the only startup output), and the per-start instance marker a suite scopes a process count with; `mcp_send` fails when the server no longer reads its stdin; the polling waits (file, process exit, log line, a server's process count, a call-root count), which count polls of 0.1s from a whole-second limit and fail naming what they waited for, and the counters behind them; the request builders (`mcp_tools_call_request`, `mcp_ping_request`); the tools/call result assertions (`mcp_assert_tool_result`, exact or prefix text, and `mcp_assert_tool_result_file` for text past the argument limit) and `mcp_assert_response_order` |
| `tests/test_helper/write_server.bash` | The server-script writer suites build throwaway servers with: preamble, `MCP_*` exports, the `source` line and `run_mcp_server`, body from stdin; also `write_fixture_files`, which writes the `config.json` and `tools.json` those exports name; `tests/fixtures/cancellation_server.sh` stays a static fixture |
| `.github/scripts/setup-bats.sh` | Installs BATS into `.bats/` for local runs and every CI job that runs BATS |
| `.github/workflows/ci.yml` | CI: a runner-native ShellCheck job over `lib`, `tests`, `scripts`, `.github/scripts`, and a container matrix of Debian, Alpine and one Alpine-on-`bash:<ver>` leg for each of Bash 5.1 and 5.3, no leg setting `continue-on-error` so a failing leg fails the workflow, running BATS through the script with a per-test timeout, images built with a GHCR cache, all three of those clauses applying to the `test` matrix only; and the `old-bash-preflight` job, which calls `docker run` directly (§Pre-flight guards) |
| `docker/` | The per-distro test images, one Dockerfile each; the base image and jq version are build args, and the Alpine Dockerfile serves the `bash:<ver>` legs by installing Bash only when its base has none |
| `scripts/test-linux.sh` | Runs the BATS suite in the distro and `bash-<major>.<minor>` containers and ShellCheck in the `koalaman/shellcheck-alpine` image, locally; a `bash-*` leg refuses to run when its image's Bash is not the named version, and every run passes `BATS_TEST_TIMEOUT`; the CI `test` matrix calls it with `--no-build` |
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

Setup and run commands live in `README.md` §Testing. On top of them, two conventions apply. Every change to `lib/mcpserver_core.sh` extends its suite in the same commit, and `tests/` is the only place the validator's diagnostic precedence (missing > unknown > type > pattern > range > items > enum > oneOf) is pinned. Suites locate the repository through `tests/test_helper/common_setup.bash`, which walks up to the directory containing `.bats/`, so they work from any invocation directory but fail confusingly when `setup-bats.sh` has never run.

## Releasing

1. Land the change on `main` with tests.
2. Update `CHANGELOG.md`.
3. Tag `vX.Y.Z` per §Compatibility contract and publish a GitHub release — consumers' Renovate configs watch `github-releases`.
