#!/usr/bin/env bats
# bats file_tags=mcp-core,resource-discovery
# Pins the empty resources discovery a server opts into by declaring a
# `capabilities.resources` object in its configuration file:
#   - resources/list answers {"resources":[]} and resources/templates/list
#     answers {"resourceTemplates":[]}, with `params` omitted, null, an object
#     (a cursor included), an array, a string, a number or a boolean, and with
#     an integer or a string request id echoed back;
#   - a configuration without that object answers both methods -32601 as for
#     any unknown method: `capabilities` missing, null, a string, a number or an
#     array; `resources` missing, null, a boolean, a number, a string or an
#     array; or a `resources` object only at the top level, under
#     `capabilities.tools` or under `serverInfo.capabilities`;
#   - an unreadable configuration file answers -32603 naming the file, and a
#     failing jq on the capability check answers the same, never -32601;
#   - resources/read, resources/subscribe and prompts/list stay -32601 with
#     resources declared, and initialize still echoes the declared capabilities.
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

# Send <line> as one request and print the response that carries <id>.
# Usage: _ask_line <id-json> <line>
_ask_line() {
    mcp_send "$2"
    mcp_wait_for_response "$1" 5
}

# Send <method> as request <id-json>, with <params-json> (default `{}`), and print its response.
# Usage: _ask <id-json> <method> [params-json]
_ask() {
    local params="${3:-}"
    [[ -n "${params}" ]] || params='{}'
    _ask_line "$1" "$(jq -nc --argjson id "$1" --arg method "$2" --argjson params "${params}" \
        '{jsonrpc: "2.0", id: $id, method: $method, params: $params}')"
}

# Send <method> as request <id-json> with no `params` member and print its response.
# Usage: _ask_without_params <id-json> <method>
_ask_without_params() {
    _ask_line "$1" "$(jq -nc --argjson id "$1" --arg method "$2" \
        '{jsonrpc: "2.0", id: $id, method: $method}')"
}

# Fail naming the method and the params when <method> sent as request <id-json>
# does not print <expected-line>.
# Usage: _assert_answer <id-json> <method> <expected-line> [params-json]
_assert_answer() {
    local params="${4:-}"
    run _ask "$1" "$2" "${params}"
    if [[ "${status}" -ne 0 || "${output}" != "$3" ]]; then
        fail "${2} with params ${params:-{}}: expected ${3}, got status ${status}, output ${output}"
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

# The -32603 line an unreadable configuration answers.
_configuration_error_line() {
    jq -nc --argjson id "$1" --arg path "${MCP_CONFIG_FILE}" \
        '{jsonrpc: "2.0", id: $id, error: {code: -32603, message: "Cannot read server configuration: \($path)"}}'
}

# Start a server with <config-json> and assert both discovery methods answer -32601.
_assert_discovery_undeclared() {
    _start_server_with_config "$1"

    _assert_answer 1 resources/list "$(_method_not_found_line 1 resources/list)"
    _assert_answer 2 resources/templates/list "$(_method_not_found_line 2 resources/templates/list)"
}

# Assert both discovery methods answer their empty result for <params-json>.
# Usage: _assert_discovery_empty <params-json>
_assert_discovery_empty() {
    _assert_answer 1 resources/list "$(_empty_result_line 1 resources/list)" "$1"
    _assert_answer 2 resources/templates/list "$(_empty_result_line 2 resources/templates/list)" "$1"
}

# --- declared: the empty shapes ---

@test "run_mcp_server: resources/list answers an empty resources array when resources is declared" {
    _start_server_with_config '{"capabilities": {"tools": {}, "resources": {}}}'

    run _ask 1 resources/list

    assert_success
    assert_output '{"jsonrpc":"2.0","id":1,"result":{"resources":[]}}'
}

@test "run_mcp_server: resources/templates/list answers an empty resourceTemplates array when resources is declared" {
    _start_server_with_config '{"capabilities": {"tools": {}, "resources": {}}}'

    run _ask 1 resources/templates/list

    assert_success
    assert_output '{"jsonrpc":"2.0","id":1,"result":{"resourceTemplates":[]}}'
}

@test "run_mcp_server: a resources object with members opts in as an empty resources object does" {
    _start_server_with_config '{"capabilities": {"resources": {"listChanged": true}}}'

    _assert_discovery_empty '{}'
}

@test "run_mcp_server: a cursor in params changes neither empty result" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_empty '{"cursor": "page-2"}'
}

@test "run_mcp_server: both methods answer the empty result when params is omitted" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    run _ask_without_params 1 resources/list
    assert_success
    assert_output '{"jsonrpc":"2.0","id":1,"result":{"resources":[]}}'

    run _ask_without_params 2 resources/templates/list
    assert_success
    assert_output '{"jsonrpc":"2.0","id":2,"result":{"resourceTemplates":[]}}'
}

@test "run_mcp_server: both methods answer the empty result when params is null" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_empty 'null'
}

@test "run_mcp_server: both methods answer the empty result when params is an array" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_discovery_empty '["page-2"]'
}

@test "run_mcp_server: both methods answer the empty result when params is a string, a number or a boolean" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    local params
    for params in '"page-2"' '7' 'false'; do
        _assert_discovery_empty "${params}"
    done
}

@test "run_mcp_server: both methods echo a string request id" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    run _ask '"req-7"' resources/list
    assert_success
    assert_output '{"jsonrpc":"2.0","id":"req-7","result":{"resources":[]}}'

    run _ask '"req-8"' resources/templates/list
    assert_success
    assert_output '{"jsonrpc":"2.0","id":"req-8","result":{"resourceTemplates":[]}}'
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

# --- unreadable configuration ---

@test "run_mcp_server: both discovery methods answer -32603 naming the file when the configuration is missing" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    rm "${MCP_CONFIG_FILE}"

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

@test "run_mcp_server: both discovery methods answer -32603 naming the file when the configuration is not one JSON object" {
    _start_server_with_config '[{"capabilities": {"resources": {}}}]'

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

@test "run_mcp_server: both discovery methods answer -32603, not -32601, when jq fails on the capability check" {
    local real_jq
    real_jq="$(command -v jq)"
    put_stub_on_path jq "case \"\$*\" in *capabilities*) exit 5 ;; esac
exec '${real_jq}' \"\$@\""
    _start_server_with_config '{"capabilities": {"resources": {}}}'

    _assert_answer 1 resources/list "$(_configuration_error_line 1)"
    _assert_answer 2 resources/templates/list "$(_configuration_error_line 2)"
}

# --- what stays unimplemented ---

@test "run_mcp_server: resources/read, resources/subscribe and prompts/list stay -32601 with resources declared (guard: unchanged behavior)" {
    _start_server_with_config '{"capabilities": {"resources": {}}}'
    local id=0 method
    for method in resources/read resources/subscribe prompts/list; do
        id=$((id + 1))
        _assert_answer "${id}" "${method}" "$(_method_not_found_line "${id}" "${method}")"
    done
}

@test "run_mcp_server: initialize still echoes the declared capabilities (guard: unchanged behavior)" {
    _start_server_with_config '{"capabilities": {"tools": {}, "resources": {}}}'

    run _ask 1 initialize

    assert_success
    run jq -e '.id == 1 and .result.capabilities == {"tools": {}, "resources": {}}' <<< "${output}"
    assert_success
}
