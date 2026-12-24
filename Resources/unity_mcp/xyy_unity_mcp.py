#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Mac-native Unity MCP bridge controller & multi-target deployer for XYY_Mac_Helper.

Solves "Unity MCP breaks after project reopen" cleanly with zero .cs edits:
1. Hot-enables `<unity>/UserSettings/tz-unity-mcp.json` (`autoStartServer` +
   `autoConnectExternalServer`), which Unity's `McpLocalSettings` reloads by mtime
   so an already-open Unity Editor connects automatically within ~4 seconds.
2. Starts `client/dev/tools/unitymcp/Server~/net8/McpServer.dll` via auto-detected
   `dotnet` (`DOTNET_ROLL_FORWARD=Major`) on bridge 47123 / HTTP 47124.
3. Deploys/repairs `tz-unity` MCP client config for ANY target:
   `antigravity`, `cursor`, `codebuddy`, `codex` (chatgpt), `claude`, `all`,
   or any `--custom-json <path>`.
4. Probes `http://127.0.0.1:47124/mcp` directly via HTTP JSON-RPC (`editor_state`)
   until Unity Editor is actually connected and reports live compile state.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from typing import Any, Optional

DEFAULT_SERVER_NAME = "tz-unity"
DEFAULT_BRIDGE_PORT = 47123
DEFAULT_HTTP_PORT = 47124
DEFAULT_DESCRIPTION = "Unity Editor MCP bridge"
DEFAULT_LOG_FILE = "/tmp/tz-unity-mcp.log"
HELPER_PLIST_PATH = os.path.expanduser("~/Library/Preferences/local.tools.xyy-mac-helper.plist")


def _http_url(http_port: int = DEFAULT_HTTP_PORT) -> str:
    return f"http://127.0.0.1:{http_port}/mcp"


# ---------------------------------------------------------------------------
# Workspace & Path Resolution (zero hardcoded personal paths)
# ---------------------------------------------------------------------------

def _load_helper_plist() -> dict[str, Any]:
    if not os.path.isfile(HELPER_PLIST_PATH):
        return {}
    try:
        with open(HELPER_PLIST_PATH, "rb") as f:
            data = plistlib.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def resolve_paths(workspace: str = "", unity_project: str = "") -> dict[str, str]:
    plist = _load_helper_plist()
    unity_dir = (unity_project or "").strip()
    ws_root = (workspace or os.environ.get("XYY_WORKSPACE") or "").strip()

    if not unity_dir:
        raw_u = str(plist.get("xyy.unityProjectPath") or "").strip()
        if raw_u and os.path.isdir(raw_u):
            unity_dir = os.path.normpath(raw_u)

    if not ws_root and unity_dir:
        norm_u = os.path.normpath(unity_dir)
        if os.path.basename(norm_u) == "unity" and os.path.basename(os.path.dirname(norm_u)) == "client":
            ws_root = os.path.dirname(os.path.dirname(norm_u))
        else:
            ws_root = norm_u

    if ws_root and not unity_dir:
        cand = os.path.join(os.path.normpath(ws_root), "client", "unity")
        if os.path.isdir(cand):
            unity_dir = cand

    if ws_root:
        ws_root = os.path.normpath(ws_root)
    if unity_dir:
        unity_dir = os.path.normpath(unity_dir)

    bundled_dll = os.path.join(os.path.dirname(os.path.abspath(__file__)), "server", "McpServer.dll")
    ws_dll = os.path.join(ws_root, "client", "dev", "tools", "unitymcp", "Server~", "net8", "McpServer.dll") if ws_root else ""
    dll_path = bundled_dll if os.path.isfile(bundled_dll) else ws_dll
    server_source = "bundled-ai" if os.path.isfile(bundled_dll) else "workspace"
    settings_path = os.path.join(unity_dir, "UserSettings", "tz-unity-mcp.json") if unity_dir else ""
    pid_file = os.path.join(unity_dir, "Temp", "mcp-server.pid") if unity_dir else "/tmp/tz-unity-mcp.pid"
    unity_bin = str(plist.get("xyy.unityEditorBinary") or "").strip()
    if not unity_bin or not os.path.isfile(unity_bin):
        for cand in ("/Applications/Unity/Unity.app/Contents/MacOS/Unity",):
            if os.path.isfile(cand):
                unity_bin = cand
                break

    return {
        "workspace_root": ws_root,
        "unity_project": unity_dir,
        "unity_editor_binary": unity_bin,
        "server_dll": dll_path,
        "server_source": server_source,
        "local_settings_path": settings_path,
        "pid_file": pid_file,
    }


def find_dotnet_binary() -> Optional[str]:
    home = os.path.expanduser("~")
    candidates = [
        os.path.join(home, ".local", "bin", "dotnet"),
        "/usr/local/share/dotnet/dotnet",
        "/opt/homebrew/bin/dotnet",
        "/usr/local/bin/dotnet",
        os.path.join(home, ".dotnet", "dotnet"),
        shutil.which("dotnet") or "",
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


# ---------------------------------------------------------------------------
# Port, Process & Unity Editor Probes
# ---------------------------------------------------------------------------

def is_port_open(port: int, timeout: float = 0.25) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=timeout):
            return True
    except OSError:
        return False


def find_listening_pids(port: int) -> list[int]:
    try:
        out = subprocess.check_output(
            ["/usr/sbin/lsof", f"-iTCP:{port}", "-sTCP:LISTEN", "-t", "-P", "-n"],
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
        ).decode("utf-8", errors="ignore")
        pids: list[int] = []
        for line in out.splitlines():
            s = line.strip()
            if s.isdigit():
                pid = int(s)
                if pid not in pids:
                    pids.append(pid)
        return pids
    except Exception:
        return []


def is_unity_running(unity_project: str = "") -> bool:
    try:
        out = subprocess.check_output(
            ["/bin/ps", "-axo", "pid=,command="],
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
        ).decode("utf-8", errors="ignore")
        for line in out.splitlines():
            if "/Contents/MacOS/Unity" in line and "-batchmode" not in line:
                if not unity_project or unity_project in line or "-projectpath" not in line.lower():
                    return True
    except Exception:
        pass
    return False


def open_unity_project(unity_project: str, unity_binary: str = "") -> tuple[bool, str]:
    if not unity_project or not os.path.isdir(unity_project):
        return False, f"Unity 工程目录不存在：{unity_project}"
    app_bundle = ""
    if unity_binary and ".app/Contents/MacOS/" in unity_binary:
        app_bundle = unity_binary.split(".app/Contents/MacOS/")[0] + ".app"
    if not app_bundle or not os.path.isdir(app_bundle):
        app_bundle = "/Applications/Unity/Unity.app"
    try:
        if os.path.isdir(app_bundle):
            subprocess.Popen(
                ["/usr/bin/open", "-a", app_bundle, "--args", "-projectPath", unity_project],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            return True, f"已启动 Unity 打开 {unity_project}"
        if unity_binary and os.path.isfile(unity_binary):
            subprocess.Popen(
                [unity_binary, "-projectPath", unity_project],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            return True, f"已启动 Unity 打开 {unity_project}"
    except Exception as exc:
        return False, f"启动 Unity 失败：{exc}"
    return False, "未找到可用的 Unity.app"


# ---------------------------------------------------------------------------
# Unity Local Settings (`UserSettings/tz-unity-mcp.json`)
# ---------------------------------------------------------------------------

def read_local_settings(settings_path: str) -> dict[str, Any]:
    res = {
        "path": settings_path,
        "exists": False,
        "autoStartServer": False,
        "autoConnectExternalServer": False,
    }
    if not settings_path or not os.path.isfile(settings_path):
        return res
    try:
        with open(settings_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            res["exists"] = True
            res["autoStartServer"] = bool(data.get("autoStartServer", False))
            res["autoConnectExternalServer"] = bool(data.get("autoConnectExternalServer", False))
    except Exception:
        pass
    return res


def ensure_local_settings(settings_path: str, auto_start: bool = True, auto_connect: bool = True) -> dict[str, Any]:
    if not settings_path:
        raise RuntimeError("未解析到 Unity 工程路径，无法写入 UserSettings/tz-unity-mcp.json")
    os.makedirs(os.path.dirname(settings_path), exist_ok=True)
    data: dict[str, Any] = {}
    if os.path.isfile(settings_path):
        try:
            with open(settings_path, "r", encoding="utf-8") as f:
                existing = json.load(f)
            if isinstance(existing, dict):
                data = existing
        except Exception:
            data = {}
    changed = (
        bool(data.get("autoStartServer")) != auto_start
        or bool(data.get("autoConnectExternalServer")) != auto_connect
        or not os.path.isfile(settings_path)
    )
    data["autoStartServer"] = auto_start
    data["autoConnectExternalServer"] = auto_connect
    if changed:
        tmp = settings_path + ".tmp"
        with open(tmp, "w", encoding="utf-8", newline="\n") as f:
            f.write(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
        os.replace(tmp, settings_path)
    res = read_local_settings(settings_path)
    res["changed"] = changed
    return res


# ---------------------------------------------------------------------------
# Multi-Target Client Deployment (mirrors McpCodeBuddyDeployment.cs)
# ---------------------------------------------------------------------------

def _deployment_specs() -> dict[str, dict[str, str]]:
    home = os.path.expanduser("~")
    return {
        "antigravity": {
            "id": "antigravity",
            "label": "Antigravity",
            "format": "antigravity_json",
            "path": os.path.join(home, ".gemini", "config", "mcp_config.json"),
        },
        "cursor": {
            "id": "cursor",
            "label": "Cursor",
            "format": "standard_json",
            "path": os.path.join(home, ".cursor", "mcp.json"),
        },
        "codebuddy": {
            "id": "codebuddy",
            "label": "CodeBuddy",
            "format": "standard_json",
            "path": os.path.join(home, ".codebuddy", "mcp.json"),
        },
        "codex": {
            "id": "codex",
            "label": "Codex / ChatGPT",
            "format": "codex_toml",
            "path": os.path.join(home, ".codex", "config.toml"),
        },
        "claude": {
            "id": "claude",
            "label": "Claude Code",
            "format": "claude_json",
            "path": os.path.join(home, ".claude.json"),
        },
    }


def _normalize_target_name(raw: str) -> str:
    k = (raw or "").strip().lower()
    aliases = {
        "agy": "antigravity",
        "chatgpt": "codex",
        "openai": "codex",
        "claude-code": "claude",
        "claudecode": "claude",
    }
    return aliases.get(k, k)


def _atomic_write_with_backup(path: str, content: str) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    if os.path.isfile(path):
        shutil.copy2(path, path + ".bak")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write(content)
    os.replace(tmp, path)


def _is_toml_section_header(line: str) -> bool:
    s = line.strip()
    if len(s) < 3 or not s.startswith("[") or s.startswith("[["):
        return False
    close = s.find("]")
    if close <= 1:
        return False
    tail = s[close + 1 :].strip()
    return not tail or tail.startswith("#")


def _is_toml_key(line: str, key_name: str) -> bool:
    s = line.strip()
    if not s or s.startswith("#") or "=" not in s:
        return False
    key = s.split("=", 1)[0].strip().strip("\"'")
    return key == key_name


def _find_codex_section(lines: list[str], server_name: str) -> int:
    expected = f"mcp_servers.{server_name}"
    for i, raw in enumerate(lines):
        s = raw.strip()
        if not _is_toml_section_header(s):
            continue
        key = s[1 : s.find("]")].replace(" ", "").replace("\t", "")
        if not key.startswith("mcp_servers."):
            continue
        name = key[len("mcp_servers.") :].strip("\"'")
        if name == server_name or key == expected:
            return i
    return -1


def _find_next_toml_section(lines: list[str], start: int) -> int:
    for i in range(start, len(lines)):
        if _is_toml_section_header(lines[i]):
            return i
    return len(lines)


def _build_codex_toml(existing: str, server_name: str, url: str) -> str:
    content = existing or ""
    nl = "\r\n" if "\r\n" in content else "\n"
    lines = content.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    sec = _find_codex_section(lines, server_name)
    url_val = json.dumps(url)
    if sec < 0:
        block = f"[mcp_servers.{server_name}]{nl}url = {url_val}{nl}enabled = true{nl}"
        if not content:
            return block
        if not content.endswith(("\n", "\r")):
            content += nl
        if not content.endswith(nl + nl):
            content += nl
        return content + block

    def set_key(key_name: str, val: str) -> None:
        end = _find_next_toml_section(lines, sec + 1)
        found = False
        idx = sec + 1
        while idx < end:
            if _is_toml_key(lines[idx], key_name):
                if not found:
                    lines[idx] = f"{key_name} = {val}"
                    found = True
                    idx += 1
                else:
                    lines.pop(idx)
                    end -= 1
            else:
                idx += 1
        if not found:
            lines.insert(sec + 1, f"{key_name} = {val}")

    set_key("url", url_val)
    set_key("enabled", "true")
    return nl.join(lines)


def check_target_registered(spec: dict[str, str], url: str, server_name: str = DEFAULT_SERVER_NAME) -> bool:
    path = spec["path"]
    fmt = spec["format"]
    if not os.path.isfile(path):
        return False
    try:
        with open(path, "r", encoding="utf-8") as f:
            content = f.read()
        if not content.strip():
            return False
        if fmt == "codex_toml":
            lines = content.replace("\r\n", "\n").replace("\r", "\n").split("\n")
            sec = _find_codex_section(lines, server_name)
            if sec < 0:
                return False
            end = _find_next_toml_section(lines, sec + 1)
            url_ok = False
            for line in lines[sec + 1 : end]:
                if _is_toml_key(line, "url"):
                    val = line.split("=", 1)[1].split("#", 1)[0].strip()
                    url_ok = val == json.dumps(url)
                elif _is_toml_key(line, "enabled"):
                    val = line.split("=", 1)[1].split("#", 1)[0].strip().lower()
                    if val == "false":
                        return False
            return url_ok

        root = json.loads(content)
        srv = (root.get("mcpServers") or {}).get(server_name)
        if not isinstance(srv, dict):
            return False
        cfg_url = srv.get("url") or srv.get("serverUrl")
        return cfg_url == url and srv.get("disabled") is not True
    except Exception:
        return False


def deploy_target(spec: dict[str, str], url: str, server_name: str = DEFAULT_SERVER_NAME) -> dict[str, Any]:
    path = spec["path"]
    fmt = spec["format"]
    existing = ""
    if os.path.isfile(path):
        with open(path, "r", encoding="utf-8") as f:
            existing = f.read()

    if fmt == "codex_toml":
        out_text = _build_codex_toml(existing, server_name, url)
    else:
        if existing.strip():
            try:
                root = json.loads(existing)
                if not isinstance(root, dict):
                    raise ValueError("JSON root must be an object")
            except Exception as exc:
                raise RuntimeError(f"现有配置文件 JSON 语法无效，拒绝覆盖：{path} ({exc})")
        else:
            root = {}
        servers = root.get("mcpServers")
        if not isinstance(servers, dict):
            servers = {}
            root["mcpServers"] = servers
        srv = servers.get(server_name)
        if not isinstance(srv, dict):
            srv = {}
            servers[server_name] = srv

        if fmt == "antigravity_json":
            for obsolete in ("type", "description", "serverUrl"):
                srv.pop(obsolete, None)
            srv["url"] = url
            srv["disabled"] = False
        elif fmt == "claude_json":
            srv["type"] = "http"
            srv["url"] = url
            srv.pop("disabled", None)
        else:
            srv["type"] = "http"
            srv["url"] = url
            srv["disabled"] = False
            srv["description"] = DEFAULT_DESCRIPTION
        out_text = json.dumps(root, ensure_ascii=False, indent=2) + "\n"

    _atomic_write_with_backup(path, out_text)
    return {
        "id": spec["id"],
        "label": spec["label"],
        "path": path,
        "registered": True,
    }


def list_deployments(url: str) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    for spec in _deployment_specs().values():
        items.append({
            "id": spec["id"],
            "label": spec["label"],
            "path": spec["path"],
            "config_exists": os.path.isfile(spec["path"]),
            "registered": check_target_registered(spec, url),
        })
    return items


# ---------------------------------------------------------------------------
# Live MCP HTTP Probe (`editor_state`)
# ---------------------------------------------------------------------------

def probe_health_http(http_port: int = DEFAULT_HTTP_PORT, timeout: float = 1.5) -> Optional[dict[str, Any]]:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{http_port}/health", method="GET")
        with opener.open(req, timeout=timeout) as resp:
            if resp.status == 200:
                data = json.loads(resp.read().decode("utf-8", errors="replace"))
                if isinstance(data, dict) and data.get("server_ok"):
                    return data
    except Exception:
        pass
    return None


def probe_mcp_http(http_port: int = DEFAULT_HTTP_PORT, timeout: float = 3.0) -> dict[str, Any]:
    url = _http_url(http_port)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    health = probe_health_http(http_port, timeout=min(timeout, 1.5))
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
    }

    def post(payload: dict[str, Any], sid: Optional[str] = None) -> tuple[Optional[str], dict[str, Any]]:
        hdrs = dict(headers)
        if sid:
            hdrs["Mcp-Session-Id"] = sid
        req = urllib.request.Request(
            url,
            data=json.dumps(payload).encode("utf-8"),
            headers=hdrs,
            method="POST",
        )
        with opener.open(req, timeout=timeout) as resp:
            new_sid = resp.headers.get("Mcp-Session-Id") or sid
            raw = resp.read().decode("utf-8", errors="replace").strip()
            # Handle both plain JSON and SSE `data: {...}` framing
            if raw.startswith("event:") or raw.startswith("data:"):
                for ln in raw.splitlines():
                    if ln.startswith("data:"):
                        cand = ln[5:].strip()
                        if cand.startswith("{"):
                            raw = cand
                            break
            return new_sid, json.loads(raw)

    result: dict[str, Any] = {
        "http_ok": bool(health),
        "server_name": str((health or {}).get("server_name") or ""),
        "server_version": str((health or {}).get("server_version") or ""),
        "tool_count": int((health or {}).get("tool_count") or 0),
        "sse_clients": int((health or {}).get("sse_clients") or 0),
        "health_endpoint": bool(health),
        "editor_connected": False,
        "is_compiling": False,
        "is_updating": False,
        "ready_for_tools": False,
        "error": "",
    }
    if health and not health.get("unity_connected"):
        result["error"] = "Unity Editor is not connected (via /health)"
        return result
    try:
        sid, init_resp = post({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "xyy-mac-helper", "version": "1.0"},
            },
        })
        sinfo = (init_resp.get("result") or {}).get("serverInfo") or {}
        result["http_ok"] = True
        result["server_name"] = str(sinfo.get("name") or "")
        result["server_version"] = str(sinfo.get("version") or "")

        _, call_resp = post({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {"name": "editor_state", "arguments": {}},
        }, sid=sid)

        if "error" in call_resp:
            result["error"] = str((call_resp["error"] or {}).get("message") or call_resp["error"])
            return result

        res_obj = call_resp.get("result") or {}
        is_err = bool(res_obj.get("isError", False))
        content = res_obj.get("content") or []
        text_payload = ""
        if isinstance(content, list) and content and isinstance(content[0], dict):
            text_payload = str(content[0].get("text") or "")

        if is_err or "not connected" in text_payload.lower():
            result["error"] = text_payload or "Unity Editor is not connected"
            return result

        # Unwrap nested Unity MCP envelope: {"success":true,"content":"{\"success\":true,\"data\":{...}}"}
        inner_data: dict[str, Any] = {}
        try:
            outer = json.loads(text_payload)
            if isinstance(outer, dict):
                if outer.get("success") is False:
                    result["error"] = str(outer.get("error") or outer.get("message") or text_payload)
                    return result
                nested = outer.get("content")
                if isinstance(nested, str) and nested.strip().startswith("{"):
                    inner = json.loads(nested)
                    if isinstance(inner, dict):
                        inner_data = inner.get("data") if isinstance(inner.get("data"), dict) else inner
                elif isinstance(outer.get("data"), dict):
                    inner_data = outer["data"]
        except Exception:
            pass

        result["editor_connected"] = True
        result["is_compiling"] = bool(inner_data.get("is_compiling", False))
        result["is_updating"] = bool(inner_data.get("is_updating", False))
        result["ready_for_tools"] = bool(inner_data.get("ready_for_tools", not result["is_compiling"]))
        return result
    except Exception as exc:
        result["error"] = str(exc)
        return result


# ---------------------------------------------------------------------------
# Server Start / Stop
# ---------------------------------------------------------------------------

def start_mcp_server(
    paths: dict[str, str],
    bridge_port: int = DEFAULT_BRIDGE_PORT,
    http_port: int = DEFAULT_HTTP_PORT,
    wait_listen_sec: float = 8.0,
) -> tuple[bool, str, Optional[int]]:
    if is_port_open(bridge_port) and is_port_open(http_port):
        pids = find_listening_pids(http_port) or find_listening_pids(bridge_port)
        return True, "McpServer 已在运行", pids[0] if pids else None

    dll = paths["server_dll"]
    if not dll or not os.path.isfile(dll):
        return False, f"未找到 McpServer.dll：{dll or '（未配置工作区）'}", None

    dotnet = find_dotnet_binary()
    if not dotnet:
        return False, "未找到 dotnet 可执行文件，请先安装 .NET 8+ SDK", None

    pid_file = paths["pid_file"]
    os.makedirs(os.path.dirname(pid_file), exist_ok=True)

    env = os.environ.copy()
    env["DOTNET_ROLL_FORWARD"] = "Major"
    env["TZ_UNITY_MCP_PID_FILE"] = pid_file
    if os.path.isdir("/usr/local/share/dotnet") and not env.get("DOTNET_ROOT"):
        env["DOTNET_ROOT"] = "/usr/local/share/dotnet"

    log_fh = open(DEFAULT_LOG_FILE, "ab")
    try:
        proc = subprocess.Popen(
            [dotnet, "exec", dll, "--bridge-port", str(bridge_port), "--http-port", str(http_port)],
            cwd=os.path.dirname(dll),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log_fh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
    finally:
        log_fh.close()

    deadline = time.monotonic() + max(1.0, wait_listen_sec)
    while time.monotonic() < deadline:
        if is_port_open(bridge_port) and is_port_open(http_port):
            pids = find_listening_pids(http_port) or find_listening_pids(bridge_port)
            return True, f"McpServer 已启动 (PID {pids[0] if pids else proc.pid})", pids[0] if pids else proc.pid
        if proc.poll() is not None:
            tail = ""
            try:
                with open(DEFAULT_LOG_FILE, "r", encoding="utf-8", errors="replace") as lf:
                    tail = "".join(lf.readlines()[-12:]).strip()
            except Exception:
                pass
            return False, f"McpServer 启动后立即退出 (code={proc.returncode})：{tail}", None
        time.sleep(0.2)

    return False, f"等待 McpServer 监听 {bridge_port}/{http_port} 超时（详见 {DEFAULT_LOG_FILE}）", None


def stop_mcp_server(
    paths: dict[str, str],
    bridge_port: int = DEFAULT_BRIDGE_PORT,
    http_port: int = DEFAULT_HTTP_PORT,
) -> dict[str, Any]:
    pids: set[int] = set(find_listening_pids(bridge_port)) | set(find_listening_pids(http_port))
    pid_file = paths["pid_file"]
    if pid_file and os.path.isfile(pid_file):
        try:
            raw = open(pid_file, "r", encoding="utf-8").read().strip()
            if raw.isdigit():
                pids.add(int(raw))
        except Exception:
            pass

    stopped: list[int] = []
    for pid in sorted(pids):
        try:
            os.kill(pid, signal.SIGTERM)
            stopped.append(pid)
        except ProcessLookupError:
            pass
        except Exception:
            pass

    deadline = time.monotonic() + 4.0
    while time.monotonic() < deadline and (is_port_open(bridge_port) or is_port_open(http_port)):
        time.sleep(0.15)

    if is_port_open(bridge_port) or is_port_open(http_port):
        for pid in set(find_listening_pids(bridge_port)) | set(find_listening_pids(http_port)):
            try:
                os.kill(pid, signal.SIGKILL)
            except Exception:
                pass
        time.sleep(0.2)

    if pid_file and os.path.isfile(pid_file):
        try:
            os.remove(pid_file)
        except OSError:
            pass

    still_up = is_port_open(bridge_port) or is_port_open(http_port)
    return {
        "success": not still_up,
        "stopped_pids": stopped,
        "message": "McpServer 已停止" if not still_up else "停止 McpServer 失败，端口仍被占用",
    }


# ---------------------------------------------------------------------------
# High-Level Operations
# ---------------------------------------------------------------------------

def op_status(
    workspace: str = "",
    unity_project: str = "",
    bridge_port: int = DEFAULT_BRIDGE_PORT,
    http_port: int = DEFAULT_HTTP_PORT,
) -> dict[str, Any]:
    paths = resolve_paths(workspace, unity_project)
    url = _http_url(http_port)
    bridge_up = is_port_open(bridge_port)
    http_up = is_port_open(http_port)
    pids = find_listening_pids(http_port) or find_listening_pids(bridge_port)
    probe = probe_mcp_http(http_port) if http_up else {
        "http_ok": False,
        "server_name": "",
        "server_version": "",
        "editor_connected": False,
        "is_compiling": False,
        "is_updating": False,
        "ready_for_tools": False,
        "error": "McpServer 未启动",
    }
    return {
        "success": True,
        "workspace_root": paths["workspace_root"],
        "unity_project": paths["unity_project"],
        "server_dll_exists": bool(paths["server_dll"] and os.path.isfile(paths["server_dll"])),
        "dotnet_path": find_dotnet_binary() or "",
        "bridge_port": bridge_port,
        "http_port": http_port,
        "http_url": url,
        "unity_running": is_unity_running(paths["unity_project"]),
        "server_running": bridge_up and http_up,
        "server_pid": pids[0] if pids else 0,
        "editor_connected": bool(probe["editor_connected"]),
        "is_compiling": bool(probe["is_compiling"]),
        "ready_for_tools": bool(probe["ready_for_tools"]),
        "probe_error": str(probe["error"]),
        "local_settings": read_local_settings(paths["local_settings_path"]),
        "deployments": list_deployments(url),
    }


def _resolve_requested_targets(raw_targets: list[str], custom_json: str = "") -> list[dict[str, str]]:
    specs = _deployment_specs()
    chosen: list[dict[str, str]] = []
    seen: set[str] = set()
    for item in raw_targets:
        for tok in re.split(r"[,;\s]+", item or ""):
            norm = _normalize_target_name(tok)
            if not norm:
                continue
            if norm == "all":
                for sp in specs.values():
                    if sp["id"] not in seen:
                        seen.add(sp["id"])
                        chosen.append(sp)
            elif norm in specs:
                if norm not in seen:
                    seen.add(norm)
                    chosen.append(specs[norm])
            else:
                raise RuntimeError(f"不支持的部署目标：{tok}（可选：{', '.join(specs.keys())}, all）")
    if custom_json and custom_json.strip():
        abs_custom = os.path.abspath(os.path.expanduser(custom_json.strip()))
        chosen.append({
            "id": "custom",
            "label": os.path.basename(abs_custom),
            "format": "standard_json",
            "path": abs_custom,
        })
    return chosen


def op_deploy(
    targets: list[str],
    custom_json: str = "",
    http_port: int = DEFAULT_HTTP_PORT,
) -> dict[str, Any]:
    url = _http_url(http_port)
    chosen = _resolve_requested_targets(targets, custom_json=custom_json)
    if not chosen:
        raise RuntimeError("请至少指定一个部署目标（如 antigravity / cursor / codebuddy / codex / claude / all）")
    deployed = [deploy_target(spec, url) for spec in chosen]
    labels = ", ".join(d["label"] for d in deployed)
    return {
        "success": True,
        "http_url": url,
        "deployed": deployed,
        "deployments": list_deployments(url),
        "message": f"已部署 tz-unity MCP 至：{labels}",
    }


def op_ensure(
    workspace: str = "",
    unity_project: str = "",
    targets: Optional[list[str]] = None,
    custom_json: str = "",
    open_unity: bool = False,
    enable_auto_config: bool = True,
    wait_sec: float = 12.0,
    bridge_port: int = DEFAULT_BRIDGE_PORT,
    http_port: int = DEFAULT_HTTP_PORT,
) -> dict[str, Any]:
    paths = resolve_paths(workspace, unity_project)
    url = _http_url(http_port)
    actions: list[str] = []

    # 1. Enable UserSettings/tz-unity-mcp.json so running Unity auto-connects within ~4s and future reopens auto-start
    local_cfg = read_local_settings(paths["local_settings_path"])
    if enable_auto_config and paths["local_settings_path"]:
        local_cfg = ensure_local_settings(paths["local_settings_path"], auto_start=True, auto_connect=True)
        if local_cfg.get("changed"):
            actions.append("已开启 UserSettings/tz-unity-mcp.json 自启与自连")

    # 2. Deploy requested targets (if any)
    deployed: list[dict[str, Any]] = []
    if targets or custom_json:
        chosen = _resolve_requested_targets(targets or [], custom_json=custom_json)
        for spec in chosen:
            deployed.append(deploy_target(spec, url))
        if deployed:
            actions.append("已写入 MCP 配置：" + ", ".join(d["label"] for d in deployed))

    # 3. Optionally open Unity if requested and not running
    unity_up = is_unity_running(paths["unity_project"])
    if open_unity and not unity_up:
        u_ok, u_msg = open_unity_project(paths["unity_project"], paths["unity_editor_binary"])
        actions.append(u_msg)
        if u_ok:
            unity_up = True

    # 4. Ensure McpServer.dll is listening on bridge/http ports
    srv_ok, srv_msg, srv_pid = start_mcp_server(paths, bridge_port=bridge_port, http_port=http_port)
    actions.append(srv_msg)
    if not srv_ok:
        st = op_status(workspace, unity_project, bridge_port, http_port)
        return {
            **st,
            "success": False,
            "actions": actions,
            "deployed": deployed,
            "message": srv_msg,
            "error": srv_msg,
        }

    # 5. Wait for Unity Editor to connect over WebSocket (BackgroundBridgeDiscovery polls every 4s)
    probe = probe_mcp_http(http_port)
    if not probe["editor_connected"] and unity_up and wait_sec > 0:
        deadline = time.monotonic() + wait_sec
        while time.monotonic() < deadline:
            time.sleep(0.8)
            probe = probe_mcp_http(http_port)
            if probe["editor_connected"]:
                break

    st = op_status(workspace, unity_project, bridge_port, http_port)
    st["actions"] = actions
    st["deployed"] = deployed
    st["server_pid"] = srv_pid or st.get("server_pid", 0)

    if st["editor_connected"]:
        if st["is_compiling"]:
            msg = "Unity MCP 已连上（Unity 正在编译中，编译结束后即可调用工具）"
        else:
            msg = "Unity MCP 已就绪（服务在线 · Unity Editor 已连接）"
        st["success"] = True
        st["message"] = msg
        return st

    if not st["unity_running"]:
        st["success"] = True
        st["message"] = "McpServer 已启动且工程自连已开启；当前未检测到 Unity Editor 运行，打开工程后将自动连上"
        return st

    hint = (
        "McpServer 已启动且已开启自连，但等待 "
        f"{int(wait_sec)}s 后 Unity Editor 尚未连上。"
        "可能原因：Unity 正在初始导入/编译，或你在本次 Unity 会话中手动点过「停止」（切回 Unity 触发一次编译或点一次连接即可恢复）。"
    )
    st["success"] = False
    st["message"] = hint
    st["error"] = hint
    return st


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------

def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="XYY_Mac_Helper Unity MCP bridge & multi-target deployer")
    parser.add_argument("--workspace", default="")
    parser.add_argument("--unity-project", default="")
    parser.add_argument("--bridge-port", type=int, default=DEFAULT_BRIDGE_PORT)
    parser.add_argument("--http-port", type=int, default=DEFAULT_HTTP_PORT)

    sub = parser.add_subparsers(dest="cmd", required=True)

    p_st = sub.add_parser("status")
    p_st.add_argument("--json", action="store_true")

    p_en = sub.add_parser("ensure")
    p_en.add_argument("--targets", action="append", default=[], help="antigravity,cursor,codebuddy,codex,claude,all")
    p_en.add_argument("--custom-json", default="", help="Optional custom JSON MCP config path")
    p_en.add_argument("--open-unity", action="store_true")
    p_en.add_argument("--no-auto-config", action="store_true")
    p_en.add_argument("--wait-sec", type=float, default=12.0)
    p_en.add_argument("--json", action="store_true")

    p_dp = sub.add_parser("deploy")
    p_dp.add_argument("--targets", action="append", default=[], required=True)
    p_dp.add_argument("--custom-json", default="")
    p_dp.add_argument("--json", action="store_true")

    p_sp = sub.add_parser("stop")
    p_sp.add_argument("--json", action="store_true")

    p_rs = sub.add_parser("restart")
    p_rs.add_argument("--targets", action="append", default=[])
    p_rs.add_argument("--custom-json", default="")
    p_rs.add_argument("--wait-sec", type=float, default=12.0)
    p_rs.add_argument("--json", action="store_true")

    p_doc = sub.add_parser("doctor")
    p_doc.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    try:
        if args.cmd == "status":
            res = op_status(args.workspace, args.unity_project, args.bridge_port, args.http_port)
        elif args.cmd == "doctor":
            paths = resolve_paths(args.workspace, args.unity_project)
            st = op_status(args.workspace, args.unity_project, args.bridge_port, args.http_port)
            health = probe_health_http(args.http_port) if st["server_running"] else None
            tools_registered: list[str] = []
            if st["server_running"]:
                try:
                    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                    req = urllib.request.Request(
                        _http_url(args.http_port),
                        data=json.dumps({"jsonrpc": "2.0", "id": 99, "method": "tools/list"}).encode("utf-8"),
                        headers={"Content-Type": "application/json"},
                        method="POST",
                    )
                    with opener.open(req, timeout=2.0) as resp:
                        tl = json.loads(resp.read().decode("utf-8", errors="replace"))
                        tools_registered = [t.get("name", "") for t in (tl.get("result") or {}).get("tools") or []]
                except Exception:
                    pass
            expected_ai = ["batch_execute", "timeline_export", "mcp_verify_refresh", "bt_outline_compact", "asset_inspect", "timeline_patch"]
            res = {
                **st,
                "server_source": paths.get("server_source", ""),
                "server_dll": paths.get("server_dll", ""),
                "health": health,
                "ai_enhanced_server": bool(health and "mac-ai" in str(health.get("server_version", ""))),
                "registered_tool_count": len(tools_registered),
                "ai_tools_present": [t for t in expected_ai if t in tools_registered],
                "ai_tools_missing": [t for t in expected_ai if t not in tools_registered],
            }
        elif args.cmd == "ensure":
            res = op_ensure(
                workspace=args.workspace,
                unity_project=args.unity_project,
                targets=args.targets,
                custom_json=args.custom_json,
                open_unity=args.open_unity,
                enable_auto_config=not args.no_auto_config,
                wait_sec=args.wait_sec,
                bridge_port=args.bridge_port,
                http_port=args.http_port,
            )
        elif args.cmd == "deploy":
            res = op_deploy(args.targets, custom_json=args.custom_json, http_port=args.http_port)
        elif args.cmd == "stop":
            paths = resolve_paths(args.workspace, args.unity_project)
            res = stop_mcp_server(paths, args.bridge_port, args.http_port)
        elif args.cmd == "restart":
            paths = resolve_paths(args.workspace, args.unity_project)
            stop_mcp_server(paths, args.bridge_port, args.http_port)
            res = op_ensure(
                workspace=args.workspace,
                unity_project=args.unity_project,
                targets=args.targets,
                custom_json=args.custom_json,
                wait_sec=args.wait_sec,
                bridge_port=args.bridge_port,
                http_port=args.http_port,
            )
        else:
            raise RuntimeError(f"Unknown subcommand: {args.cmd}")

        sys.stdout.write(json.dumps(res, ensure_ascii=False, indent=None if args.json else 2) + "\n")
        sys.stdout.flush()
        return 0 if res.get("success", True) else 1
    except Exception as exc:
        err = {"success": False, "error": str(exc), "message": str(exc)}
        sys.stdout.write(json.dumps(err, ensure_ascii=False) + "\n")
        sys.stdout.flush()
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
