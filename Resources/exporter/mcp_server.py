#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Stdio JSON-RPC 2.0 MCP server exposing xyy_exporter.py to Antigravity / AI agents."""
from __future__ import annotations

import json
import os
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
UNITY_MCP_DIR = os.path.normpath(os.path.join(SCRIPT_DIR, "..", "unity_mcp"))
if os.path.isdir(UNITY_MCP_DIR) and UNITY_MCP_DIR not in sys.path:
    sys.path.insert(0, UNITY_MCP_DIR)

import xyy_exporter as core
try:
    import xyy_unity_mcp as unity_mcp
except Exception:
    unity_mcp = None

TOOLS = [
    {
        "name": "exporter_scan_tables",
        "description": "Scan ProjectXYY workspace paths, osx-arm64 BinCmd availability, current data.bytes status, P4 pending Excel CLs, and exportable big workbooks.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string", "description": "Optional workspace root path"}
            },
        },
    },
    {
        "name": "exporter_check_sync",
        "description": "Iron Rule #9 gate: check P4 haveRev == headRev for files in a pending CL or explicit file list before editing/exporting.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string"},
                "cl": {"type": "string", "description": "Pending CL number (or 'default')"},
                "files": {"type": "array", "items": {"type": "string"}},
            },
        },
    },
    {
        "name": "exporter_export_sheets",
        "description": "Export selected sheets from a big original_excel workbook to small excel/ workbooks with ZERO formulas (cached values only).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string"},
                "big_path": {"type": "string", "description": "Absolute path to big workbook"},
                "sheets": {"type": "array", "items": {"type": "string"}, "description": "Optional sheet names (defaults to all exportable Res* sheets)"},
                "check_sync": {"type": "boolean", "description": "Whether to enforce Iron Rule #9 sync check first (default true)"},
            },
            "required": ["big_path"],
        },
    },
    {
        "name": "exporter_run_bintools",
        "description": "Run native macOS osx-arm64 BinCmd to validate all tables and generate data.bytes / lan_*.bytes / merge_xml.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string"},
                "server_mode": {"type": "boolean", "description": "Run with --server flag (default false = client data.bytes)"},
            },
        },
    },
    {
        "name": "exporter_verify_cl",
        "description": "End-to-end verification for a pending CL: check-sync (#head) -> optional big-to-small export -> native BinCmd -> report Check Errors & data.bytes status without adding .bytes to CL.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string"},
                "cl": {"type": "string", "description": "Pending CL number to verify"},
                "skip_big_to_small": {"type": "boolean", "description": "Skip big->small export if small sheets were already updated together (default true)"},
                "ignore_stale": {"type": "boolean", "description": "Allow running even if stale files exist (default false)"},
            },
            "required": ["cl"],
        },
    },
    {
        "name": "unity_mcp_status",
        "description": "Inspect Unity Editor MCP bridge health: Unity running state, McpServer.dll (47123/47124), live editor_state connectivity, UserSettings/tz-unity-mcp.json auto-start/auto-connect flags, and registered deployment targets (antigravity, cursor, codebuddy, codex, claude).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string", "description": "Optional workspace root path"},
                "unity_project": {"type": "string", "description": "Optional Unity project path"},
            },
        },
    },
    {
        "name": "unity_mcp_ensure",
        "description": "Self-heal Unity MCP after project reopen: hot-enable UserSettings/tz-unity-mcp.json (autoStartServer + autoConnectExternalServer), start McpServer.dll if needed, optionally deploy tz-unity config to any client target(s) and/or open Unity, and wait until Unity Editor connects.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string"},
                "unity_project": {"type": "string"},
                "targets": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Optional deployment targets: antigravity, cursor, codebuddy, codex, claude, or all",
                },
                "custom_json": {"type": "string", "description": "Optional custom JSON MCP config path"},
                "open_unity": {"type": "boolean", "description": "Open Unity Editor if not currently running (default false)"},
                "wait_sec": {"type": "number", "description": "Max seconds to wait for Unity Editor WebSocket auto-connect (default 12)"},
            },
        },
    },
    {
        "name": "unity_mcp_deploy",
        "description": "Register or repair the tz-unity HTTP MCP server in one or more AI IDE / CLI configs (antigravity, cursor, codebuddy, codex, claude, all, or a custom JSON file) with .bak backup.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "targets": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Target list: antigravity, cursor, codebuddy, codex, claude, or all",
                },
                "custom_json": {"type": "string", "description": "Optional custom JSON MCP config path"},
            },
            "required": ["targets"],
        },
    },
]


def _handle_tool_call(name: str, args: dict) -> tuple[bool, dict]:
    if name in ("unity_mcp_status", "unity_mcp_ensure", "unity_mcp_deploy"):
        if unity_mcp is None:
            return True, {"error": "unity_mcp/xyy_unity_mcp.py is missing from XYY_Mac_Helper Resources"}
        if name == "unity_mcp_status":
            res = unity_mcp.op_status(
                workspace=str(args.get("workspace") or ""),
                unity_project=str(args.get("unity_project") or ""),
            )
            return False, res
        if name == "unity_mcp_ensure":
            raw_targets = args.get("targets") or []
            if isinstance(raw_targets, str):
                raw_targets = [raw_targets]
            res = unity_mcp.op_ensure(
                workspace=str(args.get("workspace") or ""),
                unity_project=str(args.get("unity_project") or ""),
                targets=[str(t) for t in raw_targets],
                custom_json=str(args.get("custom_json") or ""),
                open_unity=bool(args.get("open_unity", False)),
                wait_sec=float(args.get("wait_sec", 12.0)),
            )
            return (not res.get("success", False)), res
        if name == "unity_mcp_deploy":
            raw_targets = args.get("targets") or []
            if isinstance(raw_targets, str):
                raw_targets = [raw_targets]
            res = unity_mcp.op_deploy(
                targets=[str(t) for t in raw_targets],
                custom_json=str(args.get("custom_json") or ""),
            )
            return (not res.get("success", False)), res

    ws = args.get("workspace")
    env = core.resolve_env(ws)

    if name == "exporter_scan_tables":
        ok, status = core.ensure_bincmd_installed(env)
        data = {
            "env": env,
            "bincmd_ready": ok,
            "bincmd_status": status,
            "bin_files": core.snapshot_bin_files(env),
            "pending_cls": core.list_pending_cls(env),
            "workbooks_count": len(core.scan_workbooks(env)),
        }
        return False, data

    if name == "exporter_check_sync":
        paths = list(args.get("files") or [])
        cl = args.get("cl")
        if cl:
            _d, locals_list = core.get_cl_excels(env, str(cl))
            paths.extend(locals_list)
        res = core.check_sync(env, list(dict.fromkeys(paths)))
        return False, res

    if name == "exporter_export_sheets":
        big_path = args["big_path"]
        if args.get("check_sync", True):
            sc = core.check_sync(env, [big_path])
            if sc["stale"]:
                return True, {"error": "Stale workbook (Iron Rule #9)", "sync_check": sc}
        probed = core.probe_workbook(env, big_path)
        wanted = set(args.get("sheets") or []) or {p["sheet_name"] for p in probed}
        exported = []
        for p in probed:
            if p["sheet_name"] in wanted:
                exported.append(core.export_big_sheet_to_small(big_path, p["sheet_name"], p["small_path"]))
        if not exported:
            return True, {"error": f"No exportable sheets matched in {big_path}"}
        return False, {"exported": exported}

    if name == "exporter_run_bintools":
        res = core.run_bintools(env, server_mode=bool(args.get("server_mode", False)))
        return (not res["success"]), res

    if name == "exporter_verify_cl":
        res = core.run_pipeline_action(
            env,
            cl=str(args["cl"]),
            skip_big_to_small=bool(args.get("skip_big_to_small", True)),
            ignore_stale=bool(args.get("ignore_stale", False)),
        )
        return (not res["success"]), res

    return True, {"error": f"Unknown tool: {name}"}


def _write_message(obj: dict):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main() -> int:
    while True:
        line = sys.stdin.readline()
        if not line:
            break
        raw = line.strip()
        if not raw:
            continue
        # Tolerate Content-Length headers if any client sends LSP framing
        if raw.lower().startswith("content-length:"):
            continue
        try:
            req = json.loads(raw)
        except json.JSONDecodeError:
            continue

        req_id = req.get("id")
        method = req.get("method", "")
        params = req.get("params") or {}

        # Notifications (no id) require no response
        if req_id is None:
            continue

        if method == "initialize":
            _write_message({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "xyy-export", "version": "2.10.0"},
                },
            })
        elif method == "ping":
            _write_message({"jsonrpc": "2.0", "id": req_id, "result": {}})
        elif method == "tools/list":
            _write_message({"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            tname = params.get("name", "")
            targs = params.get("arguments") or {}
            try:
                is_err, payload = _handle_tool_call(tname, targs)
            except Exception as exc:
                is_err, payload = True, {"error": str(exc)}
            _write_message({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False, indent=2)}],
                    "isError": is_err,
                },
            })
        else:
            _write_message({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            })
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
