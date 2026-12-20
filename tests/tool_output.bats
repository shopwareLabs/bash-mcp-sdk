#!/usr/bin/env bats
# bats file_tags=mcp-core,tool-output
# Pins the separation of a tool's stdout and stderr:
#   - a successful tool's result is its stdout alone, and a non-empty stderr
#     is logged at WARN as `Tool <name> wrote to stderr: <stderr text>`;
#   - a successful tool with empty stderr logs no WARN line;
#   - a failing tool's result is stdout followed by stderr, with a single
#     newline between them when both are non-empty; the test writes stderr
#     before stdout so a chronological merge cannot pass it;
#   - a failing tool that wrote only stderr or only stdout is answered with
#     that stream alone;
#   - a tool's EXIT trap follows the same rule on success and failure: its stdout
#     joins the result, its stderr is logged at WARN on success, and on failure
#     it joins the stdout in the error result;
#   - a successful mcp_before_tool_call hook's stderr stays out of the result
#     and is not in the log.
# Tests named `process_request:` call it directly, where no lifeline exists; the
# server-loop test drives a throwaway server over the FIFO client harness so the
# lifeline spawn path runs. Direct calls run under `run --separate-stderr`:
# bash can report a failed job-control setpgid for the wrapper on stderr, and
# that line is not part of the response the assertions parse.
bats_require_minimum_version 1.11.0

load "${BATS_TEST_DIRNAME}/test_helper/common_setup"
load "${BATS_TEST_DIRNAME}/test_helper/mcp_client"
load "${BATS_TEST_DIRNAME}/test_helper/write_server"

setup() {
    mcp_test_env "${BATS_TEST_TMPDIR}/config.json" "${BATS_TEST_TMPDIR}/tools.json"

    write_fixture_files '{
        "tools": [
            {"name": "x", "inputSchema": {"type": "object"}}
        ]
    }'

    # shellcheck source=../lib/mcpserver_core.sh
    source "${REPO_ROOT}/lib/mcpserver_core.sh"
}

teardown() {
    mcp_stop_server
    unset MCP_SERVER_INSTANCE MCP_SERVER_PGID
}

@test "process_request: a successful tool's result is its stdout alone, and its stderr stays out of the result" {
    tool_x() {
        printf 'tool stdout\n'
        printf 'tool stderr\n' >&2
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 false "tool stdout"
}

@test "process_request: a successful tool's non-empty stderr is logged at WARN as Tool <name> wrote to stderr: <text>" {
    tool_x() {
        printf 'tool stdout\n'
        printf 'tool stderr\n' >&2
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    run grep -cF '[WARN] Tool x wrote to stderr: tool stderr' "${MCP_LOG_FILE}"
    assert_output "1"
}

@test "process_request: a successful tool with empty stderr logs no WARN line" {
    tool_x() { printf 'tool stdout\n'; }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 false "tool stdout"
    run grep -qF '[WARN]' "${MCP_LOG_FILE}"
    assert_failure 1
}

@test "process_request: a failing tool's result is stdout followed by stderr even when it wrote stderr first" {
    tool_x() {
        printf 'tool stderr\n' >&2
        printf 'tool stdout\n'
        return 7
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 true "$(printf 'Error executing x: tool stdout\ntool stderr')"
    run grep -qF '[WARN]' "${MCP_LOG_FILE}"
    assert_failure 1
}

@test "process_request: a failing tool that wrote only stderr answers with that stderr and no leading newline" {
    tool_x() {
        printf 'only stderr\n' >&2
        return 1
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 true "Error executing x: only stderr"
}

@test "process_request: a failing tool that wrote only stdout answers with that stdout" {
    tool_x() {
        printf 'only stdout\n'
        return 1
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 true "Error executing x: only stdout"
}

@test "process_request: a tool's EXIT trap stdout joins the result" {
    tool_x() {
        trap 'printf "trap stdout\n"' EXIT
        printf 'body stdout\n'
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 false "$(printf 'body stdout\ntrap stdout')"
}

@test "process_request: a tool's EXIT trap stderr is logged at WARN" {
    tool_x() {
        trap 'printf "trap stderr\n" >&2' EXIT
        printf 'body stdout\n'
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    run grep -cF '[WARN] Tool x wrote to stderr: trap stderr' "${MCP_LOG_FILE}"
    assert_output "1"
}

@test "process_request: a failing tool's EXIT trap stdout and stderr follow the failure rule" {
    tool_x() {
        trap 'printf "trap stderr\n" >&2; printf "trap stdout\n"' EXIT
        printf 'body stdout\n'
        return 1
    }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 true "$(printf 'Error executing x: body stdout\ntrap stdout\ntrap stderr')"
    run grep -qF '[WARN]' "${MCP_LOG_FILE}"
    assert_failure 1
}

@test "run_mcp_server: a successful tool's result is its stdout alone" {
    local server="${BATS_TEST_TMPDIR}/server.sh"
    write_server "${server}" <<'BODY'
tool_x() {
    printf 'tool stdout\n'
    printf 'tool stderr\n' >&2
}
BODY
    mcp_start_server "${server}"

    mcp_send "$(mcp_tools_call_request 1 x '{}')"
    run mcp_wait_for_response 1 5

    assert_success
    mcp_assert_tool_result "${output}" 1 false "tool stdout"
}

@test "run_mcp_server: a successful tool's stderr is logged at WARN once" {
    local server="${BATS_TEST_TMPDIR}/server.sh"
    write_server "${server}" <<'BODY'
tool_x() {
    printf 'tool stdout\n'
    printf 'tool stderr\n' >&2
}
BODY
    mcp_start_server "${server}"

    mcp_send "$(mcp_tools_call_request 1 x '{}')"
    run mcp_wait_for_response 1 5

    assert_success
    run grep -cF '[WARN] Tool x wrote to stderr: tool stderr' "${MCP_LOG_FILE}"
    assert_output "1"
}

@test "process_request: a successful hook's stderr stays out of the result and the log" {
    mcp_before_tool_call() {
        printf 'hook stderr\n' >&2
        return 0
    }
    tool_x() { printf 'tool stdout\n'; }

    run --separate-stderr process_request "$(mcp_tools_call_request 1 x '{}')"

    assert_success
    mcp_assert_tool_result "${output}" 1 false "tool stdout"
    run grep -qF 'hook stderr' "${MCP_LOG_FILE}"
    assert_failure 1
    run grep -qF '[WARN]' "${MCP_LOG_FILE}"
    assert_failure 1
}
