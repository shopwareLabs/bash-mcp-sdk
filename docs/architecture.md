# Architecture

This document owns the cross-function runtime design of `lib/mcpserver_core.sh`. It covers the path of one request, the containment of a tool call, cancellation, shutdown, and the partial-line handoff.

`docs/server-contract.md` owns the consumer contract: writing a tool function, the cancel hook's contract and the `inputSchema` keywords. `README.md` owns the environment-variable table, install and vendoring. The compatibility contract and the stdout discipline live in `AGENTS.md`. This document points at `AGENTS.md` §Compatibility contract and `AGENTS.md` §Stdout discipline rather than restating either.

## Request lifecycle

`run_mcp_server` owns the client's stdin. Each iteration reads one line, runs `process_request` in a command substitution, and prints a non-empty result. That substitution is a subshell, so no variable a dispatch sets reaches the loop. State that has to cross the boundary travels through files.

`process_request` closes its inherited lifeline descriptor first (§The lifeline). The gates then run in a fixed order, ahead of any dispatch.

| Gate | What it tests | Answer when it fails |
|---|---|---|
| Parse | `jq -cs 'length'` over the line, which must be `1` | `-32700 Parse error`, null id |
| Object | the document's `type` is `object` | `-32600 Invalid Request`, null id |
| Version | `.jsonrpc` is the JSON string `"2.0"` | `-32600`, reflecting a valid id and null otherwise |
| Id type | the id is a JSON string or an integer | `-32600`, null id |
| Method | `.method` is a JSON string | `-32600 Invalid Request: method must be a string`, reflecting the id |

The parse gate refuses two different lines. A line jq cannot read fails the substitution. A line holding more than one document yields a count other than `1`. Each answers `-32700` with its own message.

`process_request` reads the id with `has("id")` and `tojson`, never with `//`. That operator maps an absent key and a present `null` to one output, which makes `"id": null` indistinguishable from a notification. `tojson` keeps the id's JSON type, so `7` stays an integer and `"7"` a string. An absent key leaves an empty string, which is the sentinel the notification gate reads.

The id-type gate accepts a JSON string, and a number that is whole in two readings. `floor` converts its input to an IEEE-754 double, and at or above 2^52 the double spacing reaches 1. A literal such as `4503599627370496.5` is therefore already whole as a double, and `floor` alone cannot see its fraction. `tojson` renders the number from the literal jq parsed, which still carries it.

`_mcp_validate_against_schema`, the validator behind `validate_tool_arguments` and `handle_tools_call`, holds the same test for a declared `integer`. One gap survives both copies: a rendering that keeps an exponent falls back to the double-based verdict, so `1.5e-400` reads as an integer.

The notification arm sits between the version gate and the id-type gate. An empty id means the key was absent, so the message is a notification and none of the arms emits a response. A notification whose method is not a string is logged and dropped, because the method gate answers requests only.

A `notifications/cancelled` that arrives here matches no call, because nothing is in flight between requests. `process_request` logs it and drops it. The cancellation that reaches a running call is read elsewhere (§Cancellation).

The method gate runs after the id-type gate, so the id it echoes is always valid. `process_request` reads `params` with `has("params")`, so only an absent `params` defaults to `{}`. A string method then routes: `initialize`, `tools/list` and `tools/call` go to their handlers, and `resources/list` and `resources/templates/list` go to theirs.

Both discovery handlers read `MCP_CONFIG_FILE` on each request. They check `params` only after the opt-in check passes. The rules are in `docs/server-contract.md` §Empty resources discovery.

`ping` answers an empty result object. Any other method answers `-32601`.

## Tool containment

`handle_tools_call` gates its `params` to an object before it reads `.name` and `.arguments`, so neither extraction can fail on a non-object. A `name` that is absent or not a string answers `-32602 Invalid params: name must be a string` before the name is printed. `jq -r` prints `null`, `false` and `true` as words the identifier pattern accepts. A tool name that does not match `^[a-zA-Z_][a-zA-Z0-9_]*$` answers `-32602`.

`.arguments` is read with `has("arguments")`, so a present `null` or `false` reaches the validator instead of defaulting to `{}`.

`_mcp_tool_schema` then looks the name up in the tools list with `.tools[]?`. It reads the list once and returns the entry's schema. The validator checks the arguments against that schema. The declaration check and the validation therefore never disagree about what the list holds.

| Lookup outcome | Answer |
|---|---|
| No entry names the tool | `-32601` |
| The list cannot be read, or `select` errors on an element it cannot index, such as a number | `isError` result |
| More than one entry names the tool | `isError` result |
| The one entry has no `inputSchema`, or a `null` one | `isError` result |
| One entry with a schema | continue |

A declared name with no `tool_<name>` function answers `-32601`. The test is `declare -F`, which matches shell functions only. An executable on `PATH` or an alias of that name therefore never answers for a tool.

`_mcp_validate_against_schema` then checks the arguments against the schema the lookup returned. It refuses a schema that uses a keyword it does not enforce, or one whose keywords have the wrong type. That refusal is an `isError` result naming the offending paths. `check` runs only on a schema that passed both, so a `//` default there meets an absent keyword and never a wrong-typed one.

The tool then runs in the background under `set -m`, which gives the job its own process group. `handle_tools_call` saves the shell's `monitor` setting and restores it after the spawn. The job is a wrapper subshell rather than the tool itself. That lets a second process sit in the tool's group and outlive the tool without outliving the group.

The wrapper redirects stdout to the call's output file, stderr to its stderr file, and takes its stdin from `/dev/null`. An inherited stdin would be the client's JSON-RPC stream, and a tool reading it would consume protocol bytes. The wrapper inherits no lifeline descriptor either, because `process_request` closed the dispatch subshell's copy on the way in. Both the wrapper and the sentinel open the lifeline FIFO by path, read-only.

Before the spawn, `handle_tools_call` creates the call root with `mktemp -d` under `TMPDIR`, named `mcp-call.*`. `mktemp -d` creates it exclusively and with mode 700. No other user can place anything at a name inside it, and every file of the call is written there with a plain `>`. A relative `TMPDIR` produces a relative root, which is made absolute so that a hook that changes directory still reaches it.

| Path in the root | Holds | Written by |
|---|---|---|
| `output` | The wrapper's stdout | The wrapper's redirection |
| `stderr` | The wrapper's stderr | The wrapper's redirection |
| `sentinel` | The lifeline sentinel's pid, on the server loop only | The wrapper |
| `tmp` | `MCP_CALL_TMPDIR`, created with `mkdir -m 700` | `handle_tools_call` |
| `hook-output` | `mcp_before_tool_call`'s stdout and stderr; left in the root, which the answer for a hook that ended the call without returning reads it out of, and removed with the root | `_mcp_run_tool` |
| `hook-running` | Nothing; present from before the hook runs until the root is removed | `_mcp_run_tool` |
| `hook-returned` | Nothing; present once the hook has returned, whatever its status | `_mcp_run_tool` |
| `hook-refused` | Nothing; present once the hook has returned non-zero | `_mcp_run_tool` |

A root that cannot be created, or a `tmp` that cannot, fails the call. The error is logged, whatever was created is removed, an `isError` result answers, and nothing is spawned. Each status is checked, so a failed `mktemp -d` never leaves a path relative to the working directory.

Inside the wrapper, `_reset_tool_dispatch_state` runs first. The wrapper then exports `MCP_CALL_TMPDIR` and calls `_mcp_run_tool`.

When `declare -F` finds `mcp_before_tool_call`, `_mcp_run_tool` saves the shell options from `set +o` and `shopt -p`. It records `monitor` as off by `set +o`. It also saves the `ERR` trap then in force.

`_mcp_run_tool` creates `hook-running` and installs its own `ERR` trap. That trap turns errexit off when it fires in the `_mcp_run_tool` frame. It then runs the hook in a brace group redirected to `hook-output`. A brace group does not fork, so the hook's assignments, functions, working directory and `EXIT` trap stay in the wrapper's shell for the tool.

The hook is called as a plain statement, not as an `if` condition, because Bash ignores errexit in every function called from a condition. An errexit the hook turns on therefore stops it, and the wrapper ends before `hook-returned` is written.

A hook that returns non-zero with errexit on would end the wrapper the same way at the call site. The SDK's `ERR` trap fires there first and turns errexit off, so the status reaches the refusal branch. That holds unless the hook replaced the trap with an `ERR` trap of its own (`docs/server-contract.md` §Running a step before every tool).

The `FUNCNAME` check confines that to the call site. With errtrace on in the server script, the trap is inherited by the hook. Turning errexit off there would undo the hook's own errexit.

Once the hook returns, the saved options are restored in sequence. The order is the `shopt` snapshot, then the `set` snapshot, then the `shopt` snapshot again without its `extdebug` line. The first pass's `extdebug` line turns errtrace and functrace off (`shopt -u extdebug`) or on (`shopt -s extdebug`). The `set` snapshot puts them back.

The `set` snapshot's `set -o posix` or `set +o posix` line also rewrites shopt options such as `expand_aliases`. The last pass puts those back without touching errtrace or functrace. If the `ERR` trap is still the SDK's, the trap saved before the hook is put back, else cleared when there was none. An `ERR` trap the hook installed stays in the wrapper's shell, and with errtrace on the tool inherits it.

`hook-returned` is then written, whatever the status. None of the steps that follow the hook reaches for an external command. The restore runs `builtin set`, `builtin shopt`, `builtin trap` and `builtin :`. The final pass runs `builtin :` in place of the `extdebug` line, and every marker is a bare redirection.

A hook that rewrites `PATH` cannot strand a marker. The tool therefore runs with errexit off even after a hook that turned it on.

A non-zero hook status creates `hook-refused` and prints the capture to stdout, which is the call's output file. That status also becomes the wrapper's exit status. A zero status leaves the capture unread and runs the tool; the capture stays in the root either way and goes with the root. No hook means no marker at all.

`handle_tools_call` reads the markers when it collects a call that was not cancelled.

| Root holds | Wrapper status | Answer | Log |
|---|---|---|---|
| `hook-running` without `hook-returned` | 128 or below | `isError` naming the hook as having ended the call, followed by the captured output when there is any | `ERROR` naming the hook and the status |
| `hook-running` without `hook-returned` | above 128 | `isError` naming the status and the signal it may stand for, since a signal death and an exit with status 128+N look the same, followed by the captured output when there is any | `ERROR` naming the hook, the status and the signal |
| `hook-refused` | non-zero | `isError` with the hook's output, as for a failing tool | `before-tool hook refused tool <name> (status N)` |
| otherwise | non-zero | `isError` with the tool's stdout followed by its stderr, a newline between them when both are non-empty | `Tool <name> failed with exit code N` |
| otherwise | 0 | the tool's stdout | `WARN` naming the tool when its stderr is non-empty (`Tool <name> wrote to stderr: <stderr text>`), else none |

A `hook-running` with no `hook-returned` means the hook never returned. It called `exit`, its own errexit or nounset stopped it, or a signal killed the wrapper. Whatever status the hook exited with is discarded.

The process group is the containment boundary.

| Member | Enters the group | Leaves it |
|---|---|---|
| The wrapper subshell | `set -m` makes it the leader, and its pid is the group id | Exits when the tool function returns, or when the hook returns non-zero, calls `exit`, or is stopped by its own errexit or nounset |
| The before-tool hook | Runs inside the wrapper, before the tool | Returns before the tool runs; a non-zero return, an `exit`, or a stop by its own errexit or nounset ends the wrapper |
| The tool function | Runs inside the wrapper | Exits with the wrapper |
| The lifeline sentinel | The wrapper starts it before the tool | Waits on the lifeline, so it outlives the tool; the group SIGKILL reaps it |
| Anything the tool started and did not wait for | Inherits the group | The group SIGKILL reaps it |

`_kill_tool_group` runs after the wrapper is reaped and clears whatever is left. It signals only a group that still holds a live member, because an emptied group id can already belong to something else.

Once a call is dispatched, its root is removed at these sites, each after the group has exited or been killed. `handle_tools_call` removes it once the wait has returned, for a call that was not cancelled. `_teardown_tool_call` removes it after its `_kill_tool_group`, which covers the cancelled call. `_server_teardown` removes the directory of the in-flight record's output path (§Shutdown).

On a call dispatched under `run_mcp_server`, a signal that lands before a wrapper exists removes the root. That removal happens in the dispatch shell's `_mcp_dispatch_signal` handler. The handler never removes a root once a wrapper has started (§The in-flight record).

A call whose root or `tmp` cannot be created is never dispatched, and that path removes only the root it created. A server killed with `SIGKILL` reaches none of these sites.

Every site removes the root through `_mcp_remove_call_root`, which returns at once for a path that is already gone. Before it touches anything it refuses a path that is not absolute or whose basename is not `mcp-call.*`. It logs that refusal at `WARN`. `_server_teardown` also requires the output path it derives the root from to end in `output`.

It runs `rm -rf` first. When the root survives, `find` without `-L` restores read, write and search permission on each directory that lacks one. The `-exec … \;` runs per directory, so each directory is fixed before `find` reads it. `rm -rf` then runs again.

`-type d` matches no symlink, so the target of a symlink in the root keeps its mode. A root that still survives is logged at `WARN` with the captured errors, and the function returns 0. A removal failure does not change the call's outcome: a call that gets a response still gets it, and a cancelled call still gets none. Under `set -o posix` a failing command in the dispatch would otherwise end the server.

`_reset_tool_dispatch_state` runs inside the wrapper, ahead of the hook and the tool. It turns `monitor` off. The wrapper inherits the flag from the `set -m` in `handle_tools_call`. The restore after the hook would otherwise turn job control on.

That puts each external command the tool runs in a process group of its own. It also clears `_MCP_IN_SERVER_LOOP` and unsets the three file variables. A tool is free to call `process_request` or `handle_tools_call` for a nested dispatch of its own.

Without that reset, the nested dispatch would poll the tool's `/dev/null` stdin. It would read the instant EOF as a client closing the stream and set the shutdown flag. That stops the server as soon as the outer call returns. Only the wrapper subshell's copies change, so the outer call keeps its own state and its own in-flight record.

## The lifeline

No trap can cover a server killed with `SIGKILL`, or a shell that died with its dispatch in flight. The containment for that case is a file descriptor rather than a handler. `run_mcp_server` creates a FIFO in a temporary directory and opens it read-write. It never writes to it, and the read-write open never blocks.

Every dispatch subshell closes its inherited copy before a wrapper starts, so the main server shell is the only writer. `_lifeline_sentinel` blocks on a read of that FIFO. The read returns EOF exactly when the last server process holding the descriptor is gone. The sentinel then SIGKILLs the tool's process group.

Nothing is ever expected to arrive on that read. A byte would end the wait early and kill the group while the server is still alive. The only writer in this design never writes.

The wrapper opens its own reader before it starts the tool. A read-only open of a FIFO blocks until a writer exists. A wrapper that reaches the lifeline after the server is already gone therefore blocks there instead of starting its tool. No tool runs orphaned.

The sentinel takes its group id from a `ps` listing rather than from `$$`. Every subshell inherits the main shell's `$$`, and the sentinel shares the group of the wrapper that started it. Neither `$$` nor its own pid names the group it has to kill. It scans a full `ps -A -o` listing for its own `BASHPID`, because BusyBox `ps` has no `-p` selection.

The sentinel ignores `TERM`, `INT` and `HUP`. A cancellation TERMs the tool's whole group. A sentinel that died there would leave a TERM-immune tool group with nothing to kill it once the server itself is gone. The group SIGKILL that ends a cancellation reaps the sentinel with everything else.

## The in-flight record

The main shell cannot see into the command substitution a dispatch runs in. A signal trap therefore finds a running call through a file rather than a variable. `handle_tools_call` writes one line of space-separated fields, `<pgid> <tool_name> <output_file>`. The output file's path exists nowhere else once the dispatch is gone.

Between the call root being created and the record being written, a signal to the dispatch shell would end it with the root left behind. When `_MCP_INFLIGHT_FILE` is non-empty, `handle_tools_call` installs the private `_mcp_dispatch_signal` handler before creating the root. The handler covers `INT`, `TERM`, `HUP` and `PIPE`. That gate covers a call a deferred replay dispatches as well as one the read loop dispatches.

The handler disables errexit and ignores further signals so cleanup completes. It distinguishes whether a wrapper has started by checking the local `pid`. It also compares `$!` with a snapshot taken before the spawn, which covers the gap between the `&` and `pid=$!`. The comparison assumes nothing else starts a background job in the dispatch shell during setup.

With no wrapper, it normalizes a relative root against `$PWD`. It removes the root with `_mcp_remove_call_root` and exits 0. With a wrapper, it writes the complete record with the wrapper's pid and exits 0. It leaves the root for `_server_teardown`.

While the call's `mktemp -d` runs, its command substitution ignores the four signals when the handler is installed. A signal there lets `mktemp` return the root path. The handler then removes it after the assignment.

After the normal record write or a root-creation or `MCP_CALL_TMPDIR` failure return, `trap - INT TERM HUP PIPE` restores the dispatch shell's inherited dispositions. A later signal then takes the ordinary path. The handler therefore cannot see stale setup state during deferred replay. A caller driving `handle_tools_call` directly, and a nested dispatch, install no handler and record nothing at all.

`_kill_tool_group` rewrites the record as its tombstone, and writes it before it empties the group.

| Field | Running call | Tombstone |
|---|---|---|
| pgid | the wrapper's pid, which is the group id it leads | `-` |
| tool name | the call's tool | unchanged |
| output file | the file the call's stdout is collected in | unchanged |

A pgid that an emptied group once held can be handed to another process group. A teardown reading a numeric id there would TERM and KILL a group that has nothing to do with this call. The tombstone takes that id out of the record while keeping the tool name and the output path, which a truncation would lose.

`_server_teardown` reads the pgid field first. A `-` means signal nothing, run no cancel hook, poll no grace, and release only the call root the output path names. A numeric field means a call is still running.

The call root is not in the record. Every reader takes it as the directory of the output path, `${output_file%/*}`. It finds the sentinel pid file and `MCP_CALL_TMPDIR` in it as `sentinel` and `tmp`. That path is the only handle a shutdown teardown has on the call.

## Cancellation

`_await_tool_call` polls the client's stdin while the tool child runs, with a 0.05-second read timeout. It tests every complete line against one jq program. A match needs `jsonrpc` `2.0`, no `id` key, the method `notifications/cancelled`, and a `params.requestId` equal to the in-flight id. The ids are compared as JSON values, so `1` does not match `"1"`.

The `requestId` presence guard precedes the comparison. An absent `requestId` reads as `null`, and a null in-flight id would then equal it and cancel an unrelated call.

A match runs `_teardown_tool_call` and returns without a response for that id. Every other line is queued verbatim and replayed through `process_request` after the call is answered.

`_teardown_tool_call` runs the cancel hook first, then signals. It TERMs the group, polls for a live member, and SIGKILLs whatever is still there when the grace runs out. The grace is 2 seconds, and `_run_cancel_hook` gets its own 2 seconds before the hook is abandoned. A wedged hook followed by a TERM-immune group therefore holds a cancellation about four seconds.

`_tool_group_has_live_member` decides when the grace loop ends. It reads a full `ps -A -o pgid=,pid=` listing and filters it in bash. Neither `pgrep -g` nor a `ps` selection flag can serve: BusyBox ships both binaries without group selection, and its usage error exits 1. That is the same status that means "no members", so a selecting call cannot tell an emptied group from a probe that never ran.

The sentinel is left out of that count. It waits on the lifeline rather than on the tool and ignores TERM, so counting it would hold every cancellation open for the full grace. A tool that dies on the first TERM is reaped at once instead.

A `ps` that fails is unknown liveness, not an empty group. The unknown case degrades to `kill -0` on the whole group, which counts the sentinel and costs the full grace. Read as empty it would end the grace loop immediately and skip the SIGKILL, leaving a TERM-immune tool alive. The degraded path delays a kill rather than dropping one.

`_run_cancel_hook` returns at once when no shell function `tool_<name>_cancel` is defined. It tests with `declare -F`, so an executable of that name on `PATH` is never run as a hook. Otherwise it runs the hook in a background group of its own, with stdin `/dev/null` and its output discarded. Its third argument is the call root, which each caller derives from the call's output path and checks.

The function exports that root's `tmp` to the hook as `MCP_CALL_TMPDIR`. A caller whose output path names no call root passes an empty root. The hook then runs with the variable unset, so it never sees an empty value. The fourth argument is that output path.

A non-empty path with an empty root and a defined hook makes `_run_cancel_hook` log the refusal. The note says the hook runs with the variable unset. `_teardown_tool_call` also logs its own refusal for such a path whether or not a hook is defined. Both callers run it before the group is signalled and before the call root is removed.

A hook still alive after the grace is SIGKILLed by group, and the kill is logged. A hook that exits non-zero is logged too, and neither outcome fails the call.

No tombstone is written for the hook's group. The record names the call's group, which is still live at that point and has to stay named.

## Shutdown

`run_mcp_server` installs `EXIT`, `INT`, `TERM`, `HUP` and `PIPE` traps. The four signal traps replace any handler already in place, and run `_mcp_teardown_on_signal` with the signal's own name. `EXIT` runs `_server_teardown`, which chains in the handler the caller had installed there rather than dropping it.

That handler is captured in `run_mcp_server`, immediately before the traps are installed, and only where `BASHPID` equals `$$`. The direct call is the only shape that captures. A caller that isolates the call in a subshell keeps its handler in the parent. Chaining it from the subshell would run it in both shells.

The capture takes `trap -p EXIT` from a command substitution. A bash subshell inherits the parent's trap table, so `trap -p` reports the parent's handler until the subshell itself changes a trap. The handler does not run there.

The line comes back in re-input form, `trap -- '<handler>' EXIT`, so `eval "set -- ..."` recovers the handler as its third word. A shell that had installed no handler captures nothing. Under `set -o posix` an unset trap reports `trap -- - EXIT`, whose `-` is not a handler. That too stores nothing.

A bash that someday resets subshell traps the way POSIX describes would make the capture come back empty. That would be a handler missed, never one fired twice.

`_server_teardown` runs the stored handler after it has released the SDK's own files. It runs that handler before it re-raises a signal a trap recorded. That is the one point both routes into the function reach with the cleanup done and the shell still alive. The two routes are the end of the loop and a trap.

The pass is still marked in progress there. A signal landing inside the handler is therefore recorded rather than starting a second pass over the teardown. The handler runs in a background process group under the same grace a cancel hook gets. Bash defers a trapped signal until a foreground subshell finishes, so a handler that blocked would stall shutdown.

The teardown polls `_MCP_CANCEL_GRACE_SECONDS`, then kills the group and logs the overrun. The group keeps a handler's variable assignments out of the teardown shell. Errexit is off inside it, so the handler checks each step's status itself. Its stdout goes to stderr, which is off the JSON-RPC stream.

Its stdin is `/dev/null` rather than the client's stream, so a handler that read cannot consume protocol bytes. A handler that fails is logged and nothing else: a caller's broken cleanup cannot abort the pass or change the server's exit status. The stored handler is cleared after the one run. On a clean exit the loop's own teardown is that run, and the clearing keeps the `EXIT` trap's later pass from repeating it.

`_server_teardown` is idempotent, because every step is a no-op once its subject is gone. A `_MCP_TEARDOWN_RUNNING` flag keeps a second entry out while a pass is running. The flag is cleared on the way out, so a shell that runs a second server still tears that one down.

A pass stops the in-flight call, then releases files, then drops the lifeline. It removes the in-flight call's root, the in-flight record, the shutdown flag, and the partial-line file. It closes the lifeline descriptor and removes the lifeline directory; dropping the last writer is what releases a sentinel still waiting. Each variable is cleared with the file it names, so a second pass cannot remove a path the shell has since given to something else.

A signal that arrives mid-pass is recorded rather than re-raised. `_mcp_teardown_on_signal` stores it in `_MCP_PENDING_SIGNAL` and returns. Re-raising there would end the shell before the pass reached its SIGKILL and its file removals. The finishing pass restores the signal's default disposition and re-raises it against `BASHPID`, so the shell still dies by the signal.

That re-raise runs at the end of every pass, whether or not a signal trap drove it. A signal recorded during a teardown is the signal the shell then dies by. That holds for a teardown from the `EXIT` trap or from the end of the read loop.

Bash runs a trap only between foreground commands, and that sets the two signal shapes apart. A signal to the server's pid alone during a dispatch takes effect when that dispatch returns. The in-flight call finishes first, and the teardown then finds the tool already reaped.

A signal to the whole process group kills the dispatch subshell at once once the record is written. During call setup the dispatch shell runs `_mcp_dispatch_signal` instead. A signal that arrives while the call's `mktemp -d` runs is held until `mktemp` returns, because that command ignores the four signals. The command substitution returns, and the trap reaps a tool group that is still alive.

A server killed with `SIGKILL` runs no teardown, so its temporary files stay under `TMPDIR`. Those are the in-flight record (`mcp-inflight.*`), the lifeline directory (`mcp-lifeline.*`), a running call's root (`mcp-call.*`), the partial-line file (`mcp-partial.*`), and the shutdown flag (`mcp-shutdown.*`). The lifeline sentinel still kills the tool group; only the files are left behind.

## Partial-line handoff

A tool call can end while the client is halfway through writing the next line. `_await_tool_call` holds that fragment in a buffer and must not finish reading it. Completing the line there would hold back the response the call has already earned. The fragment leaves the dispatch through `_MCP_PARTIAL_FILE` instead, written with no trailing newline.

`run_mcp_server` reads that file after it has printed the dispatch's response, then truncates it. The file's content is the signal, not its existence. The next iteration joins the fragment to the front of the line it reads.

A fragment joins only a line whose read succeeded. A failed read leaves whatever it stored unterminated, so joining there would answer a line the client never finished writing. The EOF branch is the exception, and it tells the two cases apart by parsing the joined bytes.

The parse test is `jq empty`, not `jq -e '.'`. `jq -e` takes its exit status from the truthiness of its output. A fragment of `false` or `null` then read as a parse failure and was dropped.

`jq empty` exits zero on any input jq can read, including input that holds no document at all. A whitespace-only fragment therefore passes this gate and is answered `-32700`, which is the answer those same bytes get with a newline after them.

`_await_tool_call`'s EOF branch joins the buffer to the bytes the last read stored. A joined fragment that parses is the client's last request, written without a trailing newline that can now never arrive. It is handled like any other line. A fragment that does not parse is dropped, and only its length is logged, because the content is the client's.

The branch also sets `_MCP_EOF_DRAIN`. `handle_tools_call` then touches the shutdown flag, once the response and the deferred lines are written.

## Invariant index

| Invariant | Enforced by | Mechanism |
|---|---|---|
| One JSON-RPC line yields at most one response | `process_request` | §Request lifecycle |
| A notification never produces a response | `process_request` | §Request lifecycle |
| A request id is echoed back only when it is a string or an integer | `process_request` | §Request lifecycle |
| A `tools/call` reaches only a shell function the tools list declares | `handle_tools_call`, `_mcp_tool_schema` | §Tool containment |
| A tool function never reads the client's protocol stream | `handle_tools_call` | §Tool containment |
| A tool leaves nothing running once its call ends | `_kill_tool_group`, `_reset_tool_dispatch_state` | §Tool containment |
| A nested dispatch inside a tool cannot stop the server or overwrite the outer call's record | `_reset_tool_dispatch_state` | §Tool containment |
| A tool never runs without a call directory of its own | `handle_tools_call` | §Tool containment |
| A tool runs only after `mcp_before_tool_call`, when defined, returns 0 | `_mcp_run_tool` | §Tool containment |
| A call root is removed only after its call's group has exited or been killed, or when no wrapper ever started | `handle_tools_call`, `_teardown_tool_call`, `_server_teardown`, `_mcp_dispatch_signal` | §Tool containment |
| A tool group dies even when the server could run no trap | `_lifeline_sentinel` | §The lifeline |
| A process group is signalled only while it still holds a live member | `_kill_tool_group`, `_tool_group_has_live_member` | §The in-flight record |
| A cancelled call gets no response for its id | `_await_tool_call` | §Cancellation |
| A cancellation stops only the call whose id it names | `_await_tool_call` | §Cancellation |
| A wedged tool or cancel hook cannot wedge the server | `_mcp_term_group_with_grace`, `_mcp_reap_with_grace` | §Cancellation |
| A teardown pass runs alone and always finishes | `_server_teardown` | §Shutdown |
| A server that goes down on a trappable signal dies by that signal | `_mcp_teardown_on_signal` | §Shutdown |
| A line the client wrote in pieces is dispatched as the client wrote it | `_await_tool_call`, `run_mcp_server` | §Partial-line handoff |
