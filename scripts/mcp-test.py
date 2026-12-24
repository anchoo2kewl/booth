#!/usr/bin/env python3
"""Checks `Booth mcp` with stateless and older clients: scripts/mcp-test.py .build/debug/Booth"""
import json
import subprocess
import sys

VERSION = "io.modelcontextprotocol/protocolVersion"
CAPABILITIES = {"io.modelcontextprotocol/clientCapabilities": {}}
MODERN = {VERSION: "2026-07-28", **CAPABILITIES}
CASES = [  # method, _meta, expected error code
    ("server/discover", MODERN, None),
    ("tools/list", MODERN, None),
    ("tools/list", {}, None),
    ("ping", {}, None),
    ("initialize", {}, None),
    ("ping", MODERN, -32601),
    ("server/discover", {}, -32602),
    ("tools/call", {VERSION: "2026-07-28"}, -32602),
    ("tools/call", CAPABILITIES, -32602),
    ("tools/call", {VERSION: False}, -32602),
    ("tools/call", {VERSION: "1900-01-01"}, -32022),
]
lines = [json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": {"name": "none", "_meta": meta}})
         for i, (method, meta, _) in enumerate(CASES)]
out = subprocess.run([sys.argv[1], "mcp"], input="\n".join(lines) + "\n", capture_output=True, text=True, timeout=30).stdout
replies = {reply["id"]: reply for reply in map(json.loads, out.splitlines())}
for i, (method, meta, code) in enumerate(CASES):
    reply = replies[i]
    assert reply.get("error", {}).get("code") == code, (method, meta, reply)
    if code is None:
        assert (reply["result"].get("resultType") == "complete") == (meta is MODERN), (method, reply)
print(f"MCP: {len(CASES)} checks pass")
