#!/usr/bin/env bats
# bats file_tags=mcp-core,error-response
# Tests create_error_response(): the JSON-RPC error envelope builder, and its
# optional fourth `data` parameter; also the internal response builders for the
# fixed -32603, -32602 and -32601 messages.
# Sources lib/mcpserver_core.sh directly. Consumers vendor that file verbatim, so
# this suite covers those functions wherever the file is vendored.
bats_require_minimum_version 1.11.0

load "${BATS_TEST_DIRNAME}/test_helper/common_setup"

setup() {
    mcp_test_env /dev/null /dev/null
    source "${REPO_ROOT}/lib/mcpserver_core.sh"
}

# --- create_error_response ---

@test "create_error_response: without a data argument builds the envelope with no data key" {
    run create_error_response 1 -32602 "Invalid params"
    assert_success
    run jq -es 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32602, "message": "Invalid params"}}' <<< "${output}"
    assert_success
}

@test "create_error_response: empty data argument omits the data key" {
    run create_error_response 1 -32602 "Invalid params" ""
    assert_success
    run jq -es 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32602, "message": "Invalid params"}}' <<< "${output}"
    assert_success
}

@test "create_error_response: object data is carried through as parsed JSON" {
    run create_error_response 1 -32602 "Invalid params" '{"param":"age"}'
    assert_success
    run jq -es 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32602, "message": "Invalid params", "data": {"param": "age"}}}' <<< "${output}"
    assert_success
}

@test "create_error_response: non-object JSON data (a string literal) is carried through" {
    run create_error_response 1 -32602 "Invalid params" '"details"'
    assert_success
    run jq -es 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32602, "message": "Invalid params", "data": "details"}}' <<< "${output}"
    assert_success
}

@test "create_error_response: invalid JSON in data fails with status 5 and nothing on stdout" {
    run -5 --separate-stderr create_error_response 1 -32602 "Invalid params" '{not json'
    assert_output ''
}

# --- the response helpers ---

@test "_mcp_cannot_read_configuration_response: names MCP_CONFIG_FILE at call time" {
    MCP_CONFIG_FILE="${BATS_TEST_TMPDIR}/changed.json"
    run _mcp_cannot_read_configuration_response 1
    assert_success
    run jq -es --arg path "${MCP_CONFIG_FILE}" 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32603, "message": ("Cannot read server configuration: " + $path)}}' <<< "${output}"
    assert_success
}

@test "_mcp_invalid_params_object_response: builds one -32602 response" {
    run _mcp_invalid_params_object_response 1
    assert_success
    run jq -es 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32602, "message": "Invalid params: expected an object"}}' <<< "${output}"
    assert_success
}

@test "_mcp_method_not_found_response: builds one -32601 response naming the method" {
    run _mcp_method_not_found_response 1 "resources/read"
    assert_success
    run jq -es 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32601, "message": "Method not found: resources/read"}}' <<< "${output}"
    assert_success
}

@test "_mcp_tool_not_found_response: builds one -32601 response naming the tool" {
    run _mcp_tool_not_found_response 1 "missing"
    assert_success
    run jq -es 'length == 1 and .[0] == {"jsonrpc": "2.0", "id": 1, "error": {"code": -32601, "message": "Tool not found: missing"}}' <<< "${output}"
    assert_success
}

@test "_mcp_method_not_found_response: adds no log line" {
    log "ERROR" "control line"
    run grep -q . "${MCP_LOG_FILE}"
    assert_success
    : > "${MCP_LOG_FILE}"
    run _mcp_method_not_found_response 1 "resources/read"
    assert_success
    run grep -q . "${MCP_LOG_FILE}"
    assert_failure 1
}
