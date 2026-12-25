#!/bin/bash
# Checks `Booth mcp` with stateless and older clients: scripts/mcp-test.sh .build/debug/Booth
set -euo pipefail
modern='"io.modelcontextprotocol/protocolVersion":"2026-07-28"'
able='"io.modelcontextprotocol/clientCapabilities":{}'
# method, _meta, expected error code
cases=$(jq -n "[
  [\"server/discover\", {$modern,$able}, null],
  [\"tools/list\", {$modern,$able}, null],
  [\"tools/list\", {}, null],
  [\"ping\", {}, null],
  [\"initialize\", {}, null],
  [\"ping\", {$modern,$able}, -32601],
  [\"server/discover\", {}, -32602],
  [\"tools/call\", {$modern}, -32602],
  [\"tools/call\", {$able}, -32602],
  [\"tools/call\", {\"io.modelcontextprotocol/protocolVersion\":false}, -32602],
  [\"tools/call\", {\"io.modelcontextprotocol/protocolVersion\":\"1900-01-01\"}, -32022]
]")
jq -c 'to_entries[] | {jsonrpc: "2.0", id: .key, method: .value[0], params: {name: "none", _meta: .value[1]}}' <<<"$cases" |
  perl -e "alarm 30; exec @ARGV" "$1" mcp |
  jq -nRe --argjson cases "$cases" '  # One reply on each line.
    ([inputs | fromjson] | map({key: (.id | numbers | tostring), value: .}) | from_entries) as $replies
    | [$cases | to_entries[] | .value as [$method, $meta, $code] | $replies[.key | tostring] as $reply
      | select($reply == null or $reply.error.code != $code
          or ($code == null and (($reply.result | type) != "object" or ($reply.result.resultType == "complete") != ($meta | length == 2))))
      | {$method, $meta, $reply}]
    | if . == [] then "MCP: \($cases | length) checks pass" else (tostring | halt_error(1)) end'
