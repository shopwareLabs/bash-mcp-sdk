# Deliberate patterns

`lib/mcpserver_core.sh` and its tests hold several patterns that a style or dead-code sweep can mistake for duplication or waste. Each pattern is deliberate. This page records the non-fix decision, the reason it stands, and the surface that owns the behavior. Keep the code and tests as they are unless the named dependency or protocol condition changes.

## Code patterns kept as-is

| Pattern | Where | Reason it stays |
|---|---|---|
| `_configure_extra_log_file` has no in-repo caller outside `tests/extra_log_file.bats`. | `lib/mcpserver_core.sh` | The function stays callable from server scripts. Keep it and its parent-directory check. |
| The integer-whole-number jq test appears in two places. | `_mcp_validate_against_schema` (`type_ok`) and the request-id gate in `process_request` | `docs/architecture.md` §Request lifecycle records both copies. The validator copy sits inside a large jq program string, and extracting it carries refactor risk. Keep the copies in sync and keep the validator comment that explains why `floor` alone is not enough. |
| Tool names and request methods are JSON-encoded before matching. | `handle_tools_call` and `process_request`, using `if (explode \| any(. == 0)) or endswith("\n") then tojson else . end` | Command substitution strips a trailing newline and Bash drops a NUL, so a value such as `echo` from `"echo\n"` must not match. Both paths share the same encoding and must stay in sync. `tests/tools_call_params.bats` pins both paths. |
| `handle_initialize` and `handle_tools_list` read configuration fields with `//` defaults. | `lib/mcpserver_core.sh` | These fields come from server configuration, not client input. Keep `//` defaults here. The `has()` rule applies to request fields in `process_request` and `handle_tools_call`. |
| `_mcp_tool_text_result` reads the text through `--rawfile text /dev/stdin`. | `lib/mcpserver_core.sh` | `-Rs` splits a multibyte character at a read-chunk boundary below jq 1.8.2 (jq#3389). The supported jq floor remains 1.7, so keep the workaround. |
| `_mcp_empty_discovery` checks jq output fail-closed. | `lib/mcpserver_core.sh`, condition `jq_rc -ne 0 \|\| ( "$declared" != "true" && "$declared" != "false" )` | A failed jq or an output other than `true` or `false` answers `-32603`, never `-32601`. The jq stub in `tests/resource_discovery.bats` exits 0 printing `maybe` and pins this guard. Do not simplify it. |
| Both Dockerfiles parse the jq version more strictly than `_mcp_jq_meets_floor`. | `docker/debian.Dockerfile` and `docker/alpine.Dockerfile` | The image builds reject version suffixes that the runtime helper accepts. Each image gates its own build, where an unparseable version fails. The runtime helper decides whether a consumer's server may run. Do not merge the two checks. |

## Test patterns kept as-is

| Pattern | Where | Reason it stays |
|---|---|---|
| The large integer id assertion reads the raw stream. | `tests/cancellation.bats`, test "a request carrying a large integer id is dispatched and round-trips unchanged (guard: unchanged behavior)" | The test runs `grep -c -- '"id":9007199254740993' "${MCP_SERVER_OUT}"`. A jq comparison also accepts the rounded double, so only the raw stream proves the literal round-trips. Do not replace it with a parsed assertion. |
| The startup body sleeps for one second. | `tests/client_harness.bats`, test "mcp_start_server: returns only after the server has finished its startup" | The `sleep 1` is the startup work the test waits on. Keep it in the test body. Do not remove it or move it into the harness. |

## Sentinel tool functions

Several negative tests define a `tool_*` function only to prove the call never dispatches it. Marker assertions prove non-dispatch, so these functions are not dead code. Do not delete them as unused.

- `tests/before_tool_hook.bats`: `tool_x` in "process_request: a printf function the hook defines does not take over the SDK's output of a refusing hook", "a hook with errexit on that returns non-zero is answered as a refusal (guard: unchanged behavior)", "with errtrace on in the server script, a hook stopped by its errexit still ends the call", "a hook stopped by its errexit answers with what it printed before the failing command", "a hook stopped by its nounset ends the call, and the tool does not run (guard: unchanged behavior)", "a hook whose errexit stops it with a status above 128 is not reported as killed by a signal alone", "process_request: a hook that empties PATH and refuses is still answered as a refusal", "process_request: a hook that returns non-zero answers isError with its output and the tool does not run", "process_request: a hook that returns non-zero is logged as a refusal, not as a tool failure", "process_request: a hook that exits 0 answers isError and the tool does not run", "process_request: a hook that prints then exits non-zero answers isError with the message and its output", "process_request: a hook killed by a signal answers isError naming its status, the signal and its output, and the tool does not run", and "process_request: arguments that fail validation answer isError without running the hook"; `tool_undeclared` in "process_request: an undeclared tool answers -32601 without running the hook"; `tool_inner` in "process_request: variables the hook assigns do not change which tool runs, its arguments, or how the call is reported"; `tool_blocked` in "a cancellation stops a hook blocked in sleep, and the tool never runs".
- `tests/tool_declaration.bats`: `tool_x` in "process_request: a sourced tool function the list does not declare answers -32601 and does not run", "process_request: a declared entry with no inputSchema is an isError result and does not run", "process_request: a declared entry whose inputSchema is null is an isError result and does not run", "process_request: a tool declared twice is an isError result naming the duplicate and does not run", and "process_request: an object-valued tools map declares its entries, and their schema is enforced (guard: unchanged behavior)"; `tool_foo_cancel` in "process_request: a cancel hook is not callable as a tool when only its tool is declared".
- `tests/lifecycle.bats`: `tool_slow_cancel` in "a tombstone in-flight record releases the call's files without signalling".
- `tests/mcp_argument_validation.bats`: `tool_shape` in the schema-shape refusal cases through `_assert_shape_refused` and in "handle_tools_call: an unknown keyword beside a wrong-typed one answers the unenforced-keyword message"; `tool_short` in "handle_tools_call: a schema using an unenforced keyword returns an isError result, not a dispatch".
- `tests/tools_call_params.bats`: `tool_true` in `_assert_non_string_name_rejected` for the null, false, true, numeric and absent name tests; `tool_echo` in "process_request: a tool name with a trailing newline or a NUL answers -32602 with the name JSON-encoded and does not run the tool".

## Contract clauses pinned by closed issues

A style edit may shorten these sentences only if the named behavior clause survives. Each row names the clause to keep, the surface that owns it, and the test that pins it.

| Issue | Behavior clause to keep | Owning surface and section | Pinning test |
|---|---|---|---|
| #68 | A successful tool result carries stdout alone, and non-empty stderr is logged at `WARN` as `Tool <name> wrote to stderr: <stderr text>`. A failing tool result carries stdout before stderr. | `docs/server-contract.md` §Tool functions; mechanism in `docs/architecture.md` §Tool containment | `tests/tool_output.bats` |
| #31 | A signal that tears the server down during call setup removes the call root. A signal during the root's `mktemp -d` takes effect after it returns. | `docs/server-contract.md` §Per-call files; mechanism in `docs/architecture.md` §The in-flight record and §Shutdown | `tests/lifecycle.bats` |
| #59 | A tool's `trap … EXIT` runs when the tool returns, on the `SIGTERM` step of a cancellation, and on shutdown. It does not run after a `SIGKILL`. | `docs/server-contract.md` §Tool functions | `tests/call_tmpdir.bats` and `tests/tool_output.bats` |
| #36 | Stdout discipline: only the response path writes the JSON-RPC stream, sourcing moves fd 1 to stderr, and responses use `_MCP_PROTOCOL_FD`. | `AGENTS.md` §Stdout discipline; consumer statement in `docs/server-contract.md` §Tool functions | `tests/startup_stdout.bats` |
| #41 | `log` writes a newline or carriage return as `\n` or `\r`. A failed log write leaves the server running with a note on stderr. | `README.md` §API (`log` row); contract statement in `docs/server-contract.md` §Tool functions | `tests/extra_log_file.bats` |
| #35, #40 | Validator and schema enforcement rules: the enforced keyword set, the wrong-typed keyword refusal, nested enforcement and diagnostic precedence. | `docs/server-contract.md` §Tool functions; API entry in `README.md` §API (`validate_tool_arguments` row) | `tests/mcp_argument_validation.bats` |

## Resources and prompts rationale

The `README.md` §Not Supported resources and prompts note and the `docs/server-contract.md` §Why resources and prompts are not planned rationale stay until the open protocol-revision issue #16 is implemented. Do not delete either as duplicate prose. The `docs/server-contract.md` §Empty resources discovery behavior is the current exception and does not replace the rationale.
