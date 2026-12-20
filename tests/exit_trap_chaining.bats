#!/usr/bin/env bats
# bats file_tags=mcp-core,exit-trap-chaining
# Pins what run_mcp_server does with the EXIT handler a server script installed
# before it called in. The direct shape chains that handler into the server's
# own teardown instead of dropping it, on a clean exit and on a trapped signal
# alike: the handler runs once, whole, with /dev/null as its stdin; neither its
# stdout nor its failure reaches the JSON-RPC stream or the server's exit
# status; a handler that overruns the grace is killed and logged; a signal it
# raises still ends the server by that signal; and a posix-mode server with no
# handler shuts down cleanly. The wrapped shape, the call isolated in a
# subshell, runs the handler once, from the wrapping shell's own exit.
bats_require_minimum_version 1.11.0

load "${BATS_TEST_DIRNAME}/test_helper/common_setup"
load "${BATS_TEST_DIRNAME}/test_helper/mcp_client"
load "${BATS_TEST_DIRNAME}/test_helper/write_server"

CORE_SH="${REPO_ROOT}/lib/mcpserver_core.sh"

setup() {
    # Only the case that drives a request reads these, but every server script
    # this suite writes points at the same pair.
    write_fixture_files '{"tools": []}'
    mcp_test_env "${BATS_TEST_TMPDIR}/config.json" "${BATS_TEST_TMPDIR}/tools.json"
    # The log exists and is empty, so the case that asserts a line is absent
    # fails on a missing line, not on a missing file.
    : > "${MCP_LOG_FILE}"
}

teardown() {
    mcp_stop_server
    unset REAL_SLEEP GRACE_ITERATIONS
}

@test "a handler chained into a SIGTERM teardown runs with /dev/null as its stdin, not the client's stream" {
    local marker_file="${BATS_TEST_TMPDIR}/read-status"

    # The handler reads once with a 2s timeout. On the client's held-open FIFO
    # that read blocks to the timeout (status > 128); on /dev/null it sees EOF at
    # once (status 1). The marker records which stdin the handler was given.
    write_server "${BATS_TEST_TMPDIR}/server.sh" <<BODY
trap 'IFS= read -r -t 2 _; printf "%s" "\$?" > "${marker_file}"' EXIT
BODY

    mcp_start_server "${BATS_TEST_TMPDIR}/server.sh"
    kill -TERM "${MCP_SERVER_PID}"

    run mcp_wait_for_exit "${MCP_SERVER_PID}" 10
    assert_success
    local status=0
    wait "${MCP_SERVER_PID}" || status=$?

    # The shell still died by the signal it was sent, not with a status the
    # handler's last command could have set.
    assert_equal "${status}" 143
    assert [ -e "${marker_file}" ]
    assert_equal "$(<"${marker_file}")" "1"
}

@test "both commands of a compound EXIT handler run, each exactly once" {
    local first_marker="${BATS_TEST_TMPDIR}/first-marker"
    local second_marker="${BATS_TEST_TMPDIR}/second-marker"

    write_server "${BATS_TEST_TMPDIR}/server.sh" <<BODY
first_fn() { printf 'first\n' >> "${first_marker}"; }
second_fn() { printf 'second\n' >> "${second_marker}"; }
trap 'first_fn; second_fn' EXIT
BODY

    run bash "${BATS_TEST_TMPDIR}/server.sh" < /dev/null

    assert_success
    # One line each, from a teardown that runs the captured handler once and the
    # second pass a shell makes over its EXIT trap not at all.
    run grep -c '' "${first_marker}"
    assert_output "1"
    run grep -c '' "${second_marker}"
    assert_output "1"
}

@test "an EXIT handler's stdout goes to stderr, not the protocol stream" {
    local marker_file="${BATS_TEST_TMPDIR}/handler-marker"

    write_server "${BATS_TEST_TMPDIR}/server.sh" <<BODY
handler() {
    printf 'handler stdout\n'
    printf 'ran\n' > "${marker_file}"
}
trap 'handler' EXIT
BODY

    run --separate-stderr bash "${BATS_TEST_TMPDIR}/server.sh" \
        <<< '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'

    assert_success
    local server_stdout="${output}"
    local server_stderr="${stderr}"
    # The handler ran, and stdout holds the one response and no stray byte of it.
    assert [ -e "${marker_file}" ]
    assert_equal "${#lines[@]}" 1
    run jq -e '.id == 1 and has("result")' <<< "${server_stdout}"
    assert_success
    run printf '%s' "${server_stderr}"
    assert_output --partial 'handler stdout'
}

@test "an EXIT handler that fails is logged and leaves the server's exit status 0" {
    # The marker is what makes this case fail on a library that never runs the
    # handler: `false` alone leaves nothing to observe.
    local marker_file="${BATS_TEST_TMPDIR}/failing-handler-ran"
    write_server "${BATS_TEST_TMPDIR}/server.sh" <<BODY
trap 'touch "${marker_file}"; false' EXIT
BODY

    run bash "${BATS_TEST_TMPDIR}/server.sh" < /dev/null

    assert_success
    assert [ -e "${marker_file}" ]
    run grep -c 'Chained caller EXIT trap failed with status 1$' "${MCP_LOG_FILE}"
    assert_output "1"
}

@test "a posix-mode server with no caller trap shuts down cleanly" {
    # Under `set -o posix` an unset EXIT trap is reported as `trap -- - EXIT`,
    # whose `-` is not a handler: run as one, it would be `eval "-"`.
    write_server "${BATS_TEST_TMPDIR}/server.sh" <<BODY
set -o posix
BODY

    run bash "${BATS_TEST_TMPDIR}/server.sh" < /dev/null

    assert_success
    refute_output --partial 'command not found'
    run grep -q 'Chained caller EXIT trap failed' "${MCP_LOG_FILE}"
    assert_failure 1
}

@test "a signal a chained handler raises mid-pass still ends the server by that signal" {
    # The handler sends TERM to the server's own pid while the teardown pass
    # runs, so the signal is recorded during the pass and re-raised at its end.
    # `$$` stays the server's pid inside the handler's subshell.
    write_server "${BATS_TEST_TMPDIR}/server.sh" <<'BODY'
trap 'kill -TERM $$' EXIT
BODY

    run bash "${BATS_TEST_TMPDIR}/server.sh" < /dev/null

    assert_equal "${status}" 143
}

@test "a chained handler that overruns the grace is killed and logged" {
    local marker_file="${BATS_TEST_TMPDIR}/late-marker"
    local real_sleep grace_iterations client_path
    real_sleep="$(type -P sleep)"
    grace_iterations="${BATS_TEST_TMPDIR}/grace.iterations"
    : > "${grace_iterations}"
    export REAL_SLEEP="${real_sleep}" GRACE_ITERATIONS="${grace_iterations}"

    # Count the grace loop's `sleep 0.1` polls through a server-PATH stub; the
    # handler's `sleep 10` and the test's own sleeps reach the real sleep.
    client_path="${PATH}"
    # shellcheck disable=SC2016 # the stub is run by /bin/sh, so its "$1" and "$@" stay literal here.
    put_stub_on_path sleep 'if [ "$#" -ne 1 ] || [ "$1" != 0.1 ]; then
    exec "${REAL_SLEEP}" "$@"
fi
echo run >> "${GRACE_ITERATIONS}"
exec "${REAL_SLEEP}" "$@"'

    write_server "${BATS_TEST_TMPDIR}/server.sh" <<BODY
trap 'sleep 10; touch "${marker_file}"' EXIT
BODY

    run bash "${BATS_TEST_TMPDIR}/server.sh" < /dev/null
    export PATH="${client_path}"

    assert_success
    # The handler is killed at the grace, so the marker its sleep guards is
    # never written, the overrun is logged, and the grace ran all 20 polls.
    assert [ ! -e "${marker_file}" ]
    run grep -q 'did not finish within' "${MCP_LOG_FILE}"
    assert_success
    run grep -c '' "${grace_iterations}"
    assert_output "20"
}

@test "a subshell-wrapped call runs the caller's EXIT handler exactly once" {
    local marker_file="${BATS_TEST_TMPDIR}/wrapped-marker"

    # The wrapped shape docs/server-contract.md prescribes: the handler is
    # installed in this shell, and the call is isolated in a subshell. The
    # subshell does not capture the handler, so it runs once, from the
    # wrapping shell's own exit. The script is built by hand because
    # write_server ends it with a bare run_mcp_server and puts its body after
    # `source`, so it can neither wrap the call nor place the trap before it.
    cat > "${BATS_TEST_TMPDIR}/server.sh" <<SERVER
#!/usr/bin/env bash
set -euo pipefail
export MCP_CONFIG_FILE="${BATS_TEST_TMPDIR}/config.json"
export MCP_TOOLS_LIST_FILE="${BATS_TEST_TMPDIR}/tools.json"
export MCP_LOG_FILE="${BATS_TEST_TMPDIR}/server.log"
trap 'printf "handled\n" >> "${marker_file}"' EXIT
source "${CORE_SH}"
( run_mcp_server )
SERVER

    run bash "${BATS_TEST_TMPDIR}/server.sh" < /dev/null

    assert_success
    run grep -c '' "${marker_file}"
    assert_output "1"
}
