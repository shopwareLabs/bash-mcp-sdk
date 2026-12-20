#!/usr/bin/env bats
# bats file_tags=mcp-core,exit-trap-isolation
# Pins that a direct process_request call after run_mcp_server has returned does
# not replay a piped caller stdin line as a second response. run_mcp_server
# claims stdin only while its read loop runs and resets that state when the
# loop exits; without that reset a direct call in the same shell would poll
# the caller's stdin and replay the line.
# The call runs in a subshell: run_mcp_server takes over the EXIT trap and its
# teardown runs the handler it displaced, so called in the bats test shell it
# would run bats' own reporting trap and make bats misreport the test (a
# spurious `not ok` at the run_mcp_server line, or a test-count mismatch).
bats_require_minimum_version 1.11.0

load "${BATS_TEST_DIRNAME}/test_helper/common_setup"
load "${BATS_TEST_DIRNAME}/test_helper/mcp_client"

CORE_SH="${REPO_ROOT}/lib/mcpserver_core.sh"

setup() {
    # The loop reads no request, so the config file is never opened; the direct
    # tools/call below reads the tools list.
    mcp_test_env /dev/null "${BATS_TEST_TMPDIR}/tools.json"
    printf '%s\n' '{"tools": [{"name": "slow", "inputSchema": {"type": "object"}}]}' > "${BATS_TEST_TMPDIR}/tools.json"
}

@test "a direct process_request after run_mcp_server returns does not replay a caller's stdin line" {
    # shellcheck source=../lib/mcpserver_core.sh
    source "${CORE_SH}"

    tool_slow() {
        sleep 0.5
        printf 'slow done\n'
    }

    local response_file="${BATS_TEST_TMPDIR}/response.jsonl"
    local stdin_file="${BATS_TEST_TMPDIR}/stdin.jsonl"
    mcp_ping_request 99 > "${stdin_file}"
    local request
    request="$(mcp_tools_call_request 1 slow '{}')"

    # The reset is observable only inside the isolating subshell: the loop and
    # the direct call share it. If the loop left the state set, the direct call
    # would poll stdin and replay the ping as a second response.
    (
        run_mcp_server </dev/null
        process_request "${request}" < "${stdin_file}" > "${response_file}"
    )

    run jq -es 'length == 1 and (.[0].id == 1)' "${response_file}"
    assert_success
}
