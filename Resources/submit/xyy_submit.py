#!/usr/bin/env python3
"""
Mac-native Perforce SubmitTool backend for projectxyy (XYY_Mac_Helper + CLI).

Pure Python 3.9+ stdlib implementation calling native `p4 -Mj -ztag -C utf8`
and CheckServer REST API (wire-compatible with Windows `p4_tool` and
`specs/checked-submit-consistency-guard.md`), with all backups and custom
presets stored cleanly under ~/Library/Application Support/XYY_Mac_Helper/.
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from typing import Any, Callable, Iterator, Optional

_RESOURCES_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _RESOURCES_DIR not in sys.path:
    sys.path.insert(0, _RESOURCES_DIR)
import p4_helper
try:
    import agent_event_log
except Exception:
    agent_event_log = None


SUBMIT_TOOL_TAG = "[Submit By SubmitTool]"

APP_SUPPORT_DIR = os.path.expanduser("~/Library/Application Support/XYY_Mac_Helper")
BACKUP_ROOT_DIR = os.path.join(APP_SUPPORT_DIR, "submit_backups")
CUSTOM_PRESET_PATH = os.path.join(APP_SUPPORT_DIR, "submit_reconcile_custom.json")
LOCAL_SUBMIT_CONFIG_PATH = os.path.join(APP_SUPPORT_DIR, "submit_config.json")


def resolve_submit_workspace(
    candidate: str = "",
    port: Optional[str] = None,
    user: Optional[str] = None,
    client: Optional[str] = None,
) -> str:
    """Resolve P4 workspace root from explicit arg, env, or `p4 info` clientRoot."""
    for raw in (candidate, os.environ.get("XYY_WORKSPACE", "")):
        p = os.path.normpath((raw or "").strip()) if (raw or "").strip() else ""
        if p and os.path.isdir(p):
            return p
    try:
        cfg = p4_helper.resolve_p4_config(port=port, user=user, client=client)
        env = p4_helper.build_p4_env(
            port=cfg["port"],
            user=cfg["user"],
            client=cfg["client"],
            password=cfg["password"],
            binary=cfg["binary"],
        )
        cmd = [cfg["binary"]] + p4_helper.global_p4_flags(cfg["port"], cfg["user"], cfg["client"]) + ["info"]
        out = subprocess.check_output(
            cmd,
            env=env,
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
        ).decode("utf-8", errors="replace")
        for line in out.splitlines():
            if line.lower().startswith("client root:"):
                cr = line.split(":", 1)[1].strip()
                if cr and os.path.isdir(cr):
                    return os.path.normpath(cr)
    except Exception:
        pass
    return os.getcwd()


def _load_workspace_submit_defaults(workspace: str) -> dict[str, str]:
    """Read CheckServer URL, API key, and Jenkins URL dynamically from local P4 workspace or env."""
    cfg = {
        "check_server_url": (os.environ.get("P4_CHECK_SERVER_URL") or "").strip(),
        "api_key": (os.environ.get("P4_CHECK_SERVER_API_KEY") or "").strip(),
        "jenkins_url": (os.environ.get("P4_JENKINS_URL") or "").strip(),
    }

    if os.path.isfile(LOCAL_SUBMIT_CONFIG_PATH):
        try:
            with open(LOCAL_SUBMIT_CONFIG_PATH, "r", encoding="utf-8") as f:
                loc = json.load(f)
            if isinstance(loc, dict):
                for k in ("check_server_url", "api_key", "jenkins_url"):
                    if not cfg[k] and loc.get(k):
                        cfg[k] = str(loc[k]).strip()
        except Exception:
            pass

    if workspace:
        envs_json = os.path.join(workspace, "client/dev/tools/p4_tool/dist/p4_server_envs.json")
        if not cfg["check_server_url"] and os.path.isfile(envs_json):
            try:
                with open(envs_json, "r", encoding="utf-8") as f:
                    data = json.load(f)
                envs = data.get("envs") if isinstance(data, dict) else data
                if isinstance(envs, list) and envs and isinstance(envs[0], dict):
                    cfg["check_server_url"] = str(envs[0].get("check_server_url", "")).strip()
            except Exception:
                pass

        tools_core = os.path.join(workspace, "client/dev/tools/p4_tool/src/p4_tool/client/ToolsCore.py")
        if os.path.isfile(tools_core):
            try:
                with open(tools_core, "r", encoding="utf-8", errors="ignore") as f:
                    head_text = f.read(8192)
                for var, key in (
                    ("DEFAULT_CHECK_SERVER_URL", "check_server_url"),
                    ("DEFAULT_CHECK_SERVER_API_KEY", "api_key"),
                    ("JENKINS_URL", "jenkins_url"),
                ):
                    if not cfg[key]:
                        m = re.search(rf'^{var}\s*=\s*["\']([^"\']+)["\']', head_text, re.MULTILINE)
                        if m:
                            cfg[key] = m.group(1).strip()
            except Exception:
                pass

    return cfg

BUILTIN_RECONCILE_PRESETS = [
    {
        "name": "仅 Unity 工程（Datas / Scripts / Packages）",
        "descriptionTemplate": "更新 Unity 资产与脚本",
        "include_paths": [
            "client/unity/Assets/datas/...",
            "client/unity/Assets/design/...",
            "client/unity/Assets/Editor/...",
            "client/unity/Assets/Packages/...",
            "client/unity/Assets/scripts/...",
            "client/unity/ProjectSettings/...",
        ],
    },
    {
        "name": "仅策划表（Excel / Rule / BinToolsConfig）",
        "descriptionTemplate": "更新策划配置表",
        "include_paths": [
            "client/dev/design/original_excel/...",
            "client/dev/design/excel/...",
            "client/dev/design/output/rule/...",
            "client/dev/design/tools/BinToolsConfig/...",
        ],
    },
]

DEFAULT_RULES_FALLBACK: dict[str, Any] = {
    "local_rules": [],
    "server_rules": [],
    "auto_submit_rules": [],
    "conflict_rules": [
        {
            "check_name": "Excel提交互斥检查",
            "trigger": {
                "include_paths": ["/client/dev/design/excel/**"],
                "exclude_paths": [],
                "extensions": [".xlsx", ".xls", ".xlsm"],
            },
            "forbidden": {
                "include_paths": ["/client/unity/Assets/design/public_output/bin_data/**"],
                "exclude_paths": [],
                "extensions": [],
            },
        }
    ],
}

# Files that should never be casually submitted by designers unless explicitly included
LOCAL_BINARY_ARTIFACTS = {
    "data.bytes",
    "lan_chinese.bytes",
    "lan_english.bytes",
}

CHUNK_SIZE = 50
MAX_ARG_BYTES = 5500


# ---------------------------------------------------------------------------
# Stream Event Emitter & Cancel Fence
# ---------------------------------------------------------------------------

class EventEmitter:
    def __init__(self, stream: bool = False, agent_action: str = ""):
        self.stream = stream
        self.agent_action = agent_action
        self._agent_result_emitted = False
        self._lock = threading.Lock()
        self.logs: list[str] = []

    def emit(self, event: str, **payload: Any) -> None:
        if agent_event_log is not None:
            if event == "log":
                agent_event_log.emit_agent_event(
                    module="submit",
                    action=self.agent_action or "submit",
                    event="log",
                    level=str(payload.get("level") or "INFO"),
                    message=str(payload.get("message") or ""),
                )
            elif event == "result":
                self._agent_result_emitted = True
                ok = payload.get("success")
                msg = str(payload.get("message") or payload.get("error") or ("执行完成" if ok else "执行失败"))
                agent_event_log.emit_agent_event(
                    module="submit",
                    action=self.agent_action or "submit",
                    event="result",
                    level="OK" if ok else "FAIL",
                    message=msg,
                    success=ok,
                )
        if self.stream:
            obj = {"event": event, **payload}
            line = json.dumps(obj, ensure_ascii=False)
            with self._lock:
                sys.stdout.write(line + "\n")
                sys.stdout.flush()
        elif event == "log":
            msg = str(payload.get("message", ""))
            if msg:
                with self._lock:
                    self.logs.append(msg)

    def log(self, level: str, message: str) -> None:
        self.emit("log", level=level, message=message, ts=time.strftime("%H:%M:%S"))


class SubmitControlFence:
    """Thread-safe commit fence matching p4_tool `submit_control.py`."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cancel_requested = False
        self._committed = False
        self._active_task_id: Optional[str] = None
        self._on_cancel_cb: Optional[Callable[[], None]] = None

    def set_task_id(self, task_id: Optional[str]) -> None:
        with self._lock:
            self._active_task_id = task_id

    def get_task_id(self) -> Optional[str]:
        with self._lock:
            return self._active_task_id

    def set_cancel_callback(self, cb: Optional[Callable[[], None]]) -> None:
        with self._lock:
            self._on_cancel_cb = cb

    def request_cancel(self) -> bool:
        cb = None
        with self._lock:
            if self._committed:
                return False
            self._cancel_requested = True
            cb = self._on_cancel_cb
        if cb:
            try:
                cb()
            except Exception:
                pass
        return True

    def is_cancel_requested(self) -> bool:
        with self._lock:
            return self._cancel_requested

    def enter_commit(self) -> bool:
        with self._lock:
            if self._cancel_requested:
                return False
            self._committed = True
            return True

    def is_committed(self) -> bool:
        with self._lock:
            return self._committed


def start_stdin_control_listener(fence: SubmitControlFence, emitter: EventEmitter) -> None:
    """Listen on stdin for JSON command lines like `{"action": "cancel"}`."""
    if sys.stdin is None or sys.stdin.closed:
        return
    try:
        if sys.stdin.isatty():
            return
    except Exception:
        return

    def _loop() -> None:
        try:
            while True:
                line = sys.stdin.readline()
                if not line:
                    break
                text = line.strip()
                if not text:
                    continue
                try:
                    cmd = json.loads(text)
                except Exception:
                    continue
                if isinstance(cmd, dict) and cmd.get("action") == "cancel":
                    accepted = fence.request_cancel()
                    if accepted:
                        emitter.log("WARN", "收到取消请求，正在中止检查…")
                    else:
                        emitter.log("WARN", "已进入不可回退的提交阶段，无法取消")
        except Exception:
            pass

    t = threading.Thread(target=_loop, daemon=True)
    t.start()


# ---------------------------------------------------------------------------
# P4 CLI Wrapper (Zero dependencies, UTF-8 / Chinese-path safe)
# ---------------------------------------------------------------------------

def _extended_path_env() -> dict[str, str]:
    cfg = p4_helper.resolve_p4_config()
    return p4_helper.build_p4_env(
        port=cfg["port"],
        user=cfg["user"],
        client=cfg["client"],
        password=cfg["password"],
        binary=cfg["binary"],
    )


def find_p4_binary() -> str:
    return p4_helper.find_p4_binary()


class P4Error(RuntimeError):
    pass


@dataclass
class P4Runner:
    workspace: str = ""
    p4port: Optional[str] = None
    p4user: Optional[str] = None
    p4client: Optional[str] = None
    p4password: Optional[str] = None
    p4bin: str = ""
    env: dict[str, str] = field(default_factory=dict)

    def __post_init__(self) -> None:
        cfg = p4_helper.resolve_p4_config(
            port=self.p4port,
            user=self.p4user,
            client=self.p4client,
            password=self.p4password,
            binary=self.p4bin or None,
        )
        self.p4bin = cfg["binary"]
        self.p4port = cfg["port"] or None
        self.p4user = cfg["user"] or None
        self.p4client = cfg["client"] or None
        self.p4password = cfg["password"] or None
        self.env = p4_helper.build_p4_env(
            base_env=self.env or None,
            port=self.p4port or "",
            user=self.p4user or "",
            client=self.p4client or "",
            password=self.p4password or "",
            binary=self.p4bin,
        )

    def _try_auto_login(self) -> bool:
        if not self.p4password:
            return False
        ok, _ = p4_helper.try_auto_login(
            binary=self.p4bin,
            env=self.env,
            port=self.p4port or "",
            user=self.p4user or "",
            password=self.p4password,
            workspace=self.workspace,
        )
        return ok

    def _base_cmd(self, json_mode: bool = True, ztag: bool = True) -> list[str]:
        cmd = [self.p4bin]
        if json_mode:
            cmd.append("-Mj")
        if ztag:
            cmd.append("-ztag")
        cmd.extend(["-C", "utf8"])
        if self.p4port:
            cmd.extend(["-p", self.p4port])
        if self.p4user:
            cmd.extend(["-u", self.p4user])
        if self.p4client:
            cmd.extend(["-c", self.p4client])
        return cmd

    def run_json(
        self,
        args: list[str],
        arg_file_lines: Optional[list[str]] = None,
        timeout: Optional[int] = 60,
        allow_fail: bool = False,
        _retried_auth: bool = False,
    ) -> list[dict[str, Any]]:
        tmp_path: Optional[str] = None
        try:
            cmd = self._base_cmd(json_mode=True, ztag=True)
            if arg_file_lines is not None:
                fd, tmp_path = tempfile.mkstemp(prefix="xyy_p4_args_", suffix=".txt")
                with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
                    for item in arg_file_lines:
                        f.write(item + "\n")
                cmd.extend(["-x", tmp_path])
            cmd.extend(args)

            proc = subprocess.run(
                cmd,
                cwd=self.workspace if os.path.isdir(self.workspace) else None,
                env=self.env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=timeout,
            )
            out_txt = proc.stdout.decode("utf-8", errors="replace")
            err_txt = proc.stderr.decode("utf-8", errors="replace").strip()

            records: list[dict[str, Any]] = []
            text_errors: list[str] = []
            for raw_line in out_txt.splitlines():
                s = raw_line.strip()
                if not s:
                    continue
                if s.startswith("{"):
                    try:
                        obj = json.loads(s)
                        if isinstance(obj, dict):
                            records.append(obj)
                            continue
                    except Exception:
                        pass
                text_errors.append(s)

            if proc.returncode != 0:
                msg_parts = []
                for rec in records:
                    if rec.get("severity", 0) >= 3 and rec.get("data"):
                        msg_parts.append(str(rec["data"]).strip())
                if err_txt:
                    msg_parts.append(err_txt)
                if text_errors:
                    msg_parts.extend(text_errors[:5])
                joined_err = "\n".join(msg_parts)
                if not _retried_auth and self.p4password and p4_helper.is_p4_auth_error(joined_err):
                    if self._try_auto_login():
                        return self.run_json(
                            args,
                            arg_file_lines=arg_file_lines,
                            timeout=timeout,
                            allow_fail=allow_fail,
                            _retried_auth=True,
                        )
                if not allow_fail:
                    raise P4Error(joined_err or f"p4 {args[0]} exit={proc.returncode}")

            return records
        finally:
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass

    def run_json_stream(
        self,
        args: list[str],
        arg_file_lines: Optional[list[str]] = None,
        _retried_auth: bool = False,
    ) -> Iterator[dict[str, Any]]:
        """Stream `p4 -Mj -ztag` records line-by-line with no wall-clock timeout."""
        tmp_path: Optional[str] = None
        proc: Optional[subprocess.Popen[bytes]] = None
        retry_auth_msg = ""
        try:
            cmd = self._base_cmd(json_mode=True, ztag=True)
            if arg_file_lines is not None:
                fd, tmp_path = tempfile.mkstemp(prefix="xyy_p4_args_", suffix=".txt")
                with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
                    for item in arg_file_lines:
                        f.write(item + "\n")
                cmd.extend(["-x", tmp_path])
            cmd.extend(args)

            proc = subprocess.Popen(
                cmd,
                cwd=self.workspace if os.path.isdir(self.workspace) else None,
                env=self.env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            assert proc.stdout is not None
            yielded_any = False
            for raw_bytes in proc.stdout:
                s = raw_bytes.decode("utf-8", errors="replace").strip()
                if not s:
                    continue
                obj: Optional[dict[str, Any]] = None
                if s.startswith("{"):
                    try:
                        parsed = json.loads(s)
                        if isinstance(parsed, dict):
                            obj = parsed
                    except Exception:
                        pass
                if obj is None:
                    obj = {"data": s, "severity": 3}

                if (
                    not yielded_any
                    and not _retried_auth
                    and self.p4password
                    and obj.get("data")
                    and p4_helper.is_p4_auth_error(str(obj.get("data", "")))
                ):
                    retry_auth_msg = str(obj.get("data", "")).strip()
                    break

                yielded_any = True
                yield obj
            proc.wait()
        finally:
            if proc is not None and proc.poll() is None:
                try:
                    proc.terminate()
                    proc.wait(timeout=2)
                except Exception:
                    pass
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass

        if retry_auth_msg:
            ok, login_err = p4_helper.try_auto_login(
                binary=self.p4bin,
                env=self.env,
                port=self.p4port or "",
                user=self.p4user or "",
                password=self.p4password or "",
                workspace=self.workspace,
            )
            if ok:
                yield from self.run_json_stream(args, arg_file_lines=arg_file_lines, _retried_auth=True)
            else:
                yield {"data": login_err or retry_auth_msg, "severity": 3}

    def run_text(
        self,
        args: list[str],
        stdin_text: Optional[str] = None,
        arg_file_lines: Optional[list[str]] = None,
        timeout: int = 120,
        allow_fail: bool = False,
        _retried_auth: bool = False,
    ) -> tuple[int, str, str]:
        tmp_path: Optional[str] = None
        try:
            cmd = self._base_cmd(json_mode=False, ztag=False)
            if arg_file_lines is not None:
                fd, tmp_path = tempfile.mkstemp(prefix="xyy_p4_args_", suffix=".txt")
                with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
                    for item in arg_file_lines:
                        f.write(item + "\n")
                cmd.extend(["-x", tmp_path])
            cmd.extend(args)

            proc = subprocess.run(
                cmd,
                cwd=self.workspace if os.path.isdir(self.workspace) else None,
                env=self.env,
                input=stdin_text.encode("utf-8") if stdin_text is not None else None,
                stdin=subprocess.DEVNULL if stdin_text is None else None,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=timeout,
            )
            out_txt = proc.stdout.decode("utf-8", errors="replace")
            err_txt = proc.stderr.decode("utf-8", errors="replace")
            if proc.returncode != 0:
                combined = (err_txt + "\n" + out_txt).strip()
                if not _retried_auth and self.p4password and p4_helper.is_p4_auth_error(combined):
                    if self._try_auto_login():
                        return self.run_text(
                            args,
                            stdin_text=stdin_text,
                            arg_file_lines=arg_file_lines,
                            timeout=timeout,
                            allow_fail=allow_fail,
                            _retried_auth=True,
                        )
                if not allow_fail:
                    raise P4Error(err_txt.strip() or out_txt.strip() or f"p4 {' '.join(args)} failed ({proc.returncode})")
            return proc.returncode, out_txt, err_txt
        finally:
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass

    def run_batched_json(
        self,
        prefix_args: list[str],
        items: list[str],
        allow_fail: bool = False,
        timeout: Optional[int] = 60,
    ) -> list[dict[str, Any]]:
        if not items:
            return []
        all_recs: list[dict[str, Any]] = []
        chunk: list[str] = []
        chunk_bytes = 0
        for item in items:
            item_b = len(item.encode("utf-8")) + 1
            if chunk and (len(chunk) >= CHUNK_SIZE or chunk_bytes + item_b > MAX_ARG_BYTES):
                all_recs.extend(self.run_json(prefix_args, arg_file_lines=chunk, timeout=timeout, allow_fail=allow_fail))
                chunk = []
                chunk_bytes = 0
            chunk.append(item)
            chunk_bytes += item_b
        if chunk:
            all_recs.extend(self.run_json(prefix_args, arg_file_lines=chunk, timeout=timeout, allow_fail=allow_fail))
        return all_recs

    def get_info(self) -> dict[str, Any]:
        recs = self.run_json(["info"], allow_fail=True)
        for rec in recs:
            if "userName" in rec or "clientName" in rec or "serverAddress" in rec:
                return rec
        return {}

    def get_configured_port(self, info: Optional[dict[str, Any]] = None) -> str:
        if self.p4port:
            return self.p4port
        try:
            proc = subprocess.run(
                [self.p4bin, "set", "-q", "P4PORT"],
                env=self.env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
            out = proc.stdout.decode("utf-8", errors="replace").strip()
            for line in out.splitlines():
                if "=" in line:
                    val = line.split("=", 1)[1].strip()
                    val = re.sub(r"\s+\([^)]+\)$", "", val).strip()
                    if val:
                        return val
        except Exception:
            pass
        info_obj = info or self.get_info()
        return str(info_obj.get("proxyAddress") or info_obj.get("serverAddress") or "")

    def resolve_stream_root(self, stream_name: str) -> str:
        if not stream_name:
            return ""
        cur = stream_name
        visited: set[str] = set()
        for _ in range(10):
            if not cur or cur in visited or cur == "none":
                break
            visited.add(cur)
            recs = self.run_json(["stream", "-o", cur], allow_fail=True)
            spec = next((r for r in recs if "Stream" in r or "Type" in r), {})
            stype = str(spec.get("Type", "")).lower()
            parent = str(spec.get("Parent", "")).strip()
            if stype == "virtual" and parent and parent != "none":
                cur = parent
                continue
            return str(spec.get("Stream") or cur)
        return cur


# ---------------------------------------------------------------------------
# Presets & CheckServer HTTP Client
# ---------------------------------------------------------------------------

def load_env_presets(workspace_root: str) -> list[dict[str, str]]:
    p = os.path.join(workspace_root, "client/dev/tools/p4_tool/dist/p4_server_envs.json")
    try:
        if os.path.isfile(p):
            with open(p, "r", encoding="utf-8") as f:
                data = json.load(f)
            envs = data.get("envs")
            if isinstance(envs, list) and envs:
                return [
                    {
                        "name": str(e.get("name", "")),
                        "p4port": str(e.get("p4port", "")),
                        "check_server_url": str(e.get("check_server_url", "")),
                    }
                    for e in envs
                    if e.get("name")
                ]
    except Exception:
        pass
    return []


def load_reconcile_presets(workspace_root: str) -> list[dict[str, Any]]:
    presets: list[dict[str, Any]] = []
    seen_names: set[str] = set()
    p = os.path.join(workspace_root, "client/dev/tools/p4_tool/dist/p4_reconcile_default.json")
    for src, is_custom in ((p, False), (CUSTOM_PRESET_PATH, True)):
        try:
            if os.path.isfile(src):
                with open(src, "r", encoding="utf-8") as f:
                    data = json.load(f)
                for cfg in data.get("configs", []):
                    name = str(cfg.get("name", "")).strip()
                    if not name or name in seen_names:
                        continue
                    seen_names.add(name)
                    presets.append(
                        {
                            "name": name,
                            "descriptionTemplate": str(cfg.get("descriptionTemplate", "")),
                            "include_paths": [str(x) for x in (cfg.get("include_paths") or [])],
                            "is_custom": is_custom,
                        }
                    )
        except Exception:
            pass
    if not presets:
        for cfg in BUILTIN_RECONCILE_PRESETS:
            presets.append({**cfg, "is_custom": False})
    return presets


class CheckServerError(RuntimeError):
    pass


class CheckServerClient:
    def __init__(self, base_url: str, api_key: str = "") -> None:
        self.base_url = (base_url or "").rstrip("/")
        self.api_key = api_key
        parsed = urllib.parse.urlparse(self.base_url)
        host = parsed.hostname or ""
        # Never route LAN IP traffic through any system HTTP proxy
        if host.startswith(("192.168.", "10.", "127.")) or host == "localhost":
            self._opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        else:
            self._opener = urllib.request.build_opener()

    def _request(
        self,
        method: str,
        path: str,
        body: Optional[dict[str, Any]] = None,
        timeout: int = 10,
        retries: int = 5,
    ) -> dict[str, Any]:
        url = self.base_url + path
        data = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
        last_err: Optional[Exception] = None

        for attempt in range(retries):
            req = urllib.request.Request(url, data=data, method=method)
            req.add_header("X-Api-Key", self.api_key)
            if data is not None:
                req.add_header("Content-Type", "application/json")
            try:
                with self._opener.open(req, timeout=timeout) as resp:
                    raw = resp.read().decode("utf-8", errors="replace")
                    if not raw.strip():
                        return {}
                    obj = json.loads(raw)
                    return obj if isinstance(obj, dict) else {"data": obj}
            except urllib.error.HTTPError as e:
                err_body = ""
                try:
                    err_body = e.read().decode("utf-8", errors="replace")
                except Exception:
                    pass
                if 400 <= e.code < 500:
                    raise CheckServerError(f"HTTP {e.code} ({path}): {err_body or e.reason}") from e
                last_err = CheckServerError(f"HTTP {e.code} ({path}): {err_body or e.reason}")
            except (urllib.error.URLError, TimeoutError, OSError) as e:
                last_err = e
            if attempt + 1 < retries:
                time.sleep(1.0)

        raise CheckServerError(f"连接 CheckServer 失败 ({self.base_url}{path}): {last_err}")

    def get_rules(self) -> dict[str, Any]:
        return self._request("GET", "/CheckServer/rules", retries=2, timeout=5)

    def enqueue(
        self,
        change_id: str,
        port: str,
        user: str,
        client: str,
        is_multi_change: bool = False,
        change_ids: Optional[list[str]] = None,
    ) -> dict[str, Any]:
        payload = {
            "change_id": str(change_id),
            "port": port,
            "user": user,
            "client": client,
            "is_multi_change": bool(is_multi_change),
            "change_ids": list(change_ids or ([str(change_id)] if is_multi_change else [])),
        }
        return self._request("POST", "/CheckServer/enqueue", body=payload)

    def get_task_status(self, task_id: str) -> dict[str, Any]:
        qs = urllib.parse.urlencode({"task_id": task_id})
        return self._request("GET", f"/CheckServer/status/task?{qs}")

    def get_queue_tasks(self) -> dict[str, Any]:
        return self._request("GET", "/CheckServer/status/queue_tasks", retries=2, timeout=5)

    def stop_task(self, task_id: str) -> dict[str, Any]:
        qs = urllib.parse.urlencode({"task_id": task_id})
        return self._request("GET", f"/CheckServer/stop?{qs}", retries=3)

    def notify_submit_complete(
        self,
        task_id: str,
        submitted_change_id: str,
        submit_success: bool,
    ) -> dict[str, Any]:
        return self._request(
            "POST",
            "/CheckServer/notify_submit_complete",
            body={
                "task_id": task_id,
                "submitted_change_id": submitted_change_id,
                "submit_success": bool(submit_success),
            },
        )


# ---------------------------------------------------------------------------
# CheckRuleMatcher (exact port of p4_tool/src/p4_tool/rule_matcher/CheckRuleMatcher.py)
# ---------------------------------------------------------------------------

class CheckRuleMatcher:
    def __init__(self, rules: dict[str, Any]) -> None:
        self.error_message: Optional[str] = None
        self.rules = {
            "local_rules": rules.get("local_rules", []) if isinstance(rules, dict) else [],
            "server_rules": rules.get("server_rules", []) if isinstance(rules, dict) else [],
            "auto_submit_rules": rules.get("auto_submit_rules", []) if isinstance(rules, dict) else [],
            "conflict_rules": rules.get("conflict_rules", []) if isinstance(rules, dict) else [],
        }

    @staticmethod
    def _match_path(file_path: str, pattern: str) -> bool:
        fp = file_path.replace("\\", "/")
        pat = pattern.replace("\\", "/")
        return fnmatch.fnmatch(fp, pat)

    def _match_file(self, file_path: str, file_action: str, rule: dict[str, Any]) -> bool:
        act = file_action
        if act.startswith("move/"):
            act = act.split("/", 1)[1]
        actions = rule.get("actions", []) or []
        if actions and act.lower() not in [a.lower() for a in actions]:
            return False

        flt = rule.get("filter", {}) or {}
        include_paths = flt.get("include_paths", []) or []
        exclude_paths = flt.get("exclude_paths", []) or []
        extensions = flt.get("extensions", []) or []

        if exclude_paths:
            for pat in exclude_paths:
                if self._match_path(file_path, pat):
                    return False

        if include_paths:
            if not any(self._match_path(file_path, pat) for pat in include_paths):
                return False

        if extensions:
            low = file_path.lower()
            if not any(low.endswith(ext.lower()) for ext in extensions):
                return False

        return True

    def _match_filter_group(self, files: list[dict[str, str]], group: dict[str, Any]) -> list[str]:
        rule = {
            "actions": group.get("actions", []) or [],
            "filter": {
                "include_paths": group.get("include_paths", []) or [],
                "exclude_paths": group.get("exclude_paths", []) or [],
                "extensions": group.get("extensions", []) or [],
            },
        }
        return [
            fi.get("depotFile", "")
            for fi in files
            if self._match_file(fi.get("depotFile", ""), fi.get("action", ""), rule)
        ]

    def _match_conflict_rules(self, rules: list[dict[str, Any]], files: list[dict[str, str]]) -> list[dict[str, Any]]:
        violations: list[dict[str, Any]] = []
        for rule in rules:
            trig = self._match_filter_group(files, rule.get("trigger", {}) or {})
            if not trig:
                continue
            forb = self._match_filter_group(files, rule.get("forbidden", {}) or {})
            if not forb:
                continue
            cname = rule.get("check_name", "")
            violations.append(
                {
                    "check_name": cname,
                    "trigger_files": trig,
                    "forbidden_files": forb,
                    "message": (
                        f"{cname}：CL 中包含 {rule.get('trigger', {}).get('include_paths', [])} 匹配文件"
                        f"（如 {os.path.basename(trig[0])}），禁止同时包含 "
                        f"{rule.get('forbidden', {}).get('include_paths', [])} 匹配文件（如 {os.path.basename(forb[0])}）"
                    ),
                }
            )
        return violations

    def _match_rules_and_collect(self, rules: list[dict[str, Any]], files: list[dict[str, str]]) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        seen: set[tuple[Any, Any]] = set()
        for rule in rules:
            matched_files = [
                fi.get("depotFile", "")
                for fi in files
                if self._match_file(fi.get("depotFile", ""), fi.get("action", ""), rule)
            ]
            if not matched_files:
                continue
            key = (rule.get("priority"), rule.get("check_name"))
            if key in seen:
                continue
            seen.add(key)
            item: dict[str, Any] = {
                "priority": rule.get("priority", 999),
                "check_name": rule.get("check_name", ""),
                "matched_count": len(matched_files),
            }
            if rule.get("cmd"):
                item["cmd"] = rule["cmd"]
            if rule.get("jenkins_job"):
                item["jenkins_job"] = rule["jenkins_job"]
            out.append(item)
        out.sort(key=lambda x: x.get("priority", 999))
        return out

    def determine_checks(self, files: list[dict[str, str]]) -> dict[str, Any]:
        return {
            "local_checks": self._match_rules_and_collect(self.rules.get("local_rules", []), files),
            "server_checks": self._match_rules_and_collect(self.rules.get("server_rules", []), files),
            "auto_submit_checks": self._match_rules_and_collect(self.rules.get("auto_submit_rules", []), files),
            "conflict_checks": self._match_conflict_rules(self.rules.get("conflict_rules", []), files),
        }


# ---------------------------------------------------------------------------
# Consistency Guard (exact port of specs/checked-submit-consistency-guard.md)
# ---------------------------------------------------------------------------

class ConsistencyError(RuntimeError):
    pass


def ensure_submit_tool_tag(description: str) -> str:
    desc = (description or "").rstrip()
    if SUBMIT_TOOL_TAG.lower() in desc.lower():
        return desc
    if not desc:
        return SUBMIT_TOOL_TAG
    return f"{desc}\n{SUBMIT_TOOL_TAG}"


def compute_file_md5(path: str) -> str:
    h = hashlib.md5()
    try:
        with open(path, "rb") as f:
            while True:
                buf = f.read(1024 * 1024)
                if not buf:
                    break
                h.update(buf)
    except OSError as e:
        raise ConsistencyError(f"无法读取本地文件计算 MD5（fail-closed）: {path} ({e})") from e
    return h.hexdigest().upper()


@dataclass
class OpenedSnapshotItem:
    depot_file: str
    client_file: str
    action: str
    file_type: str
    local_md5: Optional[str]


@dataclass
class ShelfSnapshotItem:
    depot_file: str
    action: str
    file_type: str
    digest: str
    file_size: str


@dataclass
class SubmitConsistencySnapshot:
    change_id: str
    p4port: str
    p4user: str
    p4client: str
    status: str
    spec_user: str
    spec_client: str
    description: str
    opened: dict[str, OpenedSnapshotItem]
    shelf: dict[str, ShelfSnapshotItem]
    task_id: Optional[str] = None


def diff_opened_shelf_manifest(
    opened: dict[str, OpenedSnapshotItem],
    shelf: dict[str, ShelfSnapshotItem],
) -> list[str]:
    diffs: list[str] = []
    all_paths = sorted(set(opened.keys()) | set(shelf.keys()))
    for dp in all_paths:
        o = opened.get(dp)
        s = shelf.get(dp)
        if o is None:
            diffs.append(f"shelve 存在多余文件（已不在 CL 中）: {dp}")
        elif s is None:
            diffs.append(f"CL 已打开文件未进入 shelve: {dp}")
        else:
            if o.action != s.action:
                diffs.append(f"action 不一致 ({dp}): opened={o.action}, shelf={s.action}")
            if o.file_type != s.file_type:
                diffs.append(f"type 不一致 ({dp}): opened={o.file_type}, shelf={s.file_type}")
        if len(diffs) >= 20:
            break
    return diffs


def diff_submit_consistency_snapshot(
    before: SubmitConsistencySnapshot,
    after: SubmitConsistencySnapshot,
) -> list[str]:
    diffs: list[str] = []
    if before.task_id and after.task_id and before.task_id != after.task_id:
        diffs.append(f"task_id 变更: {before.task_id} -> {after.task_id}")
    if (before.p4port, before.p4user, before.p4client) != (after.p4port, after.p4user, after.p4client):
        diffs.append("P4 连接上下文发生变化")
    if before.change_id != after.change_id:
        diffs.append(f"CL 号变更: {before.change_id} -> {after.change_id}")
    if before.status != after.status:
        diffs.append(f"CL 状态变更: {before.status} -> {after.status}")
    if before.spec_user != after.spec_user:
        diffs.append(f"CL User 变更: {before.spec_user} -> {after.spec_user}")
    if before.spec_client != after.spec_client:
        diffs.append(f"CL Client 变更: {before.spec_client} -> {after.spec_client}")
    if before.description.rstrip() != after.description.rstrip():
        diffs.append("CL 提交描述（Description）在检查期间被修改")

    all_opened = sorted(set(before.opened.keys()) | set(after.opened.keys()))
    for dp in all_opened:
        bo = before.opened.get(dp)
        ao = after.opened.get(dp)
        if bo is None:
            diffs.append(f"检查后 CL 新增文件: {dp}")
        elif ao is None:
            diffs.append(f"检查后 CL 移除了文件: {dp}")
        else:
            if bo.action != ao.action:
                diffs.append(f"opened action 变更 ({dp}): {bo.action} -> {ao.action}")
            if bo.file_type != ao.file_type:
                diffs.append(f"opened type 变更 ({dp}): {bo.file_type} -> {ao.file_type}")
            if bo.local_md5 != ao.local_md5:
                diffs.append(f"本地文件内容已在检查后发生修改（MD5 不一致）: {os.path.basename(dp)} ({dp})")
        if len(diffs) >= 20:
            return diffs

    all_shelf = sorted(set(before.shelf.keys()) | set(after.shelf.keys()))
    for dp in all_shelf:
        bs = before.shelf.get(dp)
        as_ = after.shelf.get(dp)
        if bs is None:
            diffs.append(f"shelve 新增文件: {dp}")
        elif as_ is None:
            diffs.append(f"shelve 丢失文件: {dp}")
        else:
            if bs.action != as_.action:
                diffs.append(f"shelve action 变更 ({dp}): {bs.action} -> {as_.action}")
            if bs.file_type != as_.file_type:
                diffs.append(f"shelve type 变更 ({dp}): {bs.file_type} -> {as_.file_type}")
            if bs.digest != as_.digest or bs.file_size != as_.file_size:
                diffs.append(f"shelve 内容已在检查后发生变更: {os.path.basename(dp)} ({dp})")
        if len(diffs) >= 20:
            return diffs

    return diffs


def build_consistency_snapshot(
    p4: P4Runner,
    cl: str,
    p4port: str,
    p4user: str,
    p4client: str,
    task_id: Optional[str] = None,
) -> SubmitConsistencySnapshot:
    specs = p4.run_json(["change", "-o", cl])
    spec = next((r for r in specs if "Change" in r or "Description" in r), {})
    status = str(spec.get("Status", "")).strip()
    spec_user = str(spec.get("User", "")).strip()
    spec_client = str(spec.get("Client", "")).strip()
    desc = str(spec.get("Description", ""))

    # 1. Opened files + local binary MD5
    opened_recs = p4.run_json(["fstat", "-Ro", "-e", cl, "//..."], allow_fail=True)
    opened: dict[str, OpenedSnapshotItem] = {}
    for rec in opened_recs:
        dp = rec.get("depotFile")
        if not dp:
            continue
        cf = str(rec.get("clientFile", ""))
        act = str(rec.get("action", ""))
        ftype = str(rec.get("type", rec.get("headType", "")))
        md5_val: Optional[str] = None
        if act not in ("delete", "move/delete"):
            if not cf:
                raise ConsistencyError(f"opened 文件缺少 clientFile 路径: {dp}")
            md5_val = compute_file_md5(cf)
        opened[dp] = OpenedSnapshotItem(
            depot_file=dp,
            client_file=cf,
            action=act,
            file_type=ftype,
            local_md5=md5_val,
        )

    # 2. Shelved files + digest/fileSize (with p4 print fallback for shelved add files)
    shelf_recs = p4.run_json(["fstat", "-e", cl, "-Rs", "-Ol", "//..."], allow_fail=True)
    shelf: dict[str, ShelfSnapshotItem] = {}
    for rec in shelf_recs:
        dp = rec.get("depotFile")
        if not dp:
            continue
        act = str(rec.get("action", ""))
        ftype = str(rec.get("type", rec.get("headType", "")))
        digest = str(rec.get("digest", "")).upper()
        fsize = str(rec.get("fileSize", ""))
        if act not in ("delete", "move/delete") and (not digest or not fsize):
            # Fallback: hash shelved payload directly via `p4 print -q -o <tmp> <depot>@=<cl>`
            tmp_dir = tempfile.mkdtemp(prefix="xyy_shelf_hash_")
            tmp_out = os.path.join(tmp_dir, "payload.bin")
            try:
                p4.run_text(["print", "-q", "-o", tmp_out, f"{p4_helper.to_p4_file_arg(dp)}@={cl}"], timeout=60)
                if not os.path.isfile(tmp_out):
                    raise ConsistencyError(f"无法读取 shelve 文件内容校验摘要: {dp}@={cl}")
                digest = compute_file_md5(tmp_out)
                fsize = str(os.path.getsize(tmp_out))
            finally:
                shutil.rmtree(tmp_dir, ignore_errors=True)
        shelf[dp] = ShelfSnapshotItem(
            depot_file=dp,
            action=act,
            file_type=ftype,
            digest=digest,
            file_size=fsize,
        )

    manifest_diffs = diff_opened_shelf_manifest(opened, shelf)
    if manifest_diffs:
        raise ConsistencyError("opened 与 shelve 文件清单不一致：\n" + "\n".join(manifest_diffs))

    return SubmitConsistencySnapshot(
        change_id=str(cl),
        p4port=p4port,
        p4user=p4user,
        p4client=p4client,
        status=status,
        spec_user=spec_user,
        spec_client=spec_client,
        description=desc,
        opened=opened,
        shelf=shelf,
        task_id=task_id,
    )


def backup_files_to_app_support(
    items: list[tuple[str, str]],
    tag: str,
    keep_batches: int = 5,
) -> tuple[str, int]:
    """Back up local files (depotFile, clientFile) strictly inside AppSupport."""
    os.makedirs(BACKUP_ROOT_DIR, exist_ok=True)
    ts = time.strftime("%Y%m%d_%H%M%S")
    batch_dir = os.path.join(BACKUP_ROOT_DIR, f"{tag}_{ts}_{os.getpid()}")
    os.makedirs(batch_dir, exist_ok=True)

    count = 0
    log_lines: list[str] = []
    for dp, cf in items:
        if not cf or not os.path.exists(cf):
            raise ConsistencyError(f"备份失败：找不到本地文件 {cf or dp}")
        rel = p4_helper.unescape_p4_path(dp).lstrip("/").replace("/", os.sep)
        dst = os.path.join(batch_dir, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(cf, dst)
        count += 1
        log_lines.append(f"{dp} <- {cf}")

    with open(os.path.join(batch_dir, "backup.log"), "w", encoding="utf-8") as lf:
        lf.write("\n".join(log_lines) + "\n")

    # Prune old batches sharing the same prefix
    prefix = tag.split("_", 1)[0] + "_"
    try:
        candidates = sorted(
            [
                os.path.join(BACKUP_ROOT_DIR, d)
                for d in os.listdir(BACKUP_ROOT_DIR)
                if d.startswith(prefix) and os.path.isdir(os.path.join(BACKUP_ROOT_DIR, d))
            ],
            key=lambda p: os.path.getmtime(p),
            reverse=True,
        )
        for old_dir in candidates[keep_batches:]:
            shutil.rmtree(old_dir, ignore_errors=True)
    except Exception:
        pass

    return batch_dir, count


# ---------------------------------------------------------------------------
# P4 Form Spec & Inspection Operations
# ---------------------------------------------------------------------------

def _replace_spec_description(raw_spec: str, new_desc: str) -> str:
    """Replace the Description field in a raw P4 change spec preserving Files verbatim."""
    lines = raw_spec.splitlines()
    out: list[str] = []
    i = 0
    replaced = False
    while i < len(lines):
        line = lines[i]
        if line.startswith("Description:"):
            out.append("Description:")
            desc_lines = (new_desc or "").replace("\r\n", "\n").splitlines()
            if not desc_lines:
                desc_lines = [""]
            for dl in desc_lines:
                out.append("\t" + dl)
            replaced = True
            i += 1
            while i < len(lines) and (lines[i].startswith("\t") or lines[i].strip() == ""):
                i += 1
            continue
        out.append(line)
        i += 1
    if not replaced:
        out.append("Description:")
        for dl in (new_desc or "CL updated").splitlines():
            out.append("\t" + dl)
    return "\n".join(out) + "\n"


def to_stream_relative(depot_file: str, stream_root: str) -> str:
    return p4_helper.depot_to_stream_relative(depot_file, stream_root, unescape=True)


def fetch_cl_opened_and_shelf(
    p4: P4Runner,
    cl: str,
    stream_root: str,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    args = ["fstat", "-Ro", "-e", cl, "//..."] if cl != "default" else ["fstat", "-Ro", "-e", "default", "//..."]
    opened_recs = p4.run_json(args, allow_fail=True)
    opened: list[dict[str, Any]] = []
    for r in opened_recs:
        dp = r.get("depotFile")
        if not dp:
            continue
        have_rev = str(r.get("haveRev", ""))
        head_rev = str(r.get("headRev", ""))
        act = str(r.get("action", ""))
        stale = bool(have_rev and head_rev and have_rev != head_rev)
        unresolved = "unresolved" in r
        srel = to_stream_relative(dp, stream_root)
        opened.append(
            {
                "depotFile": dp,
                "streamPath": srel,
                "clientFile": str(r.get("clientFile", "")),
                "action": act,
                "type": str(r.get("type", r.get("headType", ""))),
                "haveRev": have_rev,
                "headRev": head_rev,
                "stale": stale,
                "unresolved": unresolved,
                "otherOpen": str(r.get("otherOpen", "")),
            }
        )

    shelved: list[dict[str, Any]] = []
    if cl != "default":
        sh_recs = p4.run_json(["fstat", "-e", cl, "-Rs", "//..."], allow_fail=True)
        for r in sh_recs:
            dp = r.get("depotFile")
            if not dp:
                continue
            shelved.append(
                {
                    "depotFile": dp,
                    "streamPath": to_stream_relative(dp, stream_root),
                    "action": str(r.get("action", "")),
                    "type": str(r.get("type", r.get("headType", ""))),
                }
            )
    return opened, shelved


def cmd_info(p4: P4Runner, check_server_url: Optional[str]) -> dict[str, Any]:
    info = p4.get_info()
    port = p4.get_configured_port(info)
    user = str(info.get("userName") or p4.p4user or "")
    client = str(info.get("clientName") or p4.p4client or "")
    client_root = str(info.get("clientRoot") or p4.workspace)
    stream = str(info.get("clientStream") or "")
    stream_root = p4.resolve_stream_root(stream) if stream else ""

    envs = load_env_presets(client_root)
    presets = load_reconcile_presets(client_root)

    ws_defaults = _load_workspace_submit_defaults(client_root or p4.workspace)
    # Match active env preset or use explicit/default URL
    cs_url = check_server_url or ""
    matched_env = ""
    if not cs_url:
        for e in envs:
            if e.get("p4port", "").lower() == port.lower():
                cs_url = e.get("check_server_url", "")
                matched_env = e.get("name", "")
                break
    if not cs_url:
        cs_url = ws_defaults["check_server_url"] or (envs[0].get("check_server_url", "") if envs else "")
        matched_env = envs[0]["name"] if envs else ""

    cs_ok = False
    cs_err = ""
    queue_total = 0
    if not cs_url:
        cs_err = "未检测到工作区 CheckServer 配置（p4_server_envs.json）"
    else:
        try:
            cli = CheckServerClient(cs_url, api_key=ws_defaults["api_key"])
            cli.get_rules()
            q = cli.get_queue_tasks()
            queue_total = int(q.get("total", 0) or 0)
            cs_ok = True
        except Exception as e:
            cs_err = str(e)

    # Workspaces owned by current user (all clients, local-host first, with Host & Stream metadata)
    ws_list: list[dict[str, Any]] = []
    if user:
        import xyy_p4_merge
        local_hosts = xyy_p4_merge.local_host_candidates(info)
        ws_list = xyy_p4_merge._list_user_clients(p4, user, local_hosts, current_client=client)

    return {
        "p4_connected": bool(port and user and client),
        "p4port": port,
        "p4user": user,
        "p4client": client,
        "client_root": client_root,
        "client_stream": stream,
        "stream_root": stream_root,
        "matched_env": matched_env,
        "check_server_url": cs_url,
        "check_server_ok": cs_ok,
        "check_server_error": cs_err,
        "queue_total": queue_total,
        "env_presets": envs,
        "reconcile_presets": presets,
        "workspaces": ws_list,
    }


def cmd_list_cls(p4: P4Runner) -> dict[str, Any]:
    info = p4.get_info()
    user = str(info.get("userName") or p4.p4user or "")
    client = str(info.get("clientName") or p4.p4client or "")
    stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))

    cls: list[dict[str, Any]] = []

    resolved_depots: list[str] = []

    # Check default CL opened count
    def_opened, _ = fetch_cl_opened_and_shelf(p4, "default", stream_root)
    cls.append(
        {
            "cl": "default",
            "description": "默认 Changelist（未归组改动）",
            "status": "pending",
            "opened_count": len(def_opened),
            "shelved_count": 0,
            "stale_count": sum(1 for f in def_opened if f["stale"]),
            "unresolved_count": sum(1 for f in def_opened if f["unresolved"]),
        }
    )

    if client:
        args = ["changes", "-s", "pending", "-c", client, "-l"]
        recs = p4.run_json(args, allow_fail=True)
        # Also prefetch all opened counts in one fstat call for speed
        all_opened = p4.run_json(["fstat", "-Ro", "//..."], allow_fail=True)
        opened_by_cl: dict[str, list[dict[str, Any]]] = {}
        for rec in all_opened:
            # Tagged fstat emits empty-string flags. A partially resolved file can carry both.
            if (rec.get("depotFile") and "resolved" in rec and "unresolved" not in rec
                    and rec.get("haveRev") and rec["haveRev"] == rec.get("headRev")):
                resolved_depots.append(rec["depotFile"])
            c = str(rec.get("change", "default"))
            opened_by_cl.setdefault(c, []).append(rec)

        for r in recs:
            cid = str(r.get("change", "")).strip()
            if not cid:
                continue
            if user and r.get("user") and str(r.get("user")) != user:
                continue
            olist = opened_by_cl.get(cid, [])
            stale_cnt = sum(
                1 for o in olist if o.get("haveRev") and o.get("headRev") and str(o["haveRev"]) != str(o["headRev"])
            )
            unres_cnt = sum(1 for o in olist if "unresolved" in o)
            # Fast shelf check via `p4 describe -s -S <cid>` avoids full fstat per CL
            sh_cnt = sum(
                1 for r in p4.run_json(["fstat", "-e", cid, "-Rs", "//..."], allow_fail=True)
                if r.get("depotFile")
            )
            cls.append(
                {
                    "cl": cid,
                    "description": str(r.get("desc", "")).rstrip("\n"),
                    "status": str(r.get("status", "pending")),
                    "opened_count": len(olist),
                    "shelved_count": sh_cnt,
                    "stale_count": stale_cnt,
                    "unresolved_count": unres_cnt,
                }
            )

    return {"cls": cls, "resolved_depots": resolved_depots}


def cmd_cl_detail(p4: P4Runner, cl: str, check_server_url: Optional[str]) -> dict[str, Any]:
    info = p4.get_info()
    client_root = str(info.get("clientRoot") or p4.workspace)
    stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))
    desc = ""
    if cl != "default":
        specs = p4.run_json(["change", "-o", cl])
        spec = next((r for r in specs if "Change" in r or "Description" in r), {})
        desc = str(spec.get("Description", "")).rstrip("\n")
    else:
        desc = ""

    opened, shelved = fetch_cl_opened_and_shelf(p4, cl, stream_root)

    # Preview CheckServer rules
    ws_defaults = _load_workspace_submit_defaults(client_root or p4.workspace)
    cs_url = check_server_url or ws_defaults["check_server_url"]
    rules = DEFAULT_RULES_FALLBACK
    rules_source = "fallback"
    rules_error = ""
    if cs_url:
        try:
            rules = CheckServerClient(cs_url, api_key=ws_defaults["api_key"]).get_rules()
            rules_source = "server"
        except Exception as e:
            rules_error = str(e)
    else:
        rules_error = "未检测到工作区 CheckServer 配置"

    matcher_files = [{"depotFile": f["streamPath"], "action": f["action"]} for f in opened]
    preview = CheckRuleMatcher(rules).determine_checks(matcher_files)
    preview["rules_source"] = rules_source
    preview["rules_error"] = rules_error

    # Extra warning for accidental .bytes in CL (even if server conflict rule catches Excel+bytes)
    extra_warnings: list[str] = []
    bytes_in_cl = [f["depotFile"] for f in opened if os.path.basename(f["depotFile"]) in LOCAL_BINARY_ARTIFACTS]
    if bytes_in_cl:
        extra_warnings.append(f"注意：CL 中包含二进制生成产物（{', '.join(os.path.basename(x) for x in bytes_in_cl)}），策划日常提交通常不应包含 .bytes")
    stale_files = [f for f in opened if f["stale"]]
    if stale_files:
        extra_warnings.append(f"注意：CL 中有 {len(stale_files)} 个文件本地版本落后于 #head（haveRev < headRev），建议先 sync 再改或 resolve")

    return {
        "cl": cl,
        "description": desc,
        "opened": opened,
        "shelved": shelved,
        "rule_preview": preview,
        "warnings": extra_warnings,
        "client_root": client_root,
    }


def cmd_create_cl(p4: P4Runner, desc: str) -> dict[str, Any]:
    _, raw_spec, _ = p4.run_text(["change", "-o"])
    # Empty Files: when creating a new CL so we don't sweep default CL files unless desired
    lines = raw_spec.splitlines()
    filtered: list[str] = []
    in_files = False
    for line in lines:
        if line.startswith("Files:"):
            in_files = True
            continue
        if in_files and (line.startswith("\t") or line.strip() == ""):
            continue
        in_files = False
        filtered.append(line)
    new_spec = _replace_spec_description("\n".join(filtered) + "\n", desc or "[Pending CL] Created by XYY_Mac_Helper")
    _, out_txt, _ = p4.run_text(["change", "-i"], stdin_text=new_spec)
    m = re.search(r"Change\s+(\d+)\s+created", out_txt)
    if not m:
        raise P4Error(f"创建 CL 失败: {out_txt}")
    return {"success": True, "cl": m.group(1), "message": out_txt.strip()}


def cmd_update_desc(p4: P4Runner, cl: str, desc: str) -> dict[str, Any]:
    if cl == "default":
        raise P4Error("default CL 不支持保存描述，请先移动到编号 CL。")
    _, raw_spec, _ = p4.run_text(["change", "-o", cl])
    new_spec = _replace_spec_description(raw_spec, desc)
    _, out_txt, _ = p4.run_text(["change", "-i"], stdin_text=new_spec)
    return {"success": True, "cl": cl, "message": out_txt.strip()}


def cmd_delete_cl(p4: P4Runner, cl: str, delete_shelf: bool = False) -> dict[str, Any]:
    if cl == "default":
        raise P4Error("无法删除 default CL。")
    if delete_shelf:
        p4.run_text(["shelve", "-d", "-c", cl], allow_fail=True)
    _, out_txt, _ = p4.run_text(["change", "-d", cl])
    return {"success": True, "cl": cl, "message": out_txt.strip()}


def cmd_move_files(p4: P4Runner, target_cl: str, new_desc: str, depot_files: list[str]) -> dict[str, Any]:
    if not depot_files:
        raise P4Error("未选中任何文件。")
    actual_cl = target_cl
    if target_cl == "new":
        created = cmd_create_cl(p4, new_desc or "[Pending CL] Moved files")
        actual_cl = created["cl"]
    p4_args = [p4_helper.to_p4_file_arg(p) for p in depot_files if p4_helper.to_p4_file_arg(p)]
    p4.run_batched_json(["reopen", "-c", actual_cl], p4_args)
    return {"success": True, "cl": actual_cl, "count": len(p4_args), "message": f"已移动 {len(p4_args)} 个文件至 CL {actual_cl}"}


def cmd_revert_files(
    p4: P4Runner,
    cl: str,
    unchanged_only: bool = False,
    depot_files: Optional[list[str]] = None,
) -> dict[str, Any]:
    if unchanged_only:
        args = ["revert", "-a"]
        if cl != "default":
            args.extend(["-c", cl])
        else:
            args.extend(["-c", "default"])
        _, out_txt, _ = p4.run_text(args, allow_fail=True)
        return {"success": True, "message": out_txt.strip() or "已还原全部未改动文件。"}

    if not depot_files:
        raise P4Error("未选择要回退的文件。")

    # Iron Rule #7: Always back up local non-delete files before revert!
    info = p4.get_info()
    stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))
    opened, _ = fetch_cl_opened_and_shelf(p4, cl, stream_root)
    wanted_norm = {p4_helper.to_p4_file_arg(p).lower() for p in depot_files if p}
    wanted_raw = {p.lower() for p in depot_files if p}
    to_backup = [
        (f["depotFile"], f["clientFile"])
        for f in opened
        if (f["depotFile"].lower() in wanted_raw or p4_helper.to_p4_file_arg(f["depotFile"]).lower() in wanted_norm)
        and f["action"] not in ("delete", "move/delete")
    ]
    backup_dir, bcnt = backup_files_to_app_support(to_backup, tag=f"revert_cl{cl}", keep_batches=10) if to_backup else ("", 0)

    p4_args = [p4_helper.to_p4_file_arg(p) for p in depot_files if p4_helper.to_p4_file_arg(p)]
    p4.run_batched_json(["revert"], p4_args)
    msg = f"已还原 {len(p4_args)} 个文件"
    if backup_dir:
        msg += f"（已先备份 {bcnt} 个文件至 AppSupport: {os.path.basename(backup_dir)}）"
    return {"success": True, "backup_dir": backup_dir, "count": len(p4_args), "message": msg}


def cmd_shelve(p4: P4Runner, cl: str, delete: bool = False) -> dict[str, Any]:
    if cl == "default":
        raise P4Error("default CL 不能搁置（shelve），请先移动到编号 CL。")
    if delete:
        _, out_txt, _ = p4.run_text(["shelve", "-d", "-c", cl])
        return {"success": True, "cl": cl, "message": out_txt.strip() or f"已删除 CL {cl} 的搁置"}
    rc, out_txt, err_txt = p4.run_text(["shelve", "-r", "-c", cl], allow_fail=True)
    if rc != 0:
        _, out_txt, err_txt = p4.run_text(["shelve", "-c", cl])
    return {"success": True, "cl": cl, "message": (out_txt + "\n" + err_txt).strip() or f"已刷新 CL {cl} 搁置"}


def expand_preset_paths(client_root: str, workspace_root: str, include_paths: list[str]) -> list[str]:
    """Expand preset relative paths using proper POSIX join (fixing p4_tool lstrip('/\\\\') bug)."""
    root = client_root or workspace_root
    if not include_paths:
        return [os.path.join(root, "...")]
    expanded: list[str] = []
    for raw in include_paths:
        rel = raw.replace("\\", "/").lstrip("/")
        if not rel:
            continue
        full = os.path.join(root, rel)
        if full.endswith("/**"):
            full = full[:-3] + "/..."
        elif not full.endswith("/...") and not full.endswith("..."):
            # Check if pattern points to a directory rather than file
            if os.path.isdir(full):
                full = os.path.join(full, "...")
        expanded.append(full)
    return expanded


def _escape_p4_wildcards(path: str) -> str:
    """Convert a depot or local path into a safe single-escaped P4 file argument."""
    return p4_helper.to_p4_file_arg(path)


def _strip_p4_rev(path: str) -> str:
    return p4_helper.strip_p4_rev(path)


def _build_opened_map(p4: P4Runner) -> dict[str, dict[str, str]]:
    recs = p4.run_json(["opened"], allow_fail=True)
    opened: dict[str, dict[str, str]] = {}
    for r in recs:
        dp = str(r.get("depotFile") or "").strip()
        if not dp:
            continue
        cf = str(r.get("clientFile") or "").strip()
        entry = {
            "depotFile": dp,
            "clientFile": cf,
            "action": str(r.get("action") or "opened").strip(),
            "change": str(r.get("change") or "default").strip(),
        }
        opened[dp] = entry
        opened[dp.lower()] = entry
        unesc_dp = p4_helper.unescape_p4_path(dp)
        if unesc_dp.lower() != dp.lower():
            opened[unesc_dp.lower()] = entry
        if cf and not cf.startswith("//"):
            opened[os.path.normpath(cf).lower()] = entry
    return opened


def _friendly_sync_reason(detail: str, is_opened: bool, opened_action: str, opened_cl: str) -> str:
    low = (detail or "").lower()
    if is_opened:
        cl_label = "default" if opened_cl == "default" or not opened_cl else f"#{opened_cl}"
        act_label = f"（{opened_action}）" if opened_action else ""
        return f"已在 CL {cl_label} 检出{act_label}"
    if "can't update modified file" in low:
        return "本地已修改（未检出）"
    if "can't clobber writable file" in low:
        return "可写文件冲突"
    if "is opened" in low:
        return "已在工作区检出"
    if "must resolve" in low:
        return "需要 Resolve 合并"
    return detail.strip() or "同步冲突"


def parse_sync_warning_record(
    raw_msg: str,
    client_root: str,
    stream_root: str,
    opened_map: Optional[dict[str, dict[str, str]]] = None,
) -> Optional[dict[str, Any]]:
    msg = (raw_msg or "").strip()
    if not msg:
        return None
    low = msg.lower()
    if (
        "file(s) up-to-date" in low
        or "up-to-date." in low
        or "not in client view" in low
        or "no such file(s)" in low
    ):
        return None

    depot_file = ""
    client_file = ""
    rev = ""
    detail = msg

    m1 = re.match(
        r"^(//.+?)(?:#(\d+|none))?\s+-\s+(can't (?:update modified|clobber writable) file)\s+(.+)$",
        msg,
        re.IGNORECASE,
    )
    if m1:
        depot_file = m1.group(1).strip()
        rev = (m1.group(2) or "").strip()
        detail = m1.group(3).strip()
        client_file = m1.group(4).strip()
    else:
        m2 = re.match(r"^(//.+?)(?:#(\d+|none))?\s+-\s+(.+)$", msg)
        if m2:
            depot_file = m2.group(1).strip()
            rev = (m2.group(2) or "").strip()
            detail = m2.group(3).strip()
        else:
            m3 = re.match(r"^Can't clobber writable file\s+(.+)$", msg, re.IGNORECASE)
            if m3:
                client_file = m3.group(1).strip()
                detail = "can't clobber writable file"

    if not depot_file and not client_file:
        return None

    # Normalize depot_file to canonical single-escaped P4 depot syntax (never double-escape %40 -> %2540)
    if depot_file:
        depot_file = p4_helper.to_p4_file_arg(depot_file, is_depot_escaped=True)

    # Derive missing side with proper escaping direction:
    #   depot (%40) -> local (@) via unescape
    #   local (@)   -> depot (%40) via escape once
    if not depot_file and client_file and client_root and stream_root:
        depot_file = p4_helper.local_to_depot_path(client_file, client_root, stream_root)

    if not client_file and depot_file and client_root:
        cand = p4_helper.depot_to_local_path(depot_file, client_root, stream_root)
        if cand and os.path.exists(cand):
            client_file = cand

    # streamPath is human-readable (unescaped @/#/%/*) for UI display & rule matching
    stream_path = to_stream_relative(depot_file, stream_root) if depot_file else ""
    if not stream_path and client_file and client_root:
        norm_root = os.path.normpath(client_root)
        norm_cf = os.path.normpath(client_file)
        if norm_cf.startswith(norm_root + os.sep):
            stream_path = norm_cf[len(norm_root) :].replace(os.sep, "/")

    om = opened_map or {}
    opened_info = (
        om.get(depot_file)
        or om.get(depot_file.lower())
        or (om.get(p4_helper.unescape_p4_path(depot_file).lower()) if depot_file else None)
        or (om.get(os.path.normpath(client_file).lower()) if client_file else None)
        or {}
    )
    is_opened = bool(opened_info) or ("is opened" in detail.lower())
    opened_action = str(opened_info.get("action") or "")
    opened_cl = str(opened_info.get("change") or "")

    reason = _friendly_sync_reason(detail, is_opened, opened_action, opened_cl)
    return {
        "depotFile": depot_file,
        "streamPath": stream_path or p4_helper.unescape_p4_path(depot_file) or client_file,
        "clientFile": client_file,
        "rev": rev,
        "reason": reason,
        "raw_message": msg,
        "is_opened": is_opened,
        "opened_action": opened_action,
        "opened_cl": opened_cl,
    }


def cmd_reconcile_preview(
    p4: P4Runner,
    preset_name: Optional[str],
    custom_paths: Optional[list[str]],
) -> dict[str, Any]:
    info = p4.get_info()
    client_root = str(info.get("clientRoot") or p4.workspace)
    stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))
    presets = load_reconcile_presets(client_root)

    inc_paths = custom_paths
    if inc_paths is None and preset_name:
        for pr in presets:
            if pr["name"] == preset_name:
                inc_paths = pr["include_paths"]
                break
    search_paths = expand_preset_paths(client_root, p4.workspace, inc_paths or [])

    recs = p4.run_batched_json(["reconcile", "-n"], search_paths, allow_fail=True)
    items: list[dict[str, Any]] = []
    seen_depot: set[str] = set()
    for r in recs:
        dp = r.get("depotFile")
        if not dp or dp in seen_depot:
            continue
        seen_depot.add(dp)
        cf = str(r.get("clientFile", ""))
        act = str(r.get("action", ""))
        bn = os.path.basename(dp)
        if bn == ".DS_Store":
            continue
        items.append(
            {
                "depotFile": dp,
                "streamPath": to_stream_relative(dp, stream_root),
                "clientFile": cf,
                "action": act,
                "type": str(r.get("type", "")),
                "is_binary_artifact": bn in LOCAL_BINARY_ARTIFACTS,
            }
        )
    return {"search_paths": search_paths, "items": items}


def cmd_reconcile_apply(
    p4: P4Runner,
    target_cl: str,
    new_desc: str,
    files: list[dict[str, str]],
) -> dict[str, Any]:
    if not files:
        raise P4Error("未选中任何变更文件。")
    actual_cl = target_cl
    if target_cl == "new":
        actual_cl = cmd_create_cl(p4, new_desc or "[Pending CL] Reconciled changes")["cl"]

    info: Optional[dict[str, Any]] = None
    client_root = ""
    stream_root = ""

    def _ensure_roots() -> None:
        nonlocal info, client_root, stream_root
        if info is None:
            info = p4.get_info()
            client_root = str(info.get("clientRoot") or p4.workspace)
            stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))

    by_action: dict[str, list[str]] = {"add": [], "edit": [], "delete": [], "reopen": []}
    for fi in files:
        act = str(fi.get("action", "edit")).lower()
        raw_dp = str(fi.get("depotFile") or "").strip()
        raw_cf = str(fi.get("clientFile") or "").strip()
        if not raw_dp and not raw_cf:
            continue

        if act in ("add", "branch"):
            # `p4 add -f` expects LITERAL unescaped local filesystem paths
            local_arg = raw_cf
            if not local_arg and raw_dp:
                _ensure_roots()
                local_arg = p4_helper.depot_to_local_path(raw_dp, client_root, stream_root)
            if local_arg:
                by_action["add"].append(local_arg)
        elif act == "reopen":
            p4_arg = p4_helper.to_p4_file_arg(raw_dp) if raw_dp else p4_helper.escape_p4_path(raw_cf)
            if p4_arg:
                by_action["reopen"].append(p4_arg)
        elif act == "delete":
            p4_arg = p4_helper.to_p4_file_arg(raw_dp) if raw_dp else p4_helper.escape_p4_path(raw_cf)
            if p4_arg:
                by_action["delete"].append(p4_arg)
        else:
            p4_arg = p4_helper.to_p4_file_arg(raw_dp) if raw_dp else p4_helper.escape_p4_path(raw_cf)
            if p4_arg:
                by_action["edit"].append(p4_arg)

    # For add, run `p4 add -f -c <cl>` with literal paths; for edit/delete/reopen, pass single-escaped P4 paths via `-x`
    count = 0
    if by_action["add"]:
        p4.run_batched_json(["add", "-f", "-c", actual_cl], by_action["add"])
        count += len(by_action["add"])
    if by_action["edit"]:
        p4.run_batched_json(["edit", "-c", actual_cl], by_action["edit"])
        count += len(by_action["edit"])
    if by_action["delete"]:
        p4.run_batched_json(["delete", "-c", actual_cl], by_action["delete"])
        count += len(by_action["delete"])
    if by_action["reopen"]:
        p4.run_batched_json(["reopen", "-c", actual_cl], by_action["reopen"])
        count += len(by_action["reopen"])

    return {"success": True, "cl": actual_cl, "count": count, "message": f"已将 {count} 个变更文件检入 CL {actual_cl}"}


def cmd_sync_paths(
    p4: P4Runner,
    preset_name: Optional[str],
    custom_paths: Optional[list[str]],
    force: bool,
    emitter: EventEmitter,
) -> dict[str, Any]:
    info = p4.get_info()
    client_root = str(info.get("clientRoot") or p4.workspace)
    stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))
    presets = load_reconcile_presets(client_root)
    inc_paths = custom_paths
    if inc_paths is None and preset_name:
        for pr in presets:
            if pr["name"] == preset_name:
                inc_paths = pr["include_paths"]
                break
    sync_targets = expand_preset_paths(client_root, p4.workspace, inc_paths or [])
    emitter.emit("state", phase="syncing", can_cancel=False)
    emitter.log("INFO", f"开始同步拉新（范围 {len(sync_targets)} 条，force={force}）...")

    args = ["sync", "-f"] if force else ["sync"]
    updated: list[str] = []
    warnings: list[str] = []
    raw_warning_msgs: list[str] = []

    norm_root = os.path.normpath(client_root).rstrip("/")
    total = len(sync_targets)
    auth_err_msg = ""
    for idx, target in enumerate(sync_targets, 1):
        short_target = target[len(norm_root) + 1 :] if norm_root and target.startswith(norm_root + "/") else target
        emitter.log("INFO", f"[{idx}/{total}] 拉新 {short_target}…")
        for r in p4.run_json_stream(args + [target]):
            if r.get("depotFile"):
                dp = r["depotFile"]
                act = r.get("action", "")
                rev = r.get("rev", "")
                updated.append(f"{dp}#{rev} ({act})")
            elif r.get("data"):
                msg = str(r["data"]).strip()
                low = msg.lower()
                if not msg or "up-to-date" in low or "not in client view" in low:
                    continue
                if p4_helper.is_p4_auth_error(msg):
                    auth_err_msg = msg
                    break
                warnings.append(msg)
                raw_warning_msgs.append(msg)
                emitter.log("WARN", msg)
        if auth_err_msg:
            fail_msg = f"P4 认证失败（{auth_err_msg}）。请在 Helper「设置 → Perforce」中检查用户名与密码。"
            emitter.log("FAIL", fail_msg)
            res = {
                "success": False,
                "updated_count": len(updated),
                "updated_sample": updated[:50],
                "warnings": [auth_err_msg],
                "conflict_files": [],
                "message": fail_msg,
                "error": fail_msg,
            }
            emitter.emit("result", **res)
            return res

    conflict_files: list[dict[str, Any]] = []
    if raw_warning_msgs:
        opened_map = _build_opened_map(p4)
        seen_keys: set[str] = set()
        for raw_msg in raw_warning_msgs:
            parsed = parse_sync_warning_record(raw_msg, client_root, stream_root, opened_map)
            if not parsed:
                continue
            key = (parsed.get("depotFile") or parsed.get("clientFile") or "").lower()
            if not key or key in seen_keys:
                continue
            seen_keys.add(key)
            conflict_files.append(parsed)
        conflict_files.sort(key=lambda item: (0 if item.get("is_opened") else 1, str(item.get("streamPath") or "").lower()))

    emitter.emit("sync_conflicts", conflict_files=conflict_files, updated_count=len(updated))

    msg = f"同步完成：更新 {len(updated)} 个文件"
    if conflict_files:
        msg += f"，发现 {len(conflict_files)} 个冲突文件（可在上方勾选后执行 Force Get 或移入 CL）"
    elif warnings:
        msg += f"，跳过/警告 {len(warnings)} 条"
    emitter.log("OK" if not warnings and not conflict_files else "WARN", msg)
    res = {
        "success": True,
        "updated_count": len(updated),
        "updated_sample": updated[:50],
        "warnings": warnings,
        "conflict_files": conflict_files,
        "message": msg,
    }
    emitter.emit("result", **res)
    return res


def cmd_sync_force_files(
    p4: P4Runner,
    files: list[Any],
    do_backup: bool,
    emitter: EventEmitter,
) -> dict[str, Any]:
    if not files:
        return {
            "success": False,
            "succeeded": [],
            "failed": [],
            "updated_count": 0,
            "backup_dir": "",
            "message": "未选中任何冲突文件",
        }

    info = p4.get_info()
    client_root = str(info.get("clientRoot") or p4.workspace)
    stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))
    opened_map = _build_opened_map(p4)

    emitter.emit("state", phase="syncing", can_cancel=False)

    normalized: list[dict[str, str]] = []
    seen_req: set[str] = set()
    for raw in files:
        if isinstance(raw, str):
            raw_dp = _strip_p4_rev(raw)
            cf = ""
        elif isinstance(raw, dict):
            raw_dp = _strip_p4_rev(str(raw.get("depotFile") or ""))
            cf = str(raw.get("clientFile") or "").strip()
        else:
            continue
        if not raw_dp and not cf:
            continue
        # Canonical single-escaped depot arg (never double-escape %40 -> %2540)
        if raw_dp:
            dp_arg = p4_helper.to_p4_file_arg(raw_dp)
            dp_orig = raw_dp
        else:
            dp_arg = p4_helper.local_to_depot_path(cf, client_root, stream_root)
            dp_orig = dp_arg
        if not dp_arg:
            continue
        if dp_arg.lower() in seen_req:
            continue
        seen_req.add(dp_arg.lower())
        if not cf and client_root:
            cf = p4_helper.depot_to_local_path(dp_arg, client_root, stream_root)
        normalized.append({"depotFile": dp_orig, "p4Arg": dp_arg, "clientFile": cf})

    succeeded: list[str] = []
    failed: list[dict[str, str]] = []
    to_sync: list[dict[str, str]] = []

    for item in normalized:
        dp = item["depotFile"]
        dp_arg = item["p4Arg"]
        cf = item["clientFile"]
        opened_info = (
            opened_map.get(dp_arg)
            or opened_map.get(dp_arg.lower())
            or opened_map.get(dp.lower())
            or (opened_map.get(os.path.normpath(cf).lower()) if cf else None)
        )
        if opened_info:
            cl = str(opened_info.get("change") or "default")
            act = str(opened_info.get("action") or "edit")
            cl_label = "default" if cl == "default" else f"#{cl}"
            reason = f"已在 CL {cl_label} 检出（{act}），Force Get 不会覆盖已检出文件，请先回退或移入 CL 处理"
            failed.append({"depotFile": dp, "reason": reason})
            emitter.log("WARN", f"跳过已检出文件 {p4_helper.unescape_p4_path(dp)}：{reason}")
        else:
            to_sync.append(item)

    backup_dir = ""
    if do_backup and to_sync:
        backup_items: list[tuple[str, str]] = []
        for item in to_sync:
            cf = item["clientFile"]
            if cf and os.path.isfile(cf):
                try:
                    if os.path.getsize(cf) <= 100 * 1024 * 1024:
                        backup_items.append((item["depotFile"], cf))
                except OSError:
                    pass
        if backup_items:
            backup_dir, bcnt = backup_files_to_app_support(backup_items, tag="force_sync")
            emitter.log("INFO", f"已备份 {bcnt} 个本地修改文件至 {backup_dir}")

    if to_sync:
        emitter.log("INFO", f"正在对 {len(to_sync)} 个未检出冲突文件执行 p4 sync -f…")
        key_to_orig: dict[str, str] = {}
        esc_items: list[str] = []
        for item in to_sync:
            dp = item["depotFile"]
            esc = item["p4Arg"]
            key_to_orig[esc.lower()] = dp
            key_to_orig[dp.lower()] = dp
            key_to_orig[p4_helper.unescape_p4_path(esc).lower()] = dp
            esc_items.append(esc)

        succeeded_low: set[str] = set()
        failed_low: dict[str, str] = {}
        unmatched_errors: list[str] = []

        for idx in range(0, len(esc_items), CHUNK_SIZE):
            chunk = esc_items[idx : idx + CHUNK_SIZE]
            for r in p4.run_json_stream(["sync", "-f"], arg_file_lines=chunk):
                dp_rec = _strip_p4_rev(str(r.get("depotFile") or ""))
                if dp_rec:
                    orig = (
                        key_to_orig.get(dp_rec.lower())
                        or key_to_orig.get(p4_helper.unescape_p4_path(dp_rec).lower())
                        or dp_rec
                    )
                    if orig.lower() not in succeeded_low:
                        succeeded_low.add(orig.lower())
                        succeeded.append(orig)
                    act = str(r.get("action") or "updated")
                    rev = str(r.get("rev") or "")
                    emitter.log("OK", f"已强制同步：{p4_helper.unescape_p4_path(orig)}#{rev} ({act})")
                elif r.get("data"):
                    msg_line = str(r["data"]).strip()
                    if not msg_line:
                        continue
                    low_line = msg_line.lower()
                    m_dp = re.match(r"^(//.+?)(?:#(?:\d+|none|head))?\s+-\s+(.+)$", msg_line)
                    if m_dp:
                        dp_msg = m_dp.group(1).strip()
                        detail_msg = m_dp.group(2).strip()
                        orig = (
                            key_to_orig.get(dp_msg.lower())
                            or key_to_orig.get(p4_helper.unescape_p4_path(dp_msg).lower())
                            or dp_msg
                        )
                        if "up-to-date" in low_line:
                            if orig.lower() not in succeeded_low:
                                succeeded_low.add(orig.lower())
                                succeeded.append(orig)
                        else:
                            failed_low[orig.lower()] = detail_msg
                            emitter.log("FAIL", f"Force Get 失败 {p4_helper.unescape_p4_path(orig)}：{detail_msg}")
                    else:
                        unmatched_errors.append(msg_line)
                        emitter.log("FAIL", msg_line)

        for item in to_sync:
            dp = item["depotFile"]
            k = dp.lower()
            if k in succeeded_low:
                continue
            reason = failed_low.get(k) or (unmatched_errors[0] if len(to_sync) == 1 and unmatched_errors else "Force Get 未成功（可能无权限或本地锁定）")
            failed.append({"depotFile": dp, "reason": reason})

    ok = len(failed) == 0
    if ok:
        summary = f"Force Get 完成：成功强制更新 {len(succeeded)} 个文件"
    elif succeeded:
        summary = f"Force Get 部分完成：成功 {len(succeeded)} 个，失败/跳过 {len(failed)} 个"
    else:
        summary = f"Force Get 失败：{len(failed)} 个文件未能更新"
    emitter.log("OK" if ok else ("WARN" if succeeded else "FAIL"), summary)

    res = {
        "success": ok,
        "succeeded": succeeded,
        "failed": failed,
        "updated_count": len(succeeded),
        "backup_dir": backup_dir,
        "message": summary,
    }
    emitter.emit("result", **res)
    return res


# ---------------------------------------------------------------------------
# Checked Submit / Test-Only Workflow
# ---------------------------------------------------------------------------

def _decorate_jobs(jobs: list[dict[str, Any]], jenkins_url: str = "") -> list[dict[str, Any]]:
    base = jenkins_url.rstrip("/")
    out: list[dict[str, Any]] = []
    for j in jobs or []:
        jj = str(j.get("jenkins_job", ""))
        bid = j.get("build_id")
        c_url = f"{base}/job/{jj}/{bid}/console" if (base and jj and bid) else ""
        out.append(
            {
                "check_name": str(j.get("check_name", "")),
                "jenkins_job": jj,
                "status": str(j.get("status", "pending")),
                "build_id": str(bid) if bid is not None else "",
                "console_url": c_url,
                "error": str(j.get("error", "") or ""),
            }
        )
    return out


def cmd_submit(
    p4: P4Runner,
    cl: str,
    mode: str,
    desc_override: Optional[str],
    multi_cls: list[str],
    skip_check: bool,
    no_tag: bool,
    check_server_url: Optional[str],
    emitter: EventEmitter,
    fence: SubmitControlFence,
) -> dict[str, Any]:
    start_stdin_control_listener(fence, emitter)
    t0 = time.time()

    info = p4.get_info()
    p4port = p4.get_configured_port(info)
    p4user = str(info.get("userName") or p4.p4user or "")
    p4client = str(info.get("clientName") or p4.p4client or "")
    client_root = str(info.get("clientRoot") or p4.workspace)
    stream_root = p4.resolve_stream_root(str(info.get("clientStream") or ""))
    ws_defaults = _load_workspace_submit_defaults(client_root or p4.workspace)
    cs_url = check_server_url or ws_defaults["check_server_url"]
    jenkins_url = ws_defaults["jenkins_url"]
    cs = CheckServerClient(cs_url, api_key=ws_defaults["api_key"])

    is_test_only = (mode == "test")
    task_id: Optional[str] = None
    snapshot_before: Optional[SubmitConsistencySnapshot] = None

    def fail_out(msg: str, diffs: Optional[list[str]] = None) -> dict[str, Any]:
        if task_id and not fence.is_committed():
            try:
                cs.notify_submit_complete(task_id, "", False)
            except Exception:
                pass
        if diffs:
            emitter.emit("consistency_diff", diffs=diffs)
        emitter.log("FAIL", msg)
        res = {
            "success": False,
            "mode": mode,
            "cl": cl,
            "submitted_cl": "",
            "task_id": task_id or "",
            "consistency_diffs": diffs or [],
            "message": msg,
            "elapsed": round(time.time() - t0, 2),
        }
        emitter.emit("result", **res)
        return res

    # 1. Handle default CL -> create a new numbered CL if submitting/testing
    work_cl = cl
    opened, _ = fetch_cl_opened_and_shelf(p4, work_cl, stream_root)
    if not opened:
        return fail_out(f"CL {work_cl} 中没有任何待提交文件。")

    if work_cl == "default":
        clean_desc = (desc_override or "").strip()
        if not clean_desc:
            return fail_out("提交 default CL 必须填写非空提交描述。")
        if is_test_only:
            return fail_out("default CL 不能直接测试，请先将文件移动到编号 CL 或新建 CL。")
        created = cmd_create_cl(p4, clean_desc)
        work_cl = created["cl"]
        p4.run_batched_json(["reopen", "-c", work_cl], [p4_helper.to_p4_file_arg(f["depotFile"]) for f in opened])
        emitter.log("INFO", f"已从 default 移动 {len(opened)} 个文件至新建 CL {work_cl}")
        opened, _ = fetch_cl_opened_and_shelf(p4, work_cl, stream_root)

    # Check unresolved conflicts
    unresolved = [f["depotFile"] for f in opened if f["unresolved"]]
    if unresolved:
        return fail_out(f"CL {work_cl} 存在 {len(unresolved)} 个未 resolve 冲突文件（如 {os.path.basename(unresolved[0])}），请先解决冲突。")

    # Check skip-check path (explicit fast submit without CheckServer)
    if skip_check:
        if is_test_only:
            return fail_out("仅测试模式不支持跳过检查。")
        if desc_override is not None:
            final_desc = desc_override if no_tag else ensure_submit_tool_tag(desc_override)
            cmd_update_desc(p4, work_cl, final_desc)
        elif not no_tag:
            cur_spec = next((r for r in p4.run_json(["change", "-o", work_cl]) if "Description" in r), {})
            cmd_update_desc(p4, work_cl, ensure_submit_tool_tag(str(cur_spec.get("Description", ""))))

        emitter.emit("state", phase="committing", can_cancel=False)
        to_bk = [(f["depotFile"], f["clientFile"]) for f in opened if f["action"] not in ("delete", "move/delete")]
        if to_bk:
            bdir, bcnt = backup_files_to_app_support(to_bk, tag=f"submit_cl{work_cl}", keep_batches=5)
            emitter.log("INFO", f"已备份 {bcnt} 个文件至 AppSupport/{os.path.basename(bdir)}")
        p4.run_text(["shelve", "-d", "-c", work_cl], allow_fail=True)
        _, sub_out, _ = p4.run_text(["submit", "-c", work_cl], timeout=300)
        m = re.search(r"Change\s+(\d+)\s+(?:renamed change (\d+)\s+and\s+)?submitted", sub_out)
        submitted_id = (m.group(2) or m.group(1)) if m else work_cl
        msg = f"已直接提交 CL {submitted_id}（跳过检查）"
        emitter.log("OK", msg)
        res = {"success": True, "mode": mode, "cl": work_cl, "submitted_cl": submitted_id, "task_id": "", "message": msg, "elapsed": round(time.time() - t0, 2)}
        emitter.emit("result", **res)
        return res

    # 2. Fetch CheckServer rules & run Conflict / Rule matching
    emitter.emit("state", phase="matching_rules", can_cancel=True)
    try:
        rules = cs.get_rules()
    except Exception as e:
        return fail_out(f"无法获取 CheckServer 检查规则（{cs_url}）：{e}")

    matcher = CheckRuleMatcher(rules)
    match_res = matcher.determine_checks([{"depotFile": f["streamPath"], "action": f["action"]} for f in opened])
    if match_res["conflict_checks"]:
        msgs = [c["message"] for c in match_res["conflict_checks"]]
        return fail_out("触发提交互斥规则阻断：\n" + "\n".join(msgs))

    server_checks = match_res["server_checks"]
    auto_submit_checks = match_res["auto_submit_checks"]
    emitter.log("INFO", f"匹配检查项：服务端 {len(server_checks)} 项，提交后自动触发 {len(auto_submit_checks)} 项")

    # 3. Lock Description (apply desc_override + [Submit By SubmitTool] BEFORE shelve & snapshot)
    cur_specs = p4.run_json(["change", "-o", work_cl])
    cur_spec = next((r for r in cur_specs if "Description" in r), {})
    raw_desc = desc_override if desc_override is not None else str(cur_spec.get("Description", ""))
    locked_desc = raw_desc.rstrip() if no_tag else ensure_submit_tool_tag(raw_desc)
    if not locked_desc.strip():
        return fail_out("提交描述不能为空。")
    if locked_desc.rstrip() != str(cur_spec.get("Description", "")).rstrip():
        cmd_update_desc(p4, work_cl, locked_desc)
        emitter.log("INFO", f"已锁定 CL {work_cl} 提交描述（含 {SUBMIT_TOOL_TAG}）")

    # 4. Refresh shelf & build initial SubmitConsistencySnapshot (fail-closed)
    emitter.emit("state", phase="shelving_snapshot", can_cancel=True)
    emitter.log("INFO", f"正在刷新 CL {work_cl} 搁置并建立一致性快照...")
    try:
        cmd_shelve(p4, work_cl, delete=False)
        snapshot_before = build_consistency_snapshot(p4, work_cl, p4port, p4user, p4client)
    except Exception as e:
        return fail_out(f"搁置或一致性快照建立失败（{work_cl}）: {e}")

    emitter.log("OK", f"一致性快照已锁定：{len(snapshot_before.opened)} 个 opened / {len(snapshot_before.shelf)} 个 shelf 文件")

    # 5. Enqueue & poll CheckServer if needed
    need_server = bool(server_checks) or bool(multi_cls)
    latest_task: dict[str, Any] = {}
    if need_server:
        emitter.emit("state", phase="enqueuing", can_cancel=True)
        is_multi = len(multi_cls) > 1
        try:
            enq = cs.enqueue(
                change_id=work_cl,
                port=p4port,
                user=p4user,
                client=p4client,
                is_multi_change=is_multi,
                change_ids=multi_cls if is_multi else [],
            )
            task_id = str(enq.get("task_id", "")).strip()
            if not task_id:
                return fail_out(f"CheckServer 入队未返回 task_id: {enq}")
        except Exception as e:
            return fail_out(f"CheckServer 入队失败: {e}")

        snapshot_before.task_id = task_id
        fence.set_task_id(task_id)

        def _stop_remote() -> None:
            if task_id:
                try:
                    cs.stop_task(task_id)
                except Exception:
                    pass

        fence.set_cancel_callback(_stop_remote)
        emitter.log("INFO", f"已提交检查任务 task_id={task_id}，等待 CheckServer 调度...")

        last_status = ""
        running_since: Optional[float] = None
        poll_interval = 2.0
        while True:
            if fence.is_cancel_requested():
                return fail_out("检查已被用户取消。")

            try:
                latest_task = cs.get_task_status(task_id)
            except Exception as e:
                return fail_out(f"轮询 CheckServer 状态失败: {e}")

            st = str(latest_task.get("status", "")).lower()
            checks_list = _decorate_jobs(latest_task.get("checks", []), jenkins_url)
            submits_list = _decorate_jobs(latest_task.get("submits", []), jenkins_url)
            emitter.emit("checks", checks=checks_list, submits=submits_list, task_status=st, task_id=task_id)

            if st != last_status:
                emitter.log("INFO", f"CheckServer 任务状态 → {st}")
                last_status = st
                if st == "running":
                    running_since = time.time()

            if st == "queued":
                try:
                    q_info = cs.get_queue_tasks()
                    q_tasks = q_info.get("tasks", [])
                    pos = next((idx + 1 for idx, t in enumerate(q_tasks) if str(t.get("task_id")) == task_id), 0)
                    emitter.emit("queue", total=q_info.get("total", len(q_tasks)), position=pos)
                except Exception:
                    pass

            if st == "waiting_submit":
                emitter.log("OK", "服务端预检查全部通过（waiting_submit）！")
                break
            if st in ("success", "failure", "failed", "aborted", "error"):
                if st == "success" and is_test_only:
                    break
                err_detail = str(latest_task.get("error") or "")
                failed_jobs = [c for c in checks_list if c["status"].lower() in ("failure", "failed", "error", "aborted")]
                if failed_jobs:
                    err_detail += "\n" + "\n".join(
                        f"- {j['check_name']} ({j['status']}): {j['console_url'] or j['error']}" for j in failed_jobs
                    )
                return fail_out(f"服务端检查未通过（状态={st}）{': ' + err_detail if err_detail else ''}")

            if running_since and time.time() - running_since > 600:
                _stop_remote()
                return fail_out("CheckServer 检查运行超过 600s 超时，已中止任务。")

            emitter.emit("state", phase=f"check_{st or 'polling'}", can_cancel=True)
            time.sleep(poll_interval)
    else:
        emitter.log("INFO", "无匹配的服务端预检查项，直接进入一致性校验")

    # Verify CheckServer task identity binding if a task ran
    if need_server and latest_task:
        rtid = str(latest_task.get("task_id", ""))
        matched_ids = [str(x) for x in (latest_task.get("matched_change_ids") or [latest_task.get("change_id") or work_cl])]
        if rtid != task_id or work_cl not in matched_ids:
            return fail_out(f"服务端任务身份核验不匹配：task={rtid} vs {task_id}, cl={matched_ids}")

    # 6. Test-only mode: verify consistency once more, notify, NO shelve delete / submit
    if is_test_only:
        emitter.emit("state", phase="verifying_consistency", can_cancel=True)
        try:
            snapshot_after = build_consistency_snapshot(p4, work_cl, p4port, p4user, p4client, task_id=task_id)
            diffs = diff_submit_consistency_snapshot(snapshot_before, snapshot_after)
        except Exception as e:
            return fail_out(f"测试后一致性复核异常: {e}")

        if diffs:
            return fail_out("测试检查通过后发现本地/搁置内容被修改，一致性校验未通过：", diffs=diffs)

        if task_id:
            try:
                cs.notify_submit_complete(task_id, "", True)
            except Exception as e:
                emitter.log("WARN", f"通知测试完成失败: {e}")
        msg = f"CL {work_cl} 测试通过且一致性校验无误（未删除搁置、未执行提交）"
        emitter.log("OK", msg)
        res = {"success": True, "mode": mode, "cl": work_cl, "submitted_cl": "", "task_id": task_id or "", "message": msg, "elapsed": round(time.time() - t0, 2)}
        emitter.emit("result", **res)
        return res

    # 7. Real Submit (`execute_checked_submit`):
    #    Backup -> Final Consistency Validation -> Commit Fence -> shelve -d -> submit -> notify
    emitter.emit("state", phase="backing_up", can_cancel=True)
    try:
        to_bk = [
            (item.depot_file, item.client_file)
            for item in snapshot_before.opened.values()
            if item.action not in ("delete", "move/delete")
        ]
        if to_bk:
            bdir, bcnt = backup_files_to_app_support(to_bk, tag=f"submit_cl{work_cl}", keep_batches=5)
            emitter.log("INFO", f"已备份 {bcnt} 个文件到 AppSupport/{os.path.basename(bdir)}")
    except Exception as e:
        return fail_out(f"提交前备份失败（fail-closed）: {e}")

    emitter.emit("state", phase="verifying_consistency", can_cancel=True)
    try:
        snapshot_after = build_consistency_snapshot(p4, work_cl, p4port, p4user, p4client, task_id=task_id)
        diffs = diff_submit_consistency_snapshot(snapshot_before, snapshot_after)
    except Exception as e:
        return fail_out(f"提交前终极一致性校验异常: {e}")

    if diffs:
        return fail_out("一致性守卫拦截提交（检查期间工作区或搁置发生变化，已保留 shelve 未提交）：", diffs=diffs)

    # Irreversible Commit Fence
    if not fence.enter_commit():
        return fail_out("在最终提交前收到取消信号，已安全终止（未删 shelve、未提交）。")

    emitter.emit("state", phase="committing", can_cancel=False)
    emitter.log("INFO", f"一致性校验通过，正在清理 CL {work_cl} 搁置并提交至 Perforce...")
    try:
        p4.run_text(["shelve", "-d", "-c", work_cl], allow_fail=True)
        _, sub_out, sub_err = p4.run_text(["submit", "-c", work_cl], timeout=300)
        combined = sub_out + "\n" + sub_err
        m = re.search(r"Change\s+(\d+)\s+(?:renamed change (\d+)\s+and\s+)?submitted", combined)
        submitted_id = (m.group(2) or m.group(1)) if m else work_cl
    except Exception as e:
        if task_id:
            try:
                cs.notify_submit_complete(task_id, "", False)
            except Exception:
                pass
        return fail_out(f"p4 submit -c {work_cl} 失败: {e}")

    emitter.log("OK", f"Perforce 提交成功！Submitted CL: {submitted_id}")

    # 8. Notify CheckServer + wait for auto_submit if any
    if task_id:
        emitter.emit("state", phase="notifying_server", can_cancel=False)
        try:
            cs.notify_submit_complete(task_id, submitted_id, True)
        except Exception as e:
            emitter.log("WARN", f"已提交至 Perforce（CL {submitted_id}），但通知 CheckServer 失败: {e}")

        if auto_submit_checks:
            emitter.log("INFO", f"正在等待服务端自动提交任务（{', '.join(a['check_name'] for a in auto_submit_checks)}）...")
            deadline = time.time() + 600
            while time.time() < deadline:
                try:
                    tinfo = cs.get_task_status(task_id)
                except Exception:
                    break
                st = str(tinfo.get("status", "")).lower()
                checks_list = _decorate_jobs(tinfo.get("checks", []), jenkins_url)
                submits_list = _decorate_jobs(tinfo.get("submits", []), jenkins_url)
                emitter.emit("checks", checks=checks_list, submits=submits_list, task_status=st, task_id=task_id)
                if st in ("success", "failure", "failed", "aborted", "error"):
                    if st == "success":
                        emitter.log("OK", "服务端自动提交任务完成！")
                    else:
                        emitter.log("WARN", f"主 CL 已提交（{submitted_id}），但自动提交子任务状态为 {st}")
                    break
                time.sleep(2.0)

    msg = f"提交成功！CL {submitted_id} 已入库。"
    res = {
        "success": True,
        "mode": mode,
        "cl": work_cl,
        "submitted_cl": submitted_id,
        "task_id": task_id or "",
        "consistency_diffs": [],
        "message": msg,
        "elapsed": round(time.time() - t0, 2),
    }
    emitter.emit("result", **res)
    return res


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------

def _load_json_list_arg(path: str) -> list[Any]:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, list):
        raise ValueError(f"Expected JSON array in {path}")
    return data


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="XYY Mac Native P4 SubmitTool Engine")
    parser.add_argument("--workspace", default="")
    parser.add_argument("--port", default=None)
    parser.add_argument("--user", default=None)
    parser.add_argument("--client", default=None)
    parser.add_argument("--check-server", default=None)

    sub = parser.add_subparsers(dest="cmd", required=True)

    p_info = sub.add_parser("info")
    p_info.add_argument("--json", action="store_true")

    p_lcls = sub.add_parser("list-cls")
    p_lcls.add_argument("--json", action="store_true")

    p_det = sub.add_parser("cl-detail")
    p_det.add_argument("--cl", required=True)
    p_det.add_argument("--json", action="store_true")

    p_cr = sub.add_parser("create-cl")
    p_cr.add_argument("--desc", required=True)
    p_cr.add_argument("--json", action="store_true")

    p_up = sub.add_parser("update-desc")
    p_up.add_argument("--cl", required=True)
    p_up.add_argument("--desc", required=True)
    p_up.add_argument("--json", action="store_true")

    p_del = sub.add_parser("delete-cl")
    p_del.add_argument("--cl", required=True)
    p_del.add_argument("--delete-shelf", action="store_true")
    p_del.add_argument("--json", action="store_true")

    p_mv = sub.add_parser("move-files")
    p_mv.add_argument("--target-cl", required=True)
    p_mv.add_argument("--new-desc", default="")
    p_mv.add_argument("--files-json", required=True)
    p_mv.add_argument("--json", action="store_true")

    p_rv = sub.add_parser("revert-files")
    p_rv.add_argument("--cl", required=True)
    p_rv.add_argument("--unchanged-only", action="store_true")
    p_rv.add_argument("--files-json", default=None)
    p_rv.add_argument("--json", action="store_true")

    p_sh = sub.add_parser("shelve")
    p_sh.add_argument("--cl", required=True)
    p_sh.add_argument("--delete", action="store_true")
    p_sh.add_argument("--json", action="store_true")

    p_rp = sub.add_parser("reconcile-preview")
    p_rp.add_argument("--preset", default=None)
    p_rp.add_argument("--paths-json", default=None)
    p_rp.add_argument("--json", action="store_true")

    p_ra = sub.add_parser("reconcile-apply")
    p_ra.add_argument("--target-cl", required=True)
    p_ra.add_argument("--new-desc", default="")
    p_ra.add_argument("--files-json", required=True)
    p_ra.add_argument("--json", action="store_true")

    p_sy = sub.add_parser("sync-paths")
    p_sy.add_argument("--preset", default=None)
    p_sy.add_argument("--paths-json", default=None)
    p_sy.add_argument("--force", action="store_true")
    p_sy.add_argument("--stream", action="store_true")
    p_sy.add_argument("--json", action="store_true")

    p_sf = sub.add_parser("sync-force-files")
    p_sf.add_argument("--files-json", required=True)
    p_sf.add_argument("--no-backup", action="store_true")
    p_sf.add_argument("--stream", action="store_true")
    p_sf.add_argument("--json", action="store_true")

    p_sub = sub.add_parser("submit")
    p_sub.add_argument("--cl", required=True)
    p_sub.add_argument("--mode", choices=["test", "submit"], default="submit")
    p_sub.add_argument("--desc", default=None)
    p_sub.add_argument("--multi-cls", default="")
    p_sub.add_argument("--skip-check", action="store_true")
    p_sub.add_argument("--no-tag", action="store_true")
    p_sub.add_argument("--stream", action="store_true")
    p_sub.add_argument("--json", action="store_true")

    # Release Merge (P4 Merge) subcommands
    p_mm = sub.add_parser("merge-meta")
    p_mm.add_argument("--json", action="store_true")

    p_mcc = sub.add_parser("merge-create-client")
    p_mcc.add_argument("--target-stream", required=True)
    p_mcc.add_argument("--client-name", default="")
    p_mcc.add_argument("--root-dir", default="")
    p_mcc.add_argument("--json", action="store_true")

    p_mc = sub.add_parser("merge-candidates")
    p_mc.add_argument("--source-stream", default="//xyy_project/dev")
    p_mc.add_argument("--target-stream", required=True)
    p_mc.add_argument("--target-client", default="")
    p_mc.add_argument("--limit", type=int, default=50)
    p_mc.add_argument("--author", default="")
    p_mc.add_argument("--json", action="store_true")

    p_mp = sub.add_parser("merge-preflight")
    p_mp.add_argument("--source-stream", default="//xyy_project/dev")
    p_mp.add_argument("--target-stream", required=True)
    p_mp.add_argument("--target-client", required=True)
    p_mp.add_argument("--cls-json", required=True)
    p_mp.add_argument("--mode", choices=["pending", "submit"], default="pending")
    p_mp.add_argument("--include-art-only", action="store_true")
    p_mp.add_argument("--allow-no-tapd", action="store_true")
    p_mp.add_argument("--json", action="store_true")

    p_mr = sub.add_parser("merge-run")
    p_mr.add_argument("--source-stream", default="//xyy_project/dev")
    p_mr.add_argument("--target-stream", required=True)
    p_mr.add_argument("--target-client", required=True)
    p_mr.add_argument("--cls-json", required=True)
    p_mr.add_argument("--strategy", choices=["am_fallback_at", "force_at"], default="am_fallback_at")
    p_mr.add_argument("--auto-submit", action="store_true")
    p_mr.add_argument("--pending-only", action="store_true")
    p_mr.add_argument("--include-art-only", action="store_true")
    p_mr.add_argument("--allow-no-tapd", action="store_true")
    p_mr.add_argument("--stream", action="store_true")
    p_mr.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    resolved_ws = resolve_submit_workspace(
        args.workspace,
        port=args.port or None,
        user=args.user or None,
        client=args.client or None,
    )
    p4 = P4Runner(
        workspace=resolved_ws,
        p4port=args.port or None,
        p4user=args.user or None,
        p4client=args.client or None,
    )

    agent_tracked = args.cmd not in (
        "info", "list-cls", "cl-detail", "reconcile-preview",
        "merge-meta", "merge-candidates", "merge-preflight",
    )
    emitter: Optional[EventEmitter] = None
    if agent_tracked and agent_event_log is not None:
        agent_event_log.emit_agent_event(
            module="submit",
            action=args.cmd,
            event="start",
            level="INFO",
            message=f"▶ xyy-submit {args.cmd}",
        )

    try:
        if args.cmd == "info":
            res = cmd_info(p4, args.check_server)
        elif args.cmd == "list-cls":
            res = cmd_list_cls(p4)
        elif args.cmd == "cl-detail":
            res = cmd_cl_detail(p4, args.cl, args.check_server)
        elif args.cmd == "create-cl":
            res = cmd_create_cl(p4, args.desc)
        elif args.cmd == "update-desc":
            res = cmd_update_desc(p4, args.cl, args.desc)
        elif args.cmd == "delete-cl":
            res = cmd_delete_cl(p4, args.cl, args.delete_shelf)
        elif args.cmd == "move-files":
            files = [str(x) for x in _load_json_list_arg(args.files_json)]
            res = cmd_move_files(p4, args.target_cl, args.new_desc, files)
        elif args.cmd == "revert-files":
            files = [str(x) for x in _load_json_list_arg(args.files_json)] if args.files_json else None
            res = cmd_revert_files(p4, args.cl, args.unchanged_only, files)
        elif args.cmd == "shelve":
            res = cmd_shelve(p4, args.cl, args.delete)
        elif args.cmd == "reconcile-preview":
            paths = [str(x) for x in _load_json_list_arg(args.paths_json)] if args.paths_json else None
            res = cmd_reconcile_preview(p4, args.preset, paths)
        elif args.cmd == "reconcile-apply":
            items = list(_load_json_list_arg(args.files_json))
            res = cmd_reconcile_apply(p4, args.target_cl, args.new_desc, items)
        elif args.cmd == "sync-paths":
            paths = [str(x) for x in _load_json_list_arg(args.paths_json)] if args.paths_json else None
            emitter = EventEmitter(stream=args.stream, agent_action=args.cmd)
            res = cmd_sync_paths(p4, args.preset, paths, args.force, emitter)
            if args.stream:
                return 0 if res.get("success") else 1
        elif args.cmd == "sync-force-files":
            items = list(_load_json_list_arg(args.files_json))
            emitter = EventEmitter(stream=args.stream, agent_action=args.cmd)
            res = cmd_sync_force_files(p4, items, not args.no_backup, emitter)
            if args.stream:
                return 0 if res.get("success") else 1
        elif args.cmd == "submit":
            emitter = EventEmitter(stream=args.stream, agent_action=args.cmd)
            fence = SubmitControlFence()
            mcls = [x.strip() for x in args.multi_cls.split(",") if x.strip()]
            res = cmd_submit(
                p4=p4,
                cl=args.cl,
                mode=args.mode,
                desc_override=args.desc,
                multi_cls=mcls,
                skip_check=args.skip_check,
                no_tag=args.no_tag,
                check_server_url=args.check_server,
                emitter=emitter,
                fence=fence,
            )
            if args.stream:
                return 0 if res.get("success") else 1
        elif args.cmd == "merge-meta":
            import xyy_p4_merge
            res = xyy_p4_merge.cmd_merge_meta(p4)
        elif args.cmd == "merge-create-client":
            import xyy_p4_merge
            res = xyy_p4_merge.cmd_merge_create_client(
                p4,
                target_stream=args.target_stream,
                client_name=args.client_name,
                root_dir=args.root_dir,
            )
        elif args.cmd == "merge-candidates":
            import xyy_p4_merge
            res = xyy_p4_merge.cmd_merge_candidates(
                p4,
                source_stream=args.source_stream,
                target_stream=args.target_stream,
                target_client=args.target_client,
                limit=args.limit,
                author=args.author,
            )
        elif args.cmd == "merge-preflight":
            import xyy_p4_merge
            cl_list = [str(x) for x in _load_json_list_arg(args.cls_json)]
            res = xyy_p4_merge.cmd_merge_preflight(
                p4,
                source_stream=args.source_stream,
                target_stream=args.target_stream,
                target_client=args.target_client,
                cl_list=cl_list,
                mode=args.mode,
                exclude_art_only=not args.include_art_only,
                allow_no_tapd=args.allow_no_tapd,
            )
        elif args.cmd == "merge-run":
            import xyy_p4_merge
            cl_list = [str(x) for x in _load_json_list_arg(args.cls_json)]
            emitter = EventEmitter(stream=args.stream, agent_action=args.cmd)
            fence = SubmitControlFence()
            start_stdin_control_listener(fence, emitter)
            auto_sub = bool(args.auto_submit and not args.pending_only)
            res = xyy_p4_merge.cmd_merge_run(
                p4=p4,
                source_stream=args.source_stream,
                target_stream=args.target_stream,
                target_client=args.target_client,
                cl_list=cl_list,
                strategy=args.strategy,
                auto_submit=auto_sub,
                exclude_art_only=not args.include_art_only,
                allow_no_tapd=args.allow_no_tapd,
                emitter=emitter,
                fence=fence,
            )
            if args.stream:
                return 0 if res.get("success") else 1
        else:
            raise P4Error(f"Unknown subcommand: {args.cmd}")

        if agent_tracked and agent_event_log is not None and not (emitter and emitter._agent_result_emitted):
            ok = bool(res.get("success", True))
            msg = str(res.get("message") or (f"xyy-submit {args.cmd} 完成" if ok else f"xyy-submit {args.cmd} 失败"))
            agent_event_log.emit_agent_event(
                module="submit",
                action=args.cmd,
                event="result",
                level="OK" if ok else "FAIL",
                message=msg,
                success=ok,
            )

        sys.stdout.write(json.dumps(res, ensure_ascii=False, indent=2 if not args.json else None) + "\n")
        if args.cmd == "sync-force-files" and args.json:
            return 0
        return 0 if res.get("success", True) else 1
    except Exception as e:
        err_obj = {"success": False, "error": str(e), "message": str(e)}
        if agent_tracked and agent_event_log is not None and not (emitter and emitter._agent_result_emitted):
            agent_event_log.emit_agent_event(
                module="submit",
                action=args.cmd,
                event="result",
                level="FAIL",
                message=str(e),
                success=False,
            )
        if getattr(args, "stream", False):
            sys.stdout.write(json.dumps({"event": "result", **err_obj}, ensure_ascii=False) + "\n")
        else:
            sys.stdout.write(json.dumps(err_obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()
        return 1


if __name__ == "__main__":
    sys.exit(main())
