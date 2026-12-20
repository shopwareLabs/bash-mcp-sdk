#!/usr/bin/env bats
# bats file_tags=mcp-core,resource-discovery
# Pins the empty resources discovery a server opts into by declaring a
# `capabilities.resources` object in its configuration file:
#   - resources/list answers {"resources":[]} and resources/templates/list
#     answers {"resourceTemplates":[]}, with `params` omitted or an object
#     without a `cursor` member, and with an integer or a string request id
#     echoed back;
#   - once declared, `params` that is null, an array, a string, a number or a
#     boolean answers -32602 `Invalid params: expected an object`, and a params
#     object with a `cursor` member, a null one included, answers -32602
#     `Invalid params: cursor is not valid: this server issues no cursor`;
#   - a configuration without that object answers both methods -32601 as for
#     any unknown method, whatever the params, and logs a refusal that does not
#     call the method unknown: `capabilities` missing, null, a string, a number
#     or an array; `resources` missing, null, a boolean, a number, a string or an
#     array; or a `resources` object only at the top level, under
#     `capabilities.tools` or under `serverInfo.capabilities`;
#   - an unreadable configuration file answers -32603 naming the file: a missing,
#     empty or multi-document file, or one holding an array instead of an object;
#     so does a jq that fails on the capability check or exits 0 printing
#     anything but `true` or `false`, never -32601;
#   - the configuration is read on every request, so a rewrite between two
#     requests changes the next answer;
#   - resources/read, resources/subscribe and prompts/list stay -32601 with
#     resources declared, and initialize still echoes the declared capabilities.
# A `resources` object with members opts in like an empty one; that pins the
# opt-in rule, not support for the members it declares.
# Every case drives a throwaway server through run_mcp_server over its stdin, so
# the routing in process_request and the server loop are both in the path.
bats_require_minimum_version 1.11.0

load "${BATS_TEST_DIRNAME}/test_helper/common_setup"
load "${BATS_TEST_DIRNAME}/test_helper/mcp_client"
load "${BATS_TEST_DIRNAME}/test_helper/write_server"

setup() {
    mcp_test_env "${BATS_TEST_TMPDIR}/config.json" "${BATS_TEST_TMPDIR}/tools.json"
    write_fixture_files '{"tools": []}'
}

teardown() {
    mcp_stop_server
}

# Write <config-json> as the server's configuration file and start a server.
_start_server_with_config() {
    printf '%s\n' "$1" > "${MCP_CONFIG_FILE}"
    write_server "${BATS_TEST_TMPDIR}/server.sh" < /dev/null
    mcp_start_server "${BATS_TEST_TMPDIR}/server.sh"
}

# Send <line> as the request <id-json> and print every captured line that
# carries <id-json>. A ping sent right behind it is answered after everything
# the server writes for the request, because the server loop is sequential, so
# a duplicate reply is in the capture by the time the lines are printed. Fails
# when the line cannot be sent or the ping goes unanswered. A request id is
# used once per server.
# Usage: _ask_line <id-json> <line>
_ask_line() {
    local sync
    sync="$(jq -nc --argjson id "$1" '"sync-\($id | tojson)"')" || return 1
    mcp_send "$2" || return 1
    mcp_send "$(mcp_ping_request "${sync}")" || return 1
    mcp_wait_for_response "${sync}" 5 > /dev/null || return 1
    jq -c --argjson id "$1" 'select(.id == $id)' "${MCP_SERVER_OUT}"
}

# Send <method> as request <id-json>, with <params-json> (default `{}`), and print its responses.
# Usage: _ask <id-json> <method> [params-json]
_ask() {
    local params="${3:-}"
    [[ -n "${params}" ]] || params='{}'
    _ask_line "$1" "$(jq -nc --argjson id "$1" --arg method "$2" --argjson params "${params}" \
        '{jsonrpc: "2.0", id: $id, method: $method, params: $params}')"
}

# Send <method> as request <id-json> with no `params` member and print its responses.
# Usage: _ask_without_params <id-json> <method>
_ask_without_params() {
    _ask_line "$1" "$(jq -nc --argjson id "$1" --arg method "$2" \
        '{jsonrpc: "2.0", id: $id, method: $method}')"
}

# Fail naming the method and the params unless the capture holds exactly one
# response for <id-json>, parsed as JSON equal to <expected-json>, after
# <method> is sent as request <id-json>.
# Usage: _assert_answer <id-json> <method> <expected-json> [params-json]
_assert_answer() {
    local params="${4:-}"
    run _ask "$1" "$2" "${params}"
    local ask_status="${status}"
    local actual="${output}"
    if [[ "${ask_status}" -ne 0 ]] || ! jq -es --argjson expected "$3" \
        'length == 1 and .[0] == $expected' <<< "${actual}" >/dev/null; then
        fail "${2} with params ${params:-{}}: expected exactly ${3}, got status ${ask_status}, output ${actual}"
    fi
}

# The result line a discovery method answers when it is declared.
_empty_result_line() {
    local key="resources"
    [[ "$2" == "resources/templates/list" ]] && key="resourceTemplates"
    jq -nc --argjson id "$1" --arg key "${key}" \
        '{jsonrpc: "2.0", id: $id, result: {($key): []}}'
}

# The -32601 line an unrouted method answers.
_method_not_found_line() {
    jq -nc --argjson id "$1" --arg method "$2" \
        '{jsonrpc: "2.0", id: $id, error: {code: -32601, message: "Method not found: \($method)"}}'
}

# The -32602 line a declared discovery method answers: <message> after `Invalid params: `.
_invalid_params_line() {
    jq -nc --argjson id "$1" --arg message "$2" \
        '{jsonrpc: "2.0", id: $id, error: {code: -32602, message: "Invalid params: \($message)"}}'
}

# The -32603 line an unreadable configuration answers.
_configuration_error_line() {
    jq -nc --argjson id "$1" --arg path "${MCP_CONFIG_FILE}" \
        '{jsonrpc: "2.0", id: $id, error: {code: -32603, message: "Cannot read server configuration: \($path)"}}'
}

# Start a server with <config-json> and assert both discovery methods answer
# -32601 for <params-json> (default `{}`), as requests 1 and 2.
# Usage: _assert_discovery_undeclared <config-json> [params-json]
_assert_discovery_undeclared() {
    _start_server_with_config "$1"

    _assert_answer 1 resources/list "$(_method_not_found_line 1 resources/list)" "${2:-}"
    _assert_answer 2 resources/templates/list "$(_method_not_found_line 2 resources/templates/list)" "${2:-}"
}

# Assert both discovery methods answer their empty result for <params-json>, as
# requests 1 and 2.
# Usage: _assert_discovery_empty <params-json>
_assert_discovery_empty() {
    _assert_answer 1 resources/list "$(_empty_result_line 1 resources/list)" "$1"
    _assert_answer 2 resources/templates/list "$(_empty_result_line 2 resources/templates/list)" "$1"
}

# Assert both discovery methods answer -32602 `Invalid params: <message>` for
# <params-json>, as requests 1 and 2.
# Usage: _assert_discovery_invalid_params <params-json> <message>
_assert_discovery_invalid_params() {
    _assert_answer 1 resources/list "$(_invalid_params_line 1 "$2")" "$1"
    _assert_answer 2 resources/templates/list "$(_invalid_params_line 2 "$2")" "$1"
}

# --- declared: the empty shapes ---

@test "run_mcp_server: resources/list answers an empty resources array when resources is declared" {
    _start_server_with_config '{"capabilities": {"tools": {}, "resources": {}}}'

    run _ask 1 resources/list

    assert_success
    local actual="${output}"
    run jq -es --argjson expected "$(_empty_result_line 1 resources/list)" \
        'length == 1 and .[0] == $expected' <<< "${actual}"
    assert_success
}

@test "run_mcp_server: resources/templates/list answers an empty resourceTemplates array when resources is declared" {
    _start_server_with_config '{"capabilities": {"tools": {}, "resources": {}}}'

    run _ask 1 resources/templates/list

    assert_success
    local actual="${output}"
    run jq -es --argjson expected "$(_empty_result_line 1 resources/templates/list)" \
        'length == 1 and .[0] == $expected' <<< "${actual}"
    assert_success
}

# Pins the opt-in rule: any `capabilities.resources` object opts in. The SDK
# implements no listChanged notification; docs/server-contract.md §Empty
# resources discovery says to declare `"resources": {}`.
@test "run_mcp_server: a resources object with members opts in as an empty resources object does (opt-in rule, not listChanged support)" {
    _start_server_with_config '{"capabilities": {"resources": {"listChanged": true}}}'

    _assert_discovery_empty '{}'
}

@test "run_mcp_server: both methods answer the empty result for a params object with other members" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_empty '{"_meta": {"progressToken": 1}}'
}

@test "run_mcp_server: both methods answer the empty result when params is omitted" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    run _ask_without_params 1 resources/list
    assert_success
    local first="${output}"
    run jq -es --argjson expected "$(_empty_result_line 1 resources/list)" \
        'length == 1 and .[0] == $expected' <<< "${first}"
    assert_success

    run _ask_without_params 2 resources/templates/list
    assert_success
    local second="${output}"
    run jq -es --argjson expected "$(_empty_result_line 2 resources/templates/list)" \
        'length == 1 and .[0] == $expected' <<< "${second}"
    assert_success
}

@test "run_mcp_server: both methods echo a string request id" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    run _ask '"req-7"' resources/list
    assert_success
    local first="${output}"
    run jq -es --argjson expected "$(_empty_result_line '"req-7"' resources/list)" \
        'length == 1 and .[0] == $expected' <<< "${first}"
    assert_success

    run _ask '"req-8"' resources/templates/list
    assert_success
    local second="${output}"
    run jq -es --argjson expected "$(_empty_result_line '"req-8"' resources/templates/list)" \
        'length == 1 and .[0] == $expected' <<< "${second}"
    assert_success
}

# --- declared: params ---

@test "run_mcp_server: both methods answer -32602 when params is null" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params 'null' 'expected an object'
}

@test "run_mcp_server: both methods answer -32602 when params is an array" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params '["page-2"]' 'expected an object'
}

@test "run_mcp_server: both methods answer -32602 when params is a string" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params '"page-2"' 'expected an object'
}

@test "run_mcp_server: both methods answer -32602 when params is a number" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params '5' 'expected an object'
}

@test "run_mcp_server: both methods answer -32602 when params is true" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params 'true' 'expected an object'
}

@test "run_mcp_server: both methods answer -32602 when params is false" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params 'false' 'expected an object'
}

@test "run_mcp_server: both methods answer -32602 when params carries a cursor" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params '{"cursor": "page-2"}' 'cursor is not valid: this server issues no cursor'
}

@test "run_mcp_server: both methods answer -32602 when params carries a null cursor" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_invalid_params '{"cursor": null}' 'cursor is not valid: this server issues no cursor'
}

# --- not declared: unknown-method answers ---

@test "run_mcp_server: both discovery methods answer -32601 when capabilities holds no resources member" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources is null" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}, "resources": null}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources is true" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}, "resources": true}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources is false" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}, "resources": false}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources is a number" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}, "resources": 1}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources is a string" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}, "resources": "yes"}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources is an array" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}, "resources": []}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when the configuration has no capabilities" {
    _assert_discovery_undeclared '{"protocolVersion": "2024-11-05"}'
}

@test "run_mcp_server: both discovery methods answer -32601 when capabilities is null" {
    _assert_discovery_undeclared '{"capabilities": null}'
}

@test "run_mcp_server: both discovery methods answer -32601 when capabilities is a string" {
    _assert_discovery_undeclared '{"capabilities": "resources"}'
}

@test "run_mcp_server: both discovery methods answer -32601 when capabilities is a number" {
    _assert_discovery_undeclared '{"capabilities": 1}'
}

@test "run_mcp_server: both discovery methods answer -32601 when capabilities is an array holding a resources object" {
    _assert_discovery_undeclared '{"capabilities": [{"resources": {}}]}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources sits at the top level of the configuration" {
    _assert_discovery_undeclared '{"resources": {}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources sits under capabilities.tools" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {"resources": {}}}}'
}

@test "run_mcp_server: both discovery methods answer -32601 when resources sits under serverInfo.capabilities" {
    _assert_discovery_undeclared '{"serverInfo": {"capabilities": {"resources": {}}}}'
}

@test "run_mcp_server: both discovery methods answer -32601 without a resources declaration, not -32602, when params is not an object" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}}}' '5'
}

@test "run_mcp_server: both discovery methods answer -32601 without a resources declaration, not -32602, when params carries a cursor" {
    _assert_discovery_undeclared '{"capabilities": {"tools": {}}}' '{"cursor": "page-2"}'
}

@test "run_mcp_server: an undeclared discovery method logs a refusal that does not call the method unknown" {
    _start_server_with_config '{"capabilities": {"tools": {}}}'

    _assert_answer 1 resources/list "$(_method_not_found_line 1 resources/list)"

    run grep -cF "[WARN] resources/list refused: capabilities.resources is not declared in ${MCP_CONFIG_FILE}" "${MCP_LOG_FILE}"
    assert_output 1
    run grep -cF "Unknown method: resources/list" "${MCP_LOG_FILE}"
    assert_output 0
}

@test "run_mcp_server: a method no handler answers logs an unknown method" {
    _start_server_with_config '{"capabilities": {"tools": {}}}'

    _assert_answer 1 prompts/list "$(_method_not_found_line 1 prompts/list)"

    run grep -cF "[ERROR] Unknown method: prompts/list" "${MCP_LOG_FILE}"
    assert_output 1
}

# --- unreadable configuration ---

@test "run_mcp_server: both discovery methods answer -32603 naming the file when the configuration is missing" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    rm "${MCP_CONFIG_FILE}"

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

@test "run_mcp_server: both discovery methods answer -32603 naming the file when the configuration is empty" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    : > "${MCP_CONFIG_FILE}"

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

@test "run_mcp_server: both discovery methods answer -32603 naming the file when the configuration holds two JSON documents" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    printf '%s\n%s\n' '{"capabilities": {"resources": {}}}' '{"capabilities": {"resources": {}}}' > "${MCP_CONFIG_FILE}"

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

@test "run_mcp_server: both discovery methods answer -32603 naming the file when the configuration is not one JSON object" {
    _start_server_with_config '[{"capabilities": {"resources": {}}}]'

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

# A valid configuration object cannot make the production capability check reach
# these defensive branches: real jq exits 0 printing true or false for it. The
# stubs below inject the observed jq failure or odd output at the process
# boundary, while the real jq binary generates the values.
@test "run_mcp_server: both discovery methods answer -32603, not -32601, when jq fails on the capability check" {
    local real_jq
    real_jq="$(command -v jq)"
    put_stub_on_path jq "case \"\$*\" in *capabilities*) printf '{' | '${real_jq}' . >/dev/null 2>&1; exit \$? ;; esac
exec '${real_jq}' \"\$@\""
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"

    run grep -cF "[ERROR] Cannot read capabilities from: ${MCP_CONFIG_FILE} (jq status 5, output: )" "${MCP_LOG_FILE}"
    assert_output 2
}

@test "run_mcp_server: both discovery methods answer -32603, not -32601, when jq exits 0 printing neither true nor false" {
    local real_jq
    real_jq="$(command -v jq)"
    put_stub_on_path jq "case \"\$*\" in *capabilities*) '${real_jq}' -rn '\"maybe\"'; exit \$? ;; esac
exec '${real_jq}' \"\$@\""
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"

    run grep -cF "[ERROR] Cannot read capabilities from: ${MCP_CONFIG_FILE} (jq status 0, output: maybe)" "${MCP_LOG_FILE}"
    assert_output 2
}

@test "run_mcp_server: both discovery methods answer -32603, not -32601, when jq exits 0 printing nothing" {
    local real_jq
    real_jq="$(command -v jq)"
    put_stub_on_path jq "case \"\$*\" in *capabilities*) '${real_jq}' -n empty; exit \$? ;; esac
exec '${real_jq}' \"\$@\""
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

# --- the configuration is read on every request ---

@test "run_mcp_server: a configuration rewritten without resources answers -32601 on the next request" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    _assert_answer 1 resources/list "$(_empty_result_line 1 resources/list)"

    printf '%s\n' '{"capabilities": {"tools": {}}}' > "${MCP_CONFIG_FILE}"
    _assert_answer 2 resources/list "$(_method_not_found_line 2 resources/list)"
}

@test "run_mcp_server: a configuration rewritten with resources answers the empty result on the next request" {
    _start_server_with_config '{"capabilities": {"tools": {}}}'
    _assert_answer 1 resources/list "$(_method_not_found_line 1 resources/list)"

    printf '%s\n' '{"capabilities": {"resources": {}}}' > "${MCP_CONFIG_FILE}"
    _assert_answer 2 resources/list "$(_empty_result_line 2 resources/list)"
}

@test "run_mcp_server: a configuration rewritten unparseable answers -32603 on the next request" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    _assert_answer 1 resources/templates/list "$(_empty_result_line 1 resources/templates/list)"

    printf '%s\n' '{ not json' > "${MCP_CONFIG_FILE}"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

# --- what stays unimplemented ---

_assert_method_stays_not_found() {
    local method="$1"
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    _assert_answer 1 "${method}" "$(_method_not_found_line 1 "${method}")"
}

@test "run_mcp_server: resources/read stays -32601 with resources declared (guard: unchanged behavior)" {
    _assert_method_stays_not_found resources/read
}

@test "run_mcp_server: resources/subscribe stays -32601 with resources declared (guard: unchanged behavior)" {
    _assert_method_stays_not_found resources/subscribe
}

@test "run_mcp_server: prompts/list stays -32601 with resources declared (guard: unchanged behavior)" {
    _assert_method_stays_not_found prompts/list
}

@test "run_mcp_server: initialize still echoes the declared capabilities (guard: unchanged behavior)" {
    _start_server_with_config '{"capabilities": {"tools": {}, "resources": {}}}'

    run _ask 1 initialize

    assert_success
    run jq -e '.id == 1 and .result.capabilities == {"tools": {}, "resources": {}}' <<< "${output}"
    assert_success
}
