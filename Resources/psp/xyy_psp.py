#!/usr/bin/env python3
"""
Mac-native PSP Server Version & Resource Tool backend for XYY_Mac_Helper.

Pure Python 3.9+ stdlib implementation using macOS native OpenSSH
(ControlMaster multiplexing + SSH_ASKPASS without exposing credentials in argv),
dynamically reading Server.xml / Command.xml / ButtonCfg.xml / ResPathCfg.xml /
OtherCfg.xml / PspCfg.xml from the user's local P4 workspace at runtime.
Zero hardcoded server IPs, passwords, or proprietary data.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import io
import json
import os
import re
import shlex
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from typing import Any, Iterator, Optional

_RESOURCES_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _RESOURCES_DIR not in sys.path:
    sys.path.insert(0, _RESOURCES_DIR)
import p4_helper
try:
    import agent_event_log
except Exception:
    agent_event_log = None


APP_SUPPORT_DIR = os.path.expanduser("~/Library/Application Support/XYY_Mac_Helper")
PSP_STATE_DIR = os.path.join(APP_SUPPORT_DIR, "psp")
PSP_STATE_PATH = os.path.join(PSP_STATE_DIR, "state.json")
PSP_AUDIT_DIR = os.path.join(PSP_STATE_DIR, "audit")
PSP_CTL_ROOT = "/tmp/xyy_psp_ctl"


# ---------------------------------------------------------------------------
# Event Stream Emitter (compatible with XYY_Mac_Helper Swift streaming)
# ---------------------------------------------------------------------------

class EventEmitter:
    def __init__(
        self,
        stream: bool = False,
        agent_action: str = "",
        agent_server: str = "",
        agent_enabled: bool = True,
    ) -> None:
        self.stream = stream
        self.agent_action = agent_action
        self.agent_server = agent_server
        self.agent_enabled = agent_enabled
        self._agent_result_emitted = False

    @staticmethod
    def _ts() -> str:
        return time.strftime("%H:%M:%S")

    def emit(self, event: str, **payload: Any) -> None:
        if self.agent_enabled and agent_event_log is not None:
            if event == "log":
                agent_event_log.emit_agent_event(
                    module="psp",
                    action=self.agent_action or "psp",
                    event="log",
                    level=str(payload.get("level") or "INFO"),
                    message=str(payload.get("message") or ""),
                    server=self.agent_server,
                )
            elif event == "result":
                self._agent_result_emitted = True
                ok = payload.get("success")
                msg = str(payload.get("message") or payload.get("error") or ("执行完成" if ok else "执行失败"))
                extra = {
                    "service_state": payload.get("service_state"),
                    "version_summary": payload.get("version_summary"),
                }
                agent_event_log.emit_agent_event(
                    module="psp",
                    action=self.agent_action or "psp",
                    event="result",
                    level="OK" if ok else "FAIL",
                    message=msg,
                    server=str(payload.get("server") or self.agent_server),
                    success=ok,
                    extra=extra,
                )
        if not self.stream:
            return
        obj = {"event": event, "ts": self._ts(), **payload}
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()

    def log(self, level: str, message: str) -> None:
        self.emit("log", level=level, message=message)


def _audit_log(action: str, server: str, detail: str = "") -> None:
    try:
        os.makedirs(PSP_AUDIT_DIR, exist_ok=True)
        path = os.path.join(PSP_AUDIT_DIR, f"psp_audit_{time.strftime('%Y%m%d')}.log")
        ts = time.strftime("%Y-%m-%d %H:%M:%S")
        with open(path, "a", encoding="utf-8") as f:
            f.write(f"[{ts}] server={server} action={action} {detail}\n")
    except Exception:
        pass


# ---------------------------------------------------------------------------
# Workspace & XML Configuration Loader (Zero hardcoded secrets)
# ---------------------------------------------------------------------------

def resolve_psp_dir(workspace_root: str) -> str:
    ws = os.path.normpath((workspace_root or "").strip())
    candidates = [
        os.path.join(ws, "client/dev/design/tools/psp_cs"),
        os.path.join(ws, "dev/design/tools/psp_cs"),
        os.path.join(ws, "design/tools/psp_cs"),
        ws,
    ]
    for c in candidates:
        if c and os.path.isfile(os.path.join(c, "Server.xml")):
            return c
    return os.path.join(ws, "client/dev/design/tools/psp_cs")


def _norm_rel_path(base_dir: str, win_rel: str) -> str:
    rel = (win_rel or "").replace("\\", "/").strip()
    if not rel:
        return base_dir
    return os.path.normpath(os.path.join(base_dir, rel))


def decode_command_template(content: str) -> str:
    """Decode Command.xml escaping: `##` -> `&&`, `#` -> `&` (per line 1 comment)."""
    s = (content or "").strip()
    # Replace double first using a placeholder, then single
    placeholder = "\x00ANDAND\x00"
    s = s.replace("##", placeholder).replace("#", "&").replace(placeholder, "&&")
    return s


def load_servers(psp_dir: str) -> list[dict[str, Any]]:
    path = os.path.join(psp_dir, "Server.xml")
    if not os.path.isfile(path):
        return []
    tree = ET.parse(path)
    root = tree.getroot()
    servers: list[dict[str, Any]] = []
    for srv in root.findall("server"):
        name = (srv.findtext("name") or "").strip()
        if not name:
            continue
        ssh = srv.find("ssh")
        svc = srv.find("service")
        ssh_ip = (ssh.findtext("ip") if ssh is not None else "") or ""
        ssh_port_raw = (ssh.findtext("port") if ssh is not None else "22") or "22"
        ssh_user = (ssh.findtext("username") if ssh is not None else "") or ""
        ssh_pass = (ssh.findtext("password") if ssh is not None else "") or ""
        ssh_home = (ssh.findtext("home") if ssh is not None else "") or ""
        svc_ip = (svc.findtext("ip") if svc is not None else "") or ""
        svc_port_raw = (svc.findtext("port") if svc is not None else "0") or "0"
        try:
            ssh_port = int(ssh_port_raw.strip())
        except ValueError:
            ssh_port = 22
        try:
            svc_port = int(svc_port_raw.strip())
        except ValueError:
            svc_port = 0
        servers.append(
            {
                "name": name,
                "ssh_ip": ssh_ip.strip(),
                "ssh_port": ssh_port,
                "ssh_user": ssh_user.strip(),
                "ssh_password": ssh_pass.strip(),
                "ssh_home": ssh_home.strip().rstrip("/"),
                "service_ip": svc_ip.strip(),
                "service_port": svc_port,
            }
        )
    return servers


def public_server_view(s: dict[str, Any]) -> dict[str, Any]:
    """Strip SSH password before returning server list to UI / stdout."""
    return {
        "name": s["name"],
        "ssh_ip": s["ssh_ip"],
        "ssh_port": s["ssh_port"],
        "ssh_user": s["ssh_user"],
        "ssh_home": s["ssh_home"],
        "service_ip": s["service_ip"],
        "service_port": s["service_port"],
    }


def load_commands(psp_dir: str) -> dict[str, dict[str, Any]]:
    path = os.path.join(psp_dir, "Command.xml")
    if not os.path.isfile(path):
        return {}
    tree = ET.parse(path)
    root = tree.getroot()
    out: dict[str, dict[str, Any]] = {}
    for el in root.findall("command"):
        name = (el.attrib.get("name") or "").strip()
        if not name:
            continue
        raw_content = (el.attrib.get("content") or "").strip()
        decoded = decode_command_template(raw_content)
        out[name] = {
            "name": name,
            "use_stream": (el.attrib.get("use_stream") or "").lower() == "true",
            "disable_button": (el.attrib.get("disable_button") or "").lower() == "true",
            "content": decoded,
            "needs_para": "{cmd_para}" in decoded,
        }
    return out


def load_buttons(psp_dir: str, commands: dict[str, dict[str, Any]]) -> list[dict[str, Any]]:
    path = os.path.join(psp_dir, "ButtonCfg.xml")
    if not os.path.isfile(path):
        return []
    tree = ET.parse(path)
    root = tree.getroot()
    buttons: list[dict[str, Any]] = []
    for el in root.findall("button"):
        text = (el.attrib.get("text") or "").strip()
        cmd = (el.attrib.get("command") or "").strip()
        row_raw = (el.attrib.get("row") or "1").strip()
        try:
            row = int(row_raw)
        except ValueError:
            row = 1
        if not text or not cmd:
            continue
        cmd_meta = commands.get(cmd, {})
        buttons.append(
            {
                "text": text,
                "command": cmd,
                "row": row,
                "needs_para": bool(cmd_meta.get("needs_para", False)),
                "use_stream": bool(cmd_meta.get("use_stream", False)),
            }
        )
    return buttons


def load_res_paths(psp_dir: str) -> list[dict[str, Any]]:
    path = os.path.join(psp_dir, "ResPathCfg.xml")
    if not os.path.isfile(path):
        return []
    tree = ET.parse(path)
    root = tree.getroot()
    items: list[dict[str, Any]] = []
    for el in root.findall("path"):
        local_raw = (el.attrib.get("local") or "").strip()
        remote_raw = (el.attrib.get("remote") or "").strip().replace("\\", "/")
        if not remote_raw.endswith("/"):
            remote_raw += "/"
        type_raw = (el.attrib.get("type") or "").strip()
        excl_raw = (el.attrib.get("exclude") or "").strip()
        exts = [t.strip().lower().lstrip(".") for t in type_raw.split("+") if t.strip()]
        excludes = [
            x.strip().replace("\\", "/").strip("/").lower()
            for x in excl_raw.split("+")
            if x.strip()
        ]
        items.append(
            {
                "local_raw": local_raw,
                "local_abs": _norm_rel_path(psp_dir, local_raw),
                "remote": remote_raw,
                "types": exts,
                "excludes": excludes,
            }
        )
    return items


def load_other_cfg(psp_dir: str) -> dict[str, Any]:
    cfg = {
        "res_check_download": os.path.join(PSP_STATE_DIR, "res_structure"),
        "res_check_local": _norm_rel_path(psp_dir, "../BinToolsConfig"),
        "res_check_remote": "home/xls/",
        "lua_check_open": False,
    }
    path = os.path.join(psp_dir, "OtherCfg.xml")
    if not os.path.isfile(path):
        return cfg
    try:
        root = ET.parse(path).getroot()
        rc = root.find("ResCheck")
        if rc is not None:
            loc = (rc.attrib.get("local_path") or "").strip()
            rem = (rc.attrib.get("remote_path") or "").strip().replace("\\", "/")
            if loc:
                cfg["res_check_local"] = _norm_rel_path(psp_dir, loc)
            if rem:
                cfg["res_check_remote"] = rem if rem.endswith("/") else rem + "/"
        lc = root.find("LuaCheck")
        if lc is not None:
            cfg["lua_check_open"] = (lc.attrib.get("is_open") or "0").strip() == "1"
    except Exception:
        pass
    return cfg


def load_psp_cfg(psp_dir: str) -> dict[str, Any]:
    cfg: dict[str, Any] = {
        "project_name": "summer",
        "version_file": _norm_rel_path(psp_dir, "../../../../version/version.cnf"),
        "cur_version": "",
    }
    path = os.path.join(psp_dir, "PspCfg.xml")
    if os.path.isfile(path):
        try:
            root = ET.parse(path).getroot()
            pn = root.find("ProjectName")
            if pn is not None and pn.attrib.get("name"):
                cfg["project_name"] = pn.attrib["name"].strip()
            vf = root.find("VersionFile")
            if vf is not None and vf.attrib.get("path"):
                cfg["version_file"] = _norm_rel_path(psp_dir, vf.attrib["path"])
        except Exception:
            pass
    cfg["cur_version"] = read_cur_version(cfg["version_file"])
    return cfg


def read_cur_version(version_file: str) -> str:
    if not version_file or not os.path.isfile(version_file):
        return ""
    try:
        with open(version_file, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                s = line.split("#", 1)[0].strip()
                m = re.match(r"^cur_version\s*=\s*(.+)$", s)
                if m:
                    return m.group(1).strip()
    except Exception:
        pass
    return ""


def load_saved_state(psp_dir: str) -> dict[str, Any]:
    state: dict[str, Any] = {"last_server": "", "combine_sig": "", "res_check_sig": ""}
    if os.path.isfile(PSP_STATE_PATH):
        try:
            with open(PSP_STATE_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                state.update(data)
        except Exception:
            pass
    if not state.get("last_server"):
        psp_xml = os.path.join(psp_dir, "psp.xml")
        if os.path.isfile(psp_xml):
            try:
                root = ET.parse(psp_xml).getroot()
                el = root.find("lastest_server")
                if el is not None and el.attrib.get("name"):
                    state["last_server"] = el.attrib["name"].strip()
            except Exception:
                pass
    return state


def save_state(state: dict[str, Any]) -> None:
    try:
        os.makedirs(PSP_STATE_DIR, exist_ok=True)
        tmp = PSP_STATE_PATH + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False, indent=2)
        os.replace(tmp, PSP_STATE_PATH)
    except Exception:
        pass


def _detect_local_ip(target_ip: str = "") -> str:
    """Resolve local IPv4 on the route toward target_ip without sending packets."""
    probe = (target_ip or "").strip() or "192.168.1.1"
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect((probe, 80))
        ip = s.getsockname()[0]
        if ip and not ip.startswith("127."):
            return ip
    except Exception:
        pass
    finally:
        try:
            s.close()
        except Exception:
            pass
    return ""


def _resolve_p4_user() -> str:
    cfg = p4_helper.resolve_p4_config()
    if cfg["user"]:
        return cfg["user"]
    try:
        p4bin = cfg["binary"]
        if p4bin and os.path.isfile(p4bin):
            out = subprocess.check_output(
                [p4bin, "set", "-q", "P4USER"],
                stdin=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=3,
            ).decode("utf-8", errors="ignore")
            for line in out.splitlines():
                if "=" in line:
                    val = line.split("=", 1)[1].strip()
                    val = re.sub(r"\s+\([^)]+\)$", "", val).strip()
                    if val:
                        return val
    except Exception:
        pass
    return (os.environ.get("USER") or os.environ.get("LOGNAME") or "mac_user").strip()


def resolve_lock_username(target_ip: str = "") -> str:
    """Resolve `{p4user}_{hostname}@{ip}` identifier matching original PSP_CS lock-privsvr."""
    user = _resolve_p4_user()
    host = (socket.gethostname() or "Mac").split(".")[0].strip() or "Mac"
    ip = _detect_local_ip(target_ip)
    raw = f"{user}_{host}@{ip}" if ip else f"{user}_{host}"
    # lock-privsvr checks `[ $# -ne 1 ]`, so strip any whitespace/shell chars
    return re.sub(r"[^A-Za-z0-9._@-]", "_", raw)


# ---------------------------------------------------------------------------
# Native OpenSSH Multiplexed Client (Zero third-party packages)
# ---------------------------------------------------------------------------

class PspError(RuntimeError):
    pass


class PspSshSession:
    def __init__(self, server: dict[str, Any]) -> None:
        self.server = server
        self.ip = server["ssh_ip"]
        self.port = int(server.get("ssh_port") or 22)
        self.user = server["ssh_user"]
        self.password = server["ssh_password"]
        self.home = server["ssh_home"]

        os.makedirs(PSP_CTL_ROOT, exist_ok=True)
        try:
            os.chmod(PSP_CTL_ROOT, 0o700)
        except OSError:
            pass
        key = hashlib.md5(f"{self.user}@{self.ip}:{self.port}".encode("utf-8")).hexdigest()[:12]
        self.ctl_path = os.path.join(PSP_CTL_ROOT, f"s_{key}.sock")
        self._askpass_path: Optional[str] = None

    def _ensure_askpass(self) -> str:
        if self._askpass_path and os.path.isfile(self._askpass_path):
            return self._askpass_path
        fd, path = tempfile.mkstemp(prefix="xyy_psp_ap_", suffix=".sh", dir=PSP_CTL_ROOT)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\nprintf '%s\\n' \"$XYY_PSP_PASS\"\n")
        os.chmod(path, stat.S_IRWXU)
        self._askpass_path = path
        return path

    def cleanup_askpass(self) -> None:
        if self._askpass_path and os.path.exists(self._askpass_path):
            try:
                os.remove(self._askpass_path)
            except OSError:
                pass
        self._askpass_path = None

    def _ssh_env(self) -> dict[str, str]:
        env = os.environ.copy()
        env["SSH_ASKPASS"] = self._ensure_askpass()
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["DISPLAY"] = env.get("DISPLAY") or "none"
        env["XYY_PSP_PASS"] = self.password
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        return env

    def _ssh_base_cmd(self, extra_opts: Optional[list[str]] = None) -> list[str]:
        cmd = [
            "/usr/bin/ssh",
            "-p", str(self.port),
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=20",
            "-o", "ServerAliveCountMax=3",
            "-o", "PreferredAuthentications=password,keyboard-interactive,publickey",
            "-o", "ControlMaster=auto",
            "-o", "ControlPersist=10m",
            "-o", f"ControlPath={self.ctl_path}",
        ]
        if extra_opts:
            cmd.extend(extra_opts)
        cmd.append(f"{self.user}@{self.ip}")
        return cmd

    def _friendly_ssh_error(self, raw: str) -> str:
        txt = (raw or "").strip()
        if self.password:
            txt = txt.replace(self.password, "***")
        low = txt.lower()
        if ("no route to host" in low or "operation not permitted" in low) and (
            self.ip.startswith(("192.168.", "10.", "172."))
        ):
            return (
                f"SSH 无法连接 {self.ip}:{self.port}（{txt}）。"
                "若在 macOS 上提示无法访问局域网，请前往「系统设置 → 隐私与安全性 → 本地网络」开启 XYY_Mac_Helper，并确认公司内网畅通。"
            )
        if "permission denied" in low:
            return f"SSH 认证失败（{self.user}@{self.ip}:{self.port}），请核对 Server.xml 中的账号密码。"
        if "connection refused" in low:
            return f"SSH 端口被拒绝（{self.ip}:{self.port}）。"
        if "timed out" in low:
            return f"SSH 连接超时（{self.ip}:{self.port}）。"
        return txt or f"SSH 连接失败（{self.ip}:{self.port}）"

    def _wrap_remote_shell(self, script: str) -> str:
        # Ensure login/profile PATH so `pj` and standard tools are always found in non-interactive shells
        preamble = (
            "export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8; "
            "[ -f /etc/profile ] && . /etc/profile >/dev/null 2>&1; "
            "[ -f ~/.bash_profile ] && . ~/.bash_profile >/dev/null 2>&1; "
            "[ -f ~/.bashrc ] && . ~/.bashrc >/dev/null 2>&1; "
        )
        return preamble + script

    def run(self, script: str, timeout: int = 90) -> tuple[int, str, str]:
        cmd = self._ssh_base_cmd() + [self._wrap_remote_shell(script)]
        try:
            proc = subprocess.run(
                cmd,
                env=self._ssh_env(),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=timeout,
            )
            out = proc.stdout.decode("utf-8", errors="replace")
            err = proc.stderr.decode("utf-8", errors="replace")
            if proc.returncode == 255:
                raise PspError(self._friendly_ssh_error(err or out))
            return proc.returncode, out, err
        except subprocess.TimeoutExpired as exc:
            raise PspError(f"远端命令执行超时（>{timeout}s）") from exc

    def run_stream(self, script: str, emitter: EventEmitter, timeout: int = 1800) -> tuple[int, str]:
        cmd = self._ssh_base_cmd() + [self._wrap_remote_shell(script)]
        proc = subprocess.Popen(
            cmd,
            env=self._ssh_env(),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        lines: list[str] = []
        deadline = time.monotonic() + timeout
        try:
            assert proc.stdout is not None
            for raw in proc.stdout:
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                lines.append(line)
                if line.strip():
                    emitter.log("RAW", line)
                if time.monotonic() > deadline:
                    proc.terminate()
                    raise PspError(f"远端命令执行超时（>{timeout}s）")
            code = proc.wait(timeout=15)
        finally:
            if proc.poll() is None:
                try:
                    proc.terminate()
                    proc.wait(timeout=3)
                except Exception:
                    pass
        full_text = "\n".join(lines)
        if code == 255:
            raise PspError(self._friendly_ssh_error(full_text))
        return code, full_text

    def fetch_remote_file(self, remote_rel: str, timeout: int = 30) -> Optional[bytes]:
        remote_full = f"{self.home}/{remote_rel.lstrip('/')}"
        cmd = self._ssh_base_cmd() + [f"if [ -f {shlex.quote(remote_full)} ]; then cat {shlex.quote(remote_full)}; else exit 44; fi"]
        proc = subprocess.run(
            cmd,
            env=self._ssh_env(),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
        if proc.returncode == 44:
            return None
        if proc.returncode == 255:
            raise PspError(self._friendly_ssh_error(proc.stderr.decode("utf-8", errors="replace")))
        if proc.returncode != 0:
            return None
        return proc.stdout

    def upload_files_tar(
        self,
        pairs: list[tuple[str, str]],
        emitter: EventEmitter,
        timeout: int = 1200,
    ) -> int:
        """
        Stream `(local_abs_path, remote_rel_path)` pairs via tar.gz over the multiplexed SSH connection.
        Significantly faster than sequential SFTP and creates parent directories automatically.
        """
        if not pairs:
            return 0
        # Batch by ~25 MB per tar stream to show smooth progress and avoid huge memory buffering
        batch: list[tuple[str, str]] = []
        batch_bytes = 0
        uploaded_total = 0
        total_files = len(pairs)

        def flush_batch(items: list[tuple[str, str]]) -> None:
            nonlocal uploaded_total
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w:gz", compresslevel=3) as tf:
                for loc, rem_rel in items:
                    arcname = rem_rel.lstrip("/")
                    tf.add(loc, arcname=arcname, recursive=False)
            tar_bytes = buf.getvalue()
            remote_cmd = f"mkdir -p {shlex.quote(self.home)} && cd {shlex.quote(self.home)} && tar -xzf -"
            cmd = self._ssh_base_cmd() + [remote_cmd]
            proc = subprocess.run(
                cmd,
                env=self._ssh_env(),
                input=tar_bytes,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=timeout,
            )
            if proc.returncode != 0:
                err = proc.stderr.decode("utf-8", errors="replace").strip()
                if proc.returncode == 255:
                    raise PspError(self._friendly_ssh_error(err))
                raise PspError(f"上传压缩流解压失败（exit={proc.returncode}）：{err}")
            uploaded_total += len(items)
            emitter.log("INFO", f"已上传 {uploaded_total}/{total_files} 个文件（本批 {len(tar_bytes)/1024:.1f} KB）")

        for loc, rem_rel in pairs:
            try:
                sz = os.path.getsize(loc)
            except OSError:
                continue
            if batch and (batch_bytes + sz > 25 * 1024 * 1024 or len(batch) >= 300):
                flush_batch(batch)
                batch = []
                batch_bytes = 0
            batch.append((loc, rem_rel))
            batch_bytes += sz
        if batch:
            flush_batch(batch)
        return uploaded_total

    def disconnect(self) -> None:
        if not os.path.exists(self.ctl_path):
            return
        try:
            subprocess.run(
                [
                    "/usr/bin/ssh",
                    "-O", "exit",
                    "-o", f"ControlPath={self.ctl_path}",
                    f"{self.user}@{self.ip}",
                ],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
        except Exception:
            pass
        self.cleanup_askpass()


# ---------------------------------------------------------------------------
# Command Template Rendering & Output Parsers
# ---------------------------------------------------------------------------

def render_command(
    commands: dict[str, dict[str, Any]],
    cmd_name: str,
    home_path: str,
    cmd_para: str = "",
    user_name: str = "",
) -> str:
    spec = commands.get(cmd_name)
    if not spec:
        raise PspError(f"Command.xml 未配置命令：{cmd_name}")
    tpl = spec["content"]
    rendered = (
        tpl.replace("{home_path}", home_path)
        .replace("{cmd_para}", cmd_para)
        .replace("{user_name}", user_name)
    )
    return rendered


_PROC_STATUS_LINE_RE = re.compile(
    r"^\s*([A-Za-z0-9_.:-]+)\s+(running|stopped|not\s+running|dead|exited|failed)\b",
    re.IGNORECASE,
)


def parse_service_status_detail(raw_text: str) -> tuple[str, list[str]]:
    """
    Parse `pj privsvr-option -o status` output into `(state, stopped_services)`.
    States: running (all up), partial (mixed running + stopped), stopped (all down), unknown.
    """
    txt = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", (raw_text or "")).strip()
    if not txt:
        return "unknown", []

    running_procs: list[str] = []
    stopped_procs: list[str] = []
    for raw_line in txt.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        m = _PROC_STATUS_LINE_RE.match(line)
        if not m:
            continue
        proc = m.group(1).rstrip(":")
        if proc.lower() in ("status", "service", "server", "state"):
            continue
        tok = re.sub(r"\s+", " ", m.group(2).lower())
        if tok == "running":
            if proc not in running_procs:
                running_procs.append(proc)
        else:
            if proc not in stopped_procs:
                stopped_procs.append(proc)

    if running_procs and stopped_procs:
        return "partial", stopped_procs
    if running_procs:
        return "running", []
    if stopped_procs:
        return "stopped", []

    low = txt.lower()
    has_stopped = bool(
        re.search(r"\bnot\s+running\b", low)
        or re.search(r"\bstopped\b", low)
        or "已停止" in txt
        or "未运行" in txt
    )
    low_without_not_running = re.sub(r"\bnot\s+running\b", "", low)
    has_running = bool(re.search(r"\brunning\b", low_without_not_running) or "运行中" in txt)
    if has_running and has_stopped:
        return "partial", []
    if has_stopped:
        return "stopped", []
    if has_running:
        return "running", []
    return "unknown", []


def parse_service_status(raw_text: str) -> str:
    """Classify `pj privsvr-option -o status` output into running | partial | stopped | unknown."""
    state, _ = parse_service_status_detail(raw_text)
    return state


def _format_psp_datetime(raw: str) -> tuple[str, str]:
    """Format `20261224_111053` -> (`2026-12-24 11:10:53`, `12-24 11:10`)."""
    s = (raw or "").strip()
    m = re.match(r"^(\d{4})(\d{2})(\d{2})[_-](\d{2})(\d{2})(\d{2})?$", s)
    if m:
        yr, mo, dy, hh, mm, ss = m.group(1), m.group(2), m.group(3), m.group(4), m.group(5), m.group(6) or "00"
        return (f"{yr}-{mo}-{dy} {hh}:{mm}:{ss}", f"{mo}-{dy} {hh}:{mm}")
    return (s, s[:16])


def parse_version_info(raw_text: str) -> dict[str, Any]:
    """Parse `pj print-version` output into structured version metadata + readable summary."""
    txt = (raw_text or "").strip()
    lines = [ln.strip() for ln in txt.splitlines() if ln.strip()]
    kv: dict[str, str] = {}
    res_uploaded = False
    for ln in lines:
        low = ln.lower()
        if "upload" in low or "上传" in ln:
            if "yes" in low or "true" in low or "已上传" in ln or "1" in low:
                res_uploaded = True
        if "=" in ln:
            k, v = ln.split("=", 1)
            key = k.strip().upper()
            val = v.strip()
            if key and re.fullmatch(r"[A-Z0-9_]+", key):
                kv[key] = val

    branch = kv.get("BRANCH", "")
    cl = kv.get("P4_CHANGELIST", "")
    cl_modified = kv.get("P4_CHANGELIST_MODIFIED", "").lower() in ("1", "true", "yes")
    commit = kv.get("COMMIT", "")
    commit_short = commit[:8] if commit else ""
    dt_raw = kv.get("DATETIME", "")
    dt_full, dt_short = _format_psp_datetime(dt_raw)
    build_type = kv.get("MATRIX_BUILD_TYPE", "")
    bt_up = build_type.upper()
    if bt_up == "DEVELOPMENT":
        build_type_short = "DEV"
    elif bt_up == "RELEASE":
        build_type_short = "REL"
    else:
        build_type_short = build_type

    relfile_raw = kv.get("RELFILE", "")
    relfile = os.path.basename(relfile_raw) if relfile_raw else ""

    res_file = kv.get("RES_TRUNK_FILE_NAME", "")
    if not res_file:
        for k, v in kv.items():
            if k.startswith("RES_") and k.endswith("_FILE_NAME") and v:
                res_file = os.path.basename(v)
                break

    package_format = kv.get("PACKAGE_FORMAT", "")
    project = kv.get("PROJECT", "")

    # Fallback extraction from relfile if BRANCH/DATETIME/COMMIT absent
    if relfile and (not commit_short or not branch):
        m = re.match(r"^[A-Za-z0-9]+_(\d{8}_\d{6})_([0-9a-fA-F]{7,12})_(.+?)(?:\.tar\.gz|\.tgz)?$", relfile)
        if m:
            if not dt_raw:
                dt_full, dt_short = _format_psp_datetime(m.group(1))
            if not commit_short:
                commit_short = m.group(2)[:8]
            if not branch:
                branch = m.group(3)

    summary_parts: list[str] = []
    if branch:
        summary_parts.append(branch)
    if cl:
        summary_parts.append(f"CL {cl}{'*' if cl_modified else ''}")
    if dt_short:
        summary_parts.append(dt_short)
    if commit_short:
        tail = f"{commit_short} ({build_type_short})" if build_type_short else commit_short
        summary_parts.append(tail)
    elif build_type_short:
        summary_parts.append(build_type_short)

    if summary_parts:
        summary = " · ".join(summary_parts)
    else:
        meaningful = [
            ln for ln in lines
            if not any(ln.upper().startswith(p) for p in ("ROOT=", "BUILDER=", "PROJECT=", "BUILD_ARGC="))
        ]
        summary = " | ".join((meaningful or lines)[:3]) if lines else ""

    info = {
        "branch": branch,
        "cl": cl,
        "cl_modified": cl_modified,
        "commit": commit,
        "commit_short": commit_short,
        "datetime": dt_full,
        "datetime_short": dt_short,
        "build_type": build_type,
        "build_type_short": build_type_short,
        "relfile": relfile,
        "res_file": res_file,
        "package_format": package_format,
        "project": project,
    }
    return {
        "raw": txt,
        "summary": summary,
        "info": info,
        "version_line": summary or (lines[0] if lines else ""),
        "res_uploaded": res_uploaded,
    }


def parse_lock_result(code: int, raw_text: str, user_name: str) -> tuple[bool, str, str]:
    """Parse `./lock-privsvr {user_name}` output -> (locked_by_me, display_msg, lock_owner)."""
    txt = (raw_text or "").strip()
    first_line = next((ln.strip() for ln in txt.splitlines() if ln.strip()), "")
    low = txt.lower()
    if code == 1 and first_line and not first_line.startswith("错误"):
        # Server's lock-privsvr prints `${locker}` and exits 1 when held by another identity
        return False, f"已被 {first_line} 锁定", first_line
    if code != 0:
        return False, txt or f"锁服失败 (exit={code})", ""
    if "fail" in low or "error" in low or "被占用" in txt or "locked by" in low:
        if user_name and user_name.lower() in low and ("locked by" in low or "已锁" in txt):
            return True, txt, user_name
        return False, txt, ""
    return True, txt or f"已锁定 ({user_name})", user_name


def read_lockfile_state(ssh: PspSshSession, home_path: str, user_name: str) -> tuple[bool, str, str]:
    """Read real remote lockfile + server epoch -> (locked_by_me, display_msg, lock_owner)."""
    script = (
        f"cd {shlex.quote(home_path)} && "
        "if [ -f lockfile ]; then "
        "echo __HAS_LOCK__; head -n 1 lockfile; tail -n 1 lockfile; "
        "else echo __NO_LOCK__; fi; date +%s"
    )
    code, out, _ = ssh.run(script, timeout=15)
    if code != 0:
        return False, "", ""
    lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
    try:
        if "__HAS_LOCK__" in lines:
            idx = lines.index("__HAS_LOCK__")
            locker = lines[idx + 1]
            expire = int(lines[idx + 2])
            now = int(lines[idx + 3])
            ttl = expire - now
            if ttl > 0 and locker:
                if locker == user_name:
                    return True, f"已锁定 ({locker}，剩 {ttl}s)", locker
                return False, f"已被 {locker} 锁定（剩 {ttl}s）", locker
    except (IndexError, ValueError):
        pass
    return False, "未锁服", ""


def classify_version(ver: str) -> str:
    low = (ver or "").lower()
    if "res" in low or "resource" in low:
        return "res"
    if "trunk" in low or "main" in low or "dev" in low:
        return "trunk"
    return "branch"


def parse_version_list(raw_text: str) -> list[dict[str, str]]:
    items: list[dict[str, str]] = []
    seen: set[str] = set()
    for raw in (raw_text or "").splitlines():
        line = raw.strip()
        if not line:
            continue
        # Strip ANSI escapes if any
        line = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", line).strip()
        if not line or line.startswith(("===", "---", "Usage", "total ")):
            continue
        if line in seen:
            continue
        seen.add(line)
        items.append({"name": line, "category": classify_version(line)})
    return items


def parse_actor_lines(raw_text: str) -> list[str]:
    out: list[str] = []
    seen: set[str] = set()
    for raw in (raw_text or "").splitlines():
        line = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", raw).strip()
        if not line or line.startswith(("ls:", "No such file")):
            continue
        if line not in seen:
            seen.add(line)
            out.append(line)
    return out


# ---------------------------------------------------------------------------
# Native Terrain Combine (Pure Python replacement for combine_res.exe)
# ---------------------------------------------------------------------------

def _terrain_dirs(psp_dir: str) -> tuple[str, str]:
    split_dir = _norm_rel_path(psp_dir, "../../output/terrain/server/split")
    combine_dir = _norm_rel_path(psp_dir, "../../output/terrain/server/combine")
    return split_dir, combine_dir


def compute_terrain_signature(split_dir: str, combine_dir: str) -> str:
    h = hashlib.md5()
    for tag, root in (("split", split_dir), ("combine", combine_dir)):
        if not os.path.isdir(root):
            continue
        entries: list[str] = []
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames.sort()
            for fn in sorted(filenames):
                if not fn.lower().endswith(".xml"):
                    continue
                fp = os.path.join(dirpath, fn)
                try:
                    st = os.stat(fp)
                    rel = os.path.relpath(fp, root).replace(os.sep, "/")
                    entries.append(f"{tag}:{rel}:{st.st_size}:{int(st.st_mtime)}")
                except OSError:
                    pass
        h.update("\n".join(entries).encode("utf-8"))
    return h.hexdigest()


def combine_terrain_resources(psp_dir: str, force: bool, emitter: EventEmitter) -> dict[str, Any]:
    split_dir, combine_dir = _terrain_dirs(psp_dir)
    if not os.path.isdir(split_dir):
        emitter.log("INFO", f"未找到地形 split 目录，跳过合并：{split_dir}")
        return {"skipped": True, "combined_count": 0, "message": "未找到 split 目录，跳过地形合并"}

    state = load_saved_state(psp_dir)
    sig_before = compute_terrain_signature(split_dir, combine_dir)
    if not force and state.get("combine_sig") == sig_before and os.path.isdir(combine_dir):
        emitter.log("INFO", "地形资源 split/combine 签名无变化，跳过合并")
        return {"skipped": True, "combined_count": 0, "message": "地形资源无变化，跳过合并"}

    os.makedirs(combine_dir, exist_ok=True)
    combined_count = 0
    row_total = 0
    subdirs = sorted(
        d for d in os.listdir(split_dir)
        if os.path.isdir(os.path.join(split_dir, d)) and not d.startswith(".")
    )
    for sub in subdirs:
        sub_path = os.path.join(split_dir, sub)
        xml_files = sorted(f for f in os.listdir(sub_path) if f.lower().endswith(".xml"))
        out_root = ET.Element("root", {"name": sub})
        for xf in xml_files:
            fp = os.path.join(sub_path, xf)
            try:
                src_root = ET.parse(fp).getroot()
                for child in src_root:
                    out_root.append(child)
                    row_total += 1
            except Exception as exc:
                emitter.log("WARN", f"解析地形 XML 失败 {sub}/{xf}：{exc}")

        out_file = os.path.join(combine_dir, f"{sub}.xml")
        if len(out_root) == 0:
            xml_bytes = f'<?xml version="1.0" encoding="utf-8"?>\n<root name="{sub}"/>'.encode("utf-8")
        else:
            try:
                ET.indent(out_root, space="  ")
            except AttributeError:
                pass
            body = ET.tostring(out_root, encoding="unicode")
            xml_bytes = ('<?xml version="1.0" encoding="utf-8"?>\n' + body).encode("utf-8")

        # Write only if content changed so we don't churn mtimes / P4 unnecessarily
        need_write = True
        if os.path.isfile(out_file):
            try:
                with open(out_file, "rb") as rf:
                    if rf.read() == xml_bytes:
                        need_write = False
            except OSError:
                pass
        if need_write:
            try:
                if os.path.isfile(out_file) and not os.access(out_file, os.W_OK):
                    os.chmod(out_file, os.stat(out_file).st_mode | stat.S_IWUSR)
                with open(out_file, "wb") as wf:
                    wf.write(xml_bytes)
                combined_count += 1
            except OSError as exc:
                emitter.log("WARN", f"写入合并地形文件失败 {out_file}：{exc}")

    state["combine_sig"] = compute_terrain_signature(split_dir, combine_dir)
    save_state(state)
    msg = f"地形合并完成：扫描 {len(subdirs)} 个目录（{row_total} 行），更新 {combined_count} 个合并文件"
    emitter.log("OK", msg)
    return {"skipped": False, "combined_count": combined_count, "scanned_dirs": len(subdirs), "message": msg}


# ---------------------------------------------------------------------------
# Pre-Upload Checks (ExportVersion + DataMap/server.xml Schema + MD5 Hash Diff)
# ---------------------------------------------------------------------------

_TIMESTAMP_RE = re.compile(rb'\s+time_stamp="[^"]*"')


def compute_local_file_md5(file_path: str) -> tuple[str, Optional[str]]:
    """Compute (raw_md5, normalized_xml_md5_or_None) matching PSP_CS hash / hash2."""
    with open(file_path, "rb") as f:
        raw = f.read()
    h1 = hashlib.md5(raw).hexdigest().lower()
    h2: Optional[str] = None
    if file_path.lower().endswith(".xml") and b"<root" in raw[:512]:
        stripped = _TIMESTAMP_RE.sub(b"", raw)
        if stripped != raw:
            h2 = hashlib.md5(stripped).hexdigest().lower()
    return h1, h2


def _xml_structural_digest(xml_bytes: bytes) -> str:
    """Canonical structural digest ignoring comments, whitespace, and time_stamp attributes."""
    try:
        cleaned = _TIMESTAMP_RE.sub(b"", xml_bytes)
        root = ET.fromstring(cleaned)
        h = hashlib.md5()

        def walk(el: ET.Element) -> None:
            attrs = sorted((k, v) for k, v in el.attrib.items() if k != "time_stamp")
            h.update(f"<{el.tag}:{attrs}>".encode("utf-8"))
            txt = (el.text or "").strip()
            if txt:
                h.update(txt.encode("utf-8"))
            for ch in el:
                walk(ch)
            h.update(f"</{el.tag}>".encode("utf-8"))

        walk(root)
        return h.hexdigest()
    except Exception:
        return hashlib.md5(xml_bytes).hexdigest()


def read_local_content_commit(psp_dir: str) -> str:
    local_path = os.path.join(psp_dir, ".export-version.json")
    if not os.path.isfile(local_path):
        return ""
    try:
        with open(local_path, "r", encoding="utf-8") as f:
            obj = json.load(f)
        return str(obj.get("content_commit") or "").strip()
    except Exception:
        return ""


def check_export_version(psp_dir: str, ssh: PspSshSession, emitter: EventEmitter) -> list[str]:
    warnings: list[str] = []
    local_path = os.path.join(psp_dir, ".export-version.json")
    if not os.path.isfile(local_path):
        emitter.log("INFO", "[版本核对] 本地无 .export-version.json，跳过版本核对")
        return warnings
    try:
        with open(local_path, "r", encoding="utf-8") as f:
            local_obj = json.load(f)
    except Exception as exc:
        emitter.log("WARN", f"[版本核对] 本地 .export-version.json 解析失败，已跳过：{exc}")
        return warnings

    remote_bytes = ssh.fetch_remote_file("home/.export-version.json")
    if remote_bytes is None:
        emitter.log("INFO", "[版本核对] 服务器 home 目录下无 .export-version.json，跳过版本核对")
        return warnings
    try:
        remote_obj = json.loads(remote_bytes.decode("utf-8", errors="replace"))
    except Exception as exc:
        emitter.log("WARN", f"[版本核对] 服务器 .export-version.json 解析失败，已跳过：{exc}")
        return warnings

    loc_c = str(local_obj.get("content_commit") or "")
    rem_c = str(remote_obj.get("content_commit") or "")
    if loc_c and rem_c and loc_c != rem_c:
        w = f"[版本核对] 本地 content_commit ({loc_c}) 与服务器 ({rem_c}) 不一致，请注意核对版本"
        warnings.append(w)
        emitter.log("WARN", w)
    else:
        emitter.log("OK", f"[版本核对] .export-version.json 一致（commit={loc_c or 'n/a'}）")
    return warnings


def check_res_schema(
    psp_dir: str,
    other_cfg: dict[str, Any],
    ssh: PspSshSession,
    emitter: EventEmitter,
) -> tuple[bool, str]:
    """Compare remote home/xls/DataMap.xml & server.xml against local BinToolsConfig."""
    local_dir = other_cfg["res_check_local"]
    remote_prefix = other_cfg["res_check_remote"]
    for fname, hint in (
        ("DataMap.xml", "枚举信息不一致，请确保本地 BinToolsConfig/DataMap.xml 与服务器版本一致"),
        ("server.xml", "资源表结构不一致，请确保本地 BinToolsConfig/server.xml 与服务器版本一致"),
    ):
        local_file = os.path.join(local_dir, fname)
        if not os.path.isfile(local_file):
            emitter.log("WARN", f"[结构校验] 本地缺少 {local_file}，跳过该项校验")
            continue
        remote_bytes = ssh.fetch_remote_file(remote_prefix + fname)
        if remote_bytes is None:
            emitter.log("WARN", f"[结构校验] 服务器缺少 {remote_prefix}{fname}，跳过该项校验")
            continue
        with open(local_file, "rb") as rf:
            local_bytes = rf.read()
        if _xml_structural_digest(local_bytes) != _xml_structural_digest(remote_bytes):
            msg = f"本地与服务器 {fname} 不一致（{hint}）"
            emitter.log("FAIL", msg)
            return False, msg
    emitter.log("OK", "DataMap.xml 和 server.xml 结构校验一致")
    return True, "OK"


def scan_local_resources(res_paths: list[dict[str, Any]]) -> dict[str, str]:
    """Scan ResPathCfg.xml directories -> {remote_rel_path: local_abs_path}."""
    local_map: dict[str, str] = {}
    for entry in res_paths:
        base_abs = entry["local_abs"]
        if not os.path.isdir(base_abs):
            continue
        remote_prefix = entry["remote"].lstrip("/")
        types = set(entry["types"])
        excludes = entry["excludes"]
        for dirpath, dirnames, filenames in os.walk(base_abs):
            rel_dir = os.path.relpath(dirpath, base_abs).replace(os.sep, "/")
            if rel_dir == ".":
                rel_dir = ""
            # Prune excluded subdirectories
            kept_dirs = []
            for d in dirnames:
                sub_rel = f"{rel_dir}/{d}" if rel_dir else d
                sub_low = sub_rel.lower().strip("/")
                if any(sub_low == ex or sub_low.startswith(ex + "/") for ex in excludes):
                    continue
                kept_dirs.append(d)
            dirnames[:] = kept_dirs

            for fn in filenames:
                if fn.startswith("."):
                    continue
                ext = os.path.splitext(fn)[1].lstrip(".").lower()
                if types and ext not in types:
                    continue
                rel_file = f"{rel_dir}/{fn}" if rel_dir else fn
                remote_rel = (remote_prefix + rel_file).replace("//", "/")
                local_map[remote_rel] = os.path.join(dirpath, fn)
    return local_map


def parse_remote_hash_res(raw_text: str) -> Optional[dict[str, tuple[str, str]]]:
    """Parse JSON returned by `pj hash-res` -> {remote_rel: (hash, hash2)}."""
    txt = (raw_text or "").strip()
    if not txt:
        return None
    # Locate JSON object in stdout (skip any login banners)
    start = txt.find("{")
    end = txt.rfind("}")
    if start < 0 or end <= start:
        return None
    try:
        obj = json.loads(txt[start : end + 1])
    except Exception:
        return None
    file_info = obj.get("file_info") if isinstance(obj, dict) else None
    if not isinstance(file_info, dict):
        return None
    out: dict[str, tuple[str, str]] = {}
    for k, v in file_info.items():
        norm_k = str(k).replace("\\", "/").lstrip("./")
        if not norm_k.startswith("home/"):
            norm_k = "home/" + norm_k.lstrip("/")
        if isinstance(v, dict):
            h1 = str(v.get("hash") or "").strip().lower()
            h2 = str(v.get("hash2") or "").strip().lower()
            out[norm_k] = (h1, h2)
        elif isinstance(v, str):
            out[norm_k] = (v.strip().lower(), "")
    return out


# ---------------------------------------------------------------------------
# High-Level PSP Operations
# ---------------------------------------------------------------------------

def _find_server(servers: list[dict[str, Any]], name: str) -> dict[str, Any]:
    for s in servers:
        if s["name"] == name:
            return s
    raise PspError(f"Server.xml 中未找到服务器：{name}")


def op_config(psp_dir: str) -> dict[str, Any]:
    servers = load_servers(psp_dir)
    commands = load_commands(psp_dir)
    buttons = load_buttons(psp_dir, commands)
    res_paths = load_res_paths(psp_dir)
    psp_cfg = load_psp_cfg(psp_dir)
    state = load_saved_state(psp_dir)
    return {
        "success": True,
        "psp_dir": psp_dir,
        "psp_dir_exists": os.path.isdir(psp_dir),
        "project_name": psp_cfg["project_name"],
        "cur_version": psp_cfg["cur_version"],
        "local_content_commit": read_local_content_commit(psp_dir),
        "lock_user": resolve_lock_username(servers[0]["ssh_ip"] if servers else ""),
        "last_server": state.get("last_server") or (servers[0]["name"] if servers else ""),
        "servers": [public_server_view(s) for s in servers],
        "buttons": buttons,
        "res_paths_count": len(res_paths),
        "commands_count": len(commands),
    }


def op_status(
    psp_dir: str,
    server: dict[str, Any],
    commands: dict[str, dict[str, Any]],
    do_lock: bool,
    emitter: EventEmitter,
) -> dict[str, Any]:
    ssh = PspSshSession(server)
    try:
        user_name = resolve_lock_username(server["ssh_ip"])
        locked = False
        lock_msg = ""
        lock_owner = ""
        if do_lock and "lock-privsvr" in commands:
            emitter.log("INFO", f"正在连接并锁定服务器 {server['name']}（用户：{user_name}）…")
            lc_cmd = render_command(commands, "lock-privsvr", server["ssh_home"], user_name=user_name)
            code, out, err = ssh.run(lc_cmd, timeout=30)
            locked, lock_msg, lock_owner = parse_lock_result(code, (out + "\n" + err).strip(), user_name)
            emitter.log("OK" if locked else "WARN", f"锁服结果：{lock_msg}")
            state = load_saved_state(psp_dir)
            state["last_server"] = server["name"]
            save_state(state)
        else:
            locked, lock_msg, lock_owner = read_lockfile_state(ssh, server["ssh_home"], user_name)

        st_cmd = render_command(commands, "status", server["ssh_home"])
        _, st_out, st_err = ssh.run(st_cmd, timeout=30)
        st_raw = (st_out + "\n" + st_err).strip()
        service_state, stopped_services = parse_service_status_detail(st_raw)
        if service_state == "partial":
            detail = "、".join(stopped_services) if stopped_services else "存在未运行进程"
            emitter.log("FAIL", f"服务部分异常：{detail} 未运行")

        ver_cmd = render_command(commands, "print_version", server["ssh_home"])
        _, ver_out, ver_err = ssh.run(ver_cmd, timeout=30)
        ver_info = parse_version_info((ver_out + "\n" + ver_err).strip())

        psp_cfg = load_psp_cfg(psp_dir)
        if service_state == "partial":
            preview = ", ".join(stopped_services[:4]) + ("…" if len(stopped_services) > 4 else "")
            svc_desc = f"部分异常（未运行：{preview}）" if preview else "部分异常"
        else:
            svc_desc = {"running": "运行中", "stopped": "已停止"}.get(service_state, service_state)
        if do_lock and not locked:
            summary_msg = f"已连接 {server['name']}，但锁服失败：{lock_msg}"
        elif locked:
            summary_msg = f"已连接并锁定 {server['name']} · 服务：{svc_desc}"
        else:
            summary_msg = f"已连接 {server['name']} · 服务：{svc_desc}"
        snap = {
            "success": True,
            "server": server["name"],
            "connected": True,
            "locked": locked,
            "lock_owner": lock_owner,
            "lock_message": lock_msg,
            "service_state": service_state,
            "stopped_services": stopped_services,
            "status_raw": st_raw,
            "version_summary": ver_info["summary"],
            "version_info": ver_info["info"],
            "version_raw": ver_info["raw"],
            "res_uploaded": ver_info["res_uploaded"],
            "local_cur_version": psp_cfg["cur_version"],
            "local_content_commit": read_local_content_commit(psp_dir),
            "message": summary_msg,
        }
        emitter.emit("status", **snap)
        emitter.emit("result", **snap)
        return snap
    finally:
        ssh.cleanup_askpass()


def op_lock_renew(server: dict[str, Any], commands: dict[str, dict[str, Any]]) -> dict[str, Any]:
    """Lightweight heartbeat call to renew the 30s `./lock-privsvr` lease over ControlMaster."""
    ssh = PspSshSession(server)
    try:
        user_name = resolve_lock_username(server["ssh_ip"])
        if "lock-privsvr" not in commands:
            return {"success": True, "locked": False, "lock_owner": "", "lock_user": user_name, "lock_message": "Command.xml 缺少 lock-privsvr"}
        lc_cmd = render_command(commands, "lock-privsvr", server["ssh_home"], user_name=user_name)
        code, out, err = ssh.run(lc_cmd, timeout=15)
        locked, lock_msg, lock_owner = parse_lock_result(code, (out + "\n" + err).strip(), user_name)
        return {
            "success": True,
            "locked": locked,
            "lock_owner": lock_owner,
            "lock_user": user_name,
            "lock_message": lock_msg,
        }
    finally:
        ssh.cleanup_askpass()


def op_disconnect(server: dict[str, Any]) -> dict[str, Any]:
    """Release remote lockfile if owned by this machine, then close SSH ControlMaster."""
    ssh = PspSshSession(server)
    try:
        user_name = resolve_lock_username(server["ssh_ip"])
        rel_cmd = (
            f"cd {shlex.quote(server['ssh_home'])} && "
            f"if [ -f lockfile ] && [ \"$(head -n 1 lockfile)\" = {shlex.quote(user_name)} ]; then rm -f lockfile; fi"
        )
        try:
            ssh.run(rel_cmd, timeout=8)
        except Exception:
            pass
    finally:
        ssh.disconnect()
        ssh.cleanup_askpass()
    return {"success": True, "message": f"已断开并释放 {server['name']} 锁"}


def _wait_service_state(
    ssh: PspSshSession,
    commands: dict[str, dict[str, Any]],
    home_path: str,
    target_state: str,
    emitter: EventEmitter,
    max_wait_sec: int = 120,
) -> tuple[str, list[str], str]:
    st_cmd = render_command(commands, "status", home_path)
    deadline = time.monotonic() + max_wait_sec
    last_state = "unknown"
    last_stopped: list[str] = []
    last_raw = ""
    stable_partial_key: Optional[tuple[str, ...]] = None
    stable_partial_hits = 0
    while time.monotonic() < deadline:
        _, out, err = ssh.run(st_cmd, timeout=20)
        last_raw = (out + "\n" + err).strip()
        last_state, last_stopped = parse_service_status_detail(last_raw)
        if last_state == target_state:
            return last_state, last_stopped, last_raw
        if target_state == "running" and last_state == "partial" and last_stopped:
            key = tuple(last_stopped)
            if key == stable_partial_key:
                stable_partial_hits += 1
            else:
                stable_partial_key = key
                stable_partial_hits = 1
            # Fail fast once the exact same processes remain stopped for ~15s after start returned.
            if stable_partial_hits >= 6:
                emitter.log("FAIL", f"进程持续未启动（{', '.join(last_stopped)}），停止继续等待")
                return last_state, last_stopped, last_raw
        else:
            stable_partial_key = None
            stable_partial_hits = 0
        extra = f"（未运行：{', '.join(last_stopped[:4])}）" if last_stopped else ""
        emitter.log("INFO", f"等待服务变为 {target_state}（当前：{last_state}{extra}）…")
        time.sleep(2.5)
    return last_state, last_stopped, last_raw


def op_service(
    psp_dir: str,
    server: dict[str, Any],
    commands: dict[str, dict[str, Any]],
    action: str,
    emitter: EventEmitter,
) -> dict[str, Any]:
    cmd_map = {
        "start": ("start", "running", "启动服务"),
        "stop": ("stop", "stopped", "停止服务"),
        "force-stop": ("force-stop", "stopped", "暴力停止服务"),
        "force-restart": ("force-restart", "running", "暴力重启服务"),
    }
    if action not in cmd_map:
        raise PspError(f"不支持的服务操作：{action}")
    cmd_name, target_state, label = cmd_map[action]
    _audit_log(f"service.{action}", server["name"])
    ssh = PspSshSession(server)
    try:
        emitter.emit("state", phase="running")
        emitter.log("INFO", f"正在对 {server['name']} 执行「{label}」…")
        script = render_command(commands, cmd_name, server["ssh_home"])
        code, _ = ssh.run_stream(script, emitter, timeout=300)
        final_state, stopped_services, status_raw = _wait_service_state(
            ssh, commands, server["ssh_home"], target_state, emitter, max_wait_sec=120
        )
        ok = code == 0 and final_state == target_state
        if final_state == "partial":
            detail = ", ".join(stopped_services) if stopped_services else "部分进程"
            msg = f"{label}异常：部分进程未运行（{detail}）"
            emitter.log("FAIL", msg)
        else:
            msg = f"{label}{'完成' if ok else '已发送'}（当前状态：{final_state}）"
            emitter.log("OK" if ok else "WARN", msg)
        res = {
            "success": ok,
            "service_state": final_state,
            "stopped_services": stopped_services,
            "status_raw": status_raw,
            "message": msg,
        }
        emitter.emit("result", **res)
        return res
    finally:
        ssh.cleanup_askpass()


def op_upload(
    psp_dir: str,
    server: dict[str, Any],
    commands: dict[str, dict[str, Any]],
    mode: str,
    skip_combine: bool,
    skip_schema_check: bool,
    force_all: bool,
    emitter: EventEmitter,
) -> dict[str, Any]:
    _audit_log(f"upload.{mode}", server["name"], f"skip_schema={skip_schema_check} force_all={force_all}")
    t0 = time.monotonic()
    res_paths = load_res_paths(psp_dir)
    other_cfg = load_other_cfg(psp_dir)
    ssh = PspSshSession(server)
    try:
        emitter.emit("state", phase="uploading")
        if not skip_combine:
            combine_terrain_resources(psp_dir, force=False, emitter=emitter)

        check_export_version(psp_dir, ssh, emitter)

        if not skip_schema_check:
            ok_schema, schema_msg = check_res_schema(psp_dir, other_cfg, ssh, emitter)
            if not ok_schema:
                res = {"success": False, "message": schema_msg, "error": schema_msg}
                emitter.emit("result", **res)
                return res

        emitter.log("INFO", "正在扫描本地 ResPathCfg.xml 资源目录…")
        local_map = scan_local_resources(res_paths)
        emitter.log("INFO", f"本地共扫描到 {len(local_map)} 个待同步资源文件")
        if any("svrbin" in e["types"] for e in res_paths) and not any(k.endswith(".svrbin") for k in local_map):
            emitter.log("WARN", "本地 output/server/server_bin/ 中未找到 .svrbin 文件！服务器配表将沿用旧版本，建议先在「⌘2 导表工具」运行一次导表")

        remote_hashes: Optional[dict[str, tuple[str, str]]] = None
        if not force_all and "hash-res" in commands:
            emitter.log("INFO", "正在向服务器拉取资源哈希清单（pj hash-res）…")
            hcmd = render_command(commands, "hash-res", server["ssh_home"])
            _, hout, herr = ssh.run(hcmd, timeout=180)
            remote_hashes = parse_remote_hash_res(hout)
            if remote_hashes is None:
                emitter.log("WARN", "获得远端 hash 列表失败或格式不可解析，将全量上传本地资源")

        added: list[tuple[str, str]] = []
        modified: list[tuple[str, str]] = []
        deleted: list[str] = []

        if remote_hashes is None or force_all:
            added = [(loc, rem) for rem, loc in local_map.items()]
        else:
            emitter.log("INFO", "正在并行计算本地文件 MD5 并比对差异…")
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, (os.cpu_count() or 4))) as pool:
                fut_map = {pool.submit(compute_local_file_md5, loc): (rem, loc) for rem, loc in local_map.items()}
                for fut in concurrent.futures.as_completed(fut_map):
                    rem, loc = fut_map[fut]
                    h1, h2 = fut.result()
                    rpair = remote_hashes.get(rem)
                    if rpair is None:
                        added.append((loc, rem))
                    else:
                        rh1, rh2 = rpair
                        matched = (h1 and (h1 == rh1 or (rh2 and h1 == rh2))) or (h2 and (h2 == rh1 or (rh2 and h2 == rh2)))
                        if not matched:
                            modified.append((loc, rem))

            # Only consider remote deletions under managed ResPathCfg.xml prefixes & extensions
            managed_rules = [(e["remote"].lstrip("/"), set(e["types"])) for e in res_paths]
            for rem in remote_hashes.keys():
                if rem in local_map:
                    continue
                ext = os.path.splitext(rem)[1].lstrip(".").lower()
                if any(rem.startswith(pref) and (not ts or ext in ts) for pref, ts in managed_rules):
                    deleted.append(rem)

            emitter.log(
                "INFO",
                f"哈希差异比对：远端 {len(remote_hashes)} 个 / 本地 {len(local_map)} 个，"
                f"新增 {len(added)} · 修改 {len(modified)} · 删除 {len(deleted)}",
            )

        to_upload = added + modified
        if not to_upload and not deleted:
            msg = "配表与资源数据完全一致，本次无上传行为"
            emitter.log("OK", msg)
            res = {
                "success": True,
                "uploaded_count": 0,
                "deleted_count": 0,
                "message": msg,
            }
            emitter.emit("result", **res)
            return res

        if deleted:
            emitter.log("INFO", f"正在删除服务器多余文件（{len(deleted)} 个）…")
            for i in range(0, len(deleted), 100):
                chunk = deleted[i : i + 100]
                rm_args = " ".join(shlex.quote(f"{server['ssh_home']}/{p.lstrip('/')}") for p in chunk)
                ssh.run(f"rm -f {rm_args}", timeout=60)

        uploaded_cnt = 0
        if to_upload:
            emitter.log("INFO", f"正在上传 {len(to_upload)} 个新增/变更文件…")
            uploaded_cnt = ssh.upload_files_tar(to_upload, emitter)

        if "mark-upload-res" in commands:
            mcmd = render_command(commands, "mark-upload-res", server["ssh_home"])
            ssh.run(mcmd, timeout=30)

        if "res_check" in commands:
            emitter.log("INFO", "正在执行服务器配表检查（pj res-check -l）…")
            rcmd = render_command(commands, "res_check", server["ssh_home"])
            rc_code, _ = ssh.run_stream(rcmd, emitter, timeout=600)
            if rc_code != 0:
                msg = f"资源已上传（{uploaded_cnt} 个），但配表检查未通过（exit={rc_code}），已中止后续热更/重启"
                emitter.log("FAIL", msg)
                res = {"success": False, "uploaded_count": uploaded_cnt, "deleted_count": len(deleted), "message": msg, "error": msg}
                emitter.emit("result", **res)
                return res

        if mode == "reload":
            emitter.log("INFO", "正在执行服务器热更（pj reload）…")
            rl_cmd = render_command(commands, "reload", server["ssh_home"])
            rl_code, _ = ssh.run_stream(rl_cmd, emitter, timeout=300)
            if rl_code != 0:
                msg = f"热更命令返回非零状态（exit={rl_code}），请检查日志"
                emitter.log("FAIL", msg)
                res = {"success": False, "uploaded_count": uploaded_cnt, "deleted_count": len(deleted), "message": msg, "error": msg}
                emitter.emit("result", **res)
                return res
        elif mode == "restart":
            emitter.log("INFO", "正在重启服务器使配置生效…")
            ssh.run_stream(render_command(commands, "stop", server["ssh_home"]), emitter, timeout=180)
            _wait_service_state(ssh, commands, server["ssh_home"], "stopped", emitter, max_wait_sec=90)
            ssh.run_stream(render_command(commands, "start", server["ssh_home"]), emitter, timeout=240)
            final_state, stopped_services, status_raw = _wait_service_state(
                ssh, commands, server["ssh_home"], "running", emitter, max_wait_sec=120
            )
            if final_state != "running":
                detail = ", ".join(stopped_services) if stopped_services else final_state
                msg = f"资源已上传（{uploaded_cnt} 个），但重启后服务异常（未运行：{detail}）"
                emitter.log("FAIL", msg)
                res = {
                    "success": False,
                    "uploaded_count": uploaded_cnt,
                    "deleted_count": len(deleted),
                    "service_state": final_state,
                    "stopped_services": stopped_services,
                    "status_raw": status_raw,
                    "message": msg,
                    "error": msg,
                }
                emitter.emit("result", **res)
                return res

        elapsed = time.monotonic() - t0
        msg = f"上传{'并热更' if mode == 'reload' else ('并重启' if mode == 'restart' else '')}完成：上传 {uploaded_cnt} 个、删除 {len(deleted)} 个（耗时 {elapsed:.1f}s）"
        emitter.log("OK", msg)
        res = {"success": True, "uploaded_count": uploaded_cnt, "deleted_count": len(deleted), "message": msg}
        emitter.emit("result", **res)
        return res
    finally:
        ssh.cleanup_askpass()


def op_versions_list(
    server: dict[str, Any],
    commands: dict[str, dict[str, Any]],
    psp_dir: str = "",
) -> dict[str, Any]:
    ssh = PspSshSession(server)
    try:
        cmd = render_command(commands, "list_version", server["ssh_home"])
        _, out, err = ssh.run(cmd, timeout=60)
        items = parse_version_list(out or err)
        res: dict[str, Any] = {"success": True, "items": items, "count": len(items)}
        if psp_dir:
            res["local_content_commit"] = read_local_content_commit(psp_dir)
        return res
    finally:
        ssh.cleanup_askpass()


def op_upgrade(
    psp_dir: str,
    server: dict[str, Any],
    commands: dict[str, dict[str, Any]],
    mode: str,
    version: str,
    emitter: EventEmitter,
) -> dict[str, Any]:
    ver = (version or "").strip()
    if not ver:
        raise PspError("请先从版本列表选择一个版本")
    _audit_log(f"upgrade.{mode}", server["name"], f"version={ver}")

    # Validate candidate against live list_version to prevent command injection
    vlist = op_versions_list(server, commands)
    valid_names = {x["name"] for x in vlist.get("items", [])}
    if valid_names and ver not in valid_names:
        raise PspError(f"版本「{ver}」不在服务器候选列表中，请先刷新版本列表再选择")

    ssh = PspSshSession(server)
    try:
        emitter.emit("state", phase="upgrading")
        if mode == "hot":
            for step_name, label in (
                ("hot_stop_server_scene", "热停 scened"),
                ("hot_stop_server_world", "热停 world"),
                ("hot_upgrade", f"热更新 {ver}"),
                ("hot_start_server", "热启动服务"),
            ):
                if step_name not in commands:
                    continue
                emitter.log("INFO", f"正在执行 {label}…")
                sc = render_command(commands, step_name, server["ssh_home"], cmd_para=shlex.quote(ver))
                code, _ = ssh.run_stream(sc, emitter, timeout=1800)
                if code != 0:
                    msg = f"{label} 失败（exit={code}）"
                    emitter.log("FAIL", msg)
                    res = {"success": False, "message": msg, "error": msg}
                    emitter.emit("result", **res)
                    return res
            msg = f"热更新 {ver} 完成"
            emitter.log("OK", msg)
            res = {"success": True, "message": msg}
            emitter.emit("result", **res)
            return res

        cmd_key = "update_ex" if mode == "keep" else "upgrade"
        label = "不删档更新" if mode == "keep" else ("删档且自动上传更新" if mode == "auto" else "删档更新")
        emitter.log("INFO", f"开始{label}至版本：{ver}…")
        sc = render_command(commands, cmd_key, server["ssh_home"], cmd_para=shlex.quote(ver))
        code, out = ssh.run_stream(sc, emitter, timeout=3600)
        if code != 0 or "upgrade failed" in out.lower():
            msg = f"{label}失败（exit={code}）"
            emitter.log("FAIL", msg)
            res = {"success": False, "message": msg, "error": msg}
            emitter.emit("result", **res)
            return res

        if mode == "auto":
            emitter.log("INFO", "版本更新完成，继续自动上传本地资源并重启…")
            return op_upload(
                psp_dir=psp_dir,
                server=server,
                commands=commands,
                mode="restart",
                skip_combine=False,
                skip_schema_check=False,
                force_all=False,
                emitter=emitter,
            )

        msg = f"{label}至 {ver} 完成"
        emitter.log("OK", msg)
        res = {"success": True, "message": msg}
        emitter.emit("result", **res)
        return res
    finally:
        ssh.cleanup_askpass()


def op_actors_list(server: dict[str, Any], commands: dict[str, dict[str, Any]], dumps: bool) -> dict[str, Any]:
    ssh = PspSshSession(server)
    try:
        key = "list_actor_dump" if dumps else "get_actor_dump"
        sc = render_command(commands, key, server["ssh_home"])
        _, out, err = ssh.run(sc, timeout=60)
        items = parse_actor_lines(out or err)
        return {"success": True, "items": items, "count": len(items)}
    finally:
        ssh.cleanup_askpass()


def op_cmd_run(
    psp_dir: str,
    server: dict[str, Any],
    commands: dict[str, dict[str, Any]],
    cmd_name: str,
    para: str,
    emitter: EventEmitter,
) -> dict[str, Any]:
    if cmd_name not in commands:
        raise PspError(f"未找到命令配置：{cmd_name}")
    safe_para = (para or "").strip()
    if cmd_name == "pack_resource_with_version" and not safe_para:
        safe_para = load_psp_cfg(psp_dir).get("cur_version", "")
        if not safe_para:
            raise PspError("无法从本地 version.cnf 读取 cur_version，请手动传入版本号参数")
    if cmd_name == "compress-log" and safe_para:
        if not re.fullmatch(r"[A-Za-z0-9._\-\u4e00-\u9fff]+", safe_para):
            raise PspError("日志备份名称只允许字母、数字、. _ - 和中文")

    _audit_log(f"cmd.{cmd_name}", server["name"], f"para={safe_para}")
    ssh = PspSshSession(server)
    try:
        emitter.emit("state", phase="running")
        emitter.log("INFO", f"执行命令 {cmd_name}" + (f"（参数：{safe_para}）" if safe_para else "") + "…")
        # For commands that pass a single token (like copy_actor/paste_actor/pack_resource_with_version), quote safely if spaces/parens exist
        rendered_para = shlex.quote(safe_para) if (safe_para and cmd_name in ("pack_resource_with_version", "copy_actor", "paste_actor", "compress-log")) else safe_para
        script = render_command(commands, cmd_name, server["ssh_home"], cmd_para=rendered_para, user_name=resolve_lock_username(server["ssh_ip"]))
        code, _ = ssh.run_stream(script, emitter, timeout=900)
        ok = code == 0
        msg = f"命令 {cmd_name} {'执行完成' if ok else f'执行失败 (exit={code})'}"
        emitter.log("OK" if ok else "FAIL", msg)
        res = {"success": ok, "message": msg}
        emitter.emit("result", **res)
        return res
    finally:
        ssh.cleanup_askpass()


def op_exec(
    server: dict[str, Any],
    script: str,
    emitter: EventEmitter,
) -> dict[str, Any]:
    lines = [ln.strip() for ln in (script or "").splitlines() if ln.strip()]
    if not lines:
        raise PspError("请输入要执行的服务器 Shell 命令")
    joined = " && ".join(lines)
    _audit_log("exec", server["name"], f"script={joined[:200]}")
    ssh = PspSshSession(server)
    try:
        emitter.emit("state", phase="running")
        emitter.log("INFO", f"在 {server['name']} ({server['ssh_home']}/home) 执行自定义命令…")
        full = f"cd {shlex.quote(server['ssh_home'])} && cd home && ({joined})"
        code, _ = ssh.run_stream(full, emitter, timeout=900)
        ok = code == 0
        msg = f"自定义命令{'执行完成' if ok else f'返回非零状态 (exit={code})'}"
        emitter.log("OK" if ok else "FAIL", msg)
        res = {"success": ok, "message": msg}
        emitter.emit("result", **res)
        return res
    finally:
        ssh.cleanup_askpass()


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------

def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="xyy_psp.py", description="Mac-native PSP server version & resource backend")
    parser.add_argument("--workspace", default="", help="P4 workspace root path")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_cfg = sub.add_parser("config")
    p_cfg.add_argument("--json", action="store_true")

    p_st = sub.add_parser("status")
    p_st.add_argument("--server", required=True)
    p_st.add_argument("--lock", action="store_true")
    p_st.add_argument("--stream", action="store_true")
    p_st.add_argument("--json", action="store_true")

    p_dc = sub.add_parser("disconnect")
    p_dc.add_argument("--server", required=True)
    p_dc.add_argument("--json", action="store_true")

    p_lr = sub.add_parser("lock-renew")
    p_lr.add_argument("--server", required=True)
    p_lr.add_argument("--json", action="store_true")

    p_sv = sub.add_parser("service")
    p_sv.add_argument("--server", required=True)
    p_sv.add_argument("--action", choices=["start", "stop", "force-stop", "force-restart"], required=True)
    p_sv.add_argument("--stream", action="store_true")
    p_sv.add_argument("--json", action="store_true")

    p_cb = sub.add_parser("combine-res")
    p_cb.add_argument("--force", action="store_true")
    p_cb.add_argument("--stream", action="store_true")
    p_cb.add_argument("--json", action="store_true")

    p_up = sub.add_parser("upload")
    p_up.add_argument("--server", required=True)
    p_up.add_argument("--mode", choices=["reload", "restart", "only"], default="reload")
    p_up.add_argument("--skip-combine", action="store_true")
    p_up.add_argument("--skip-schema-check", action="store_true")
    p_up.add_argument("--force-all", action="store_true")
    p_up.add_argument("--stream", action="store_true")
    p_up.add_argument("--json", action="store_true")

    p_vl = sub.add_parser("versions-list")
    p_vl.add_argument("--server", required=True)
    p_vl.add_argument("--json", action="store_true")

    p_ug = sub.add_parser("upgrade")
    p_ug.add_argument("--server", required=True)
    p_ug.add_argument("--mode", choices=["keep", "wipe", "auto", "hot"], required=True)
    p_ug.add_argument("--version", required=True)
    p_ug.add_argument("--stream", action="store_true")
    p_ug.add_argument("--json", action="store_true")

    p_al = sub.add_parser("actors-list")
    p_al.add_argument("--server", required=True)
    p_al.add_argument("--dumps", action="store_true")
    p_al.add_argument("--json", action="store_true")

    p_cr = sub.add_parser("cmd-run")
    p_cr.add_argument("--server", required=True)
    p_cr.add_argument("--name", required=True)
    p_cr.add_argument("--para", default="")
    p_cr.add_argument("--stream", action="store_true")
    p_cr.add_argument("--json", action="store_true")

    p_ex = sub.add_parser("exec")
    p_ex.add_argument("--server", required=True)
    p_ex.add_argument("--script", required=True)
    p_ex.add_argument("--stream", action="store_true")
    p_ex.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    psp_dir = resolve_psp_dir(args.workspace)
    agent_server = str(getattr(args, "server", "") or "")
    agent_enabled = args.cmd not in ("config", "lock-renew")
    emitter = EventEmitter(
        stream=getattr(args, "stream", False),
        agent_action=args.cmd,
        agent_server=agent_server,
        agent_enabled=agent_enabled,
    )
    if agent_enabled and agent_event_log is not None:
        srv_suffix = f" ({agent_server})" if agent_server else ""
        extra_desc = ""
        if args.cmd == "upload":
            extra_desc = f" mode={args.mode}"
        elif args.cmd == "service":
            extra_desc = f" action={args.action}"
        elif args.cmd == "upgrade":
            extra_desc = f" mode={args.mode} version={args.version}"
        elif args.cmd == "cmd-run":
            extra_desc = f" name={args.name}"
        agent_event_log.emit_agent_event(
            module="psp",
            action=args.cmd,
            event="start",
            level="INFO",
            message=f"▶ PSP {args.cmd}{extra_desc}{srv_suffix}",
            server=agent_server,
        )

    try:
        if args.cmd == "config":
            res = op_config(psp_dir)
        elif args.cmd == "combine-res":
            res = combine_terrain_resources(psp_dir, force=args.force, emitter=emitter)
            res["success"] = True
            emitter.emit("result", **res)
        else:
            servers = load_servers(psp_dir)
            commands = load_commands(psp_dir)
            server = _find_server(servers, args.server)
            if args.cmd == "status":
                res = op_status(psp_dir, server, commands, do_lock=args.lock, emitter=emitter)
            elif args.cmd == "disconnect":
                res = op_disconnect(server)
            elif args.cmd == "lock-renew":
                res = op_lock_renew(server, commands)
            elif args.cmd == "service":
                res = op_service(psp_dir, server, commands, args.action, emitter)
            elif args.cmd == "upload":
                res = op_upload(
                    psp_dir, server, commands,
                    mode=args.mode,
                    skip_combine=args.skip_combine,
                    skip_schema_check=args.skip_schema_check,
                    force_all=args.force_all,
                    emitter=emitter,
                )
            elif args.cmd == "versions-list":
                res = op_versions_list(server, commands, psp_dir=psp_dir)
            elif args.cmd == "upgrade":
                res = op_upgrade(psp_dir, server, commands, args.mode, args.version, emitter)
            elif args.cmd == "actors-list":
                res = op_actors_list(server, commands, dumps=args.dumps)
            elif args.cmd == "cmd-run":
                res = op_cmd_run(psp_dir, server, commands, args.name, args.para, emitter)
            elif args.cmd == "exec":
                res = op_exec(server, args.script, emitter)
            else:
                raise PspError(f"Unknown subcommand: {args.cmd}")

        if agent_enabled and agent_event_log is not None and not emitter._agent_result_emitted:
            ok = bool(res.get("success", True))
            msg = str(res.get("message") or (f"PSP {args.cmd} 完成" if ok else f"PSP {args.cmd} 失败"))
            agent_event_log.emit_agent_event(
                module="psp",
                action=args.cmd,
                event="result",
                level="OK" if ok else "FAIL",
                message=msg,
                server=agent_server,
                success=ok,
                extra={
                    "service_state": res.get("service_state"),
                    "version_summary": res.get("version_summary"),
                },
            )

        if getattr(args, "stream", False):
            return 0 if res.get("success", True) else 1
        sys.stdout.write(json.dumps(res, ensure_ascii=False, indent=None if getattr(args, "json", False) else 2) + "\n")
        return 0 if res.get("success", True) else 1
    except Exception as exc:
        err_obj = {"success": False, "error": str(exc), "message": str(exc)}
        if agent_enabled and agent_event_log is not None and not emitter._agent_result_emitted:
            agent_event_log.emit_agent_event(
                module="psp",
                action=args.cmd,
                event="result",
                level="FAIL",
                message=str(exc),
                server=agent_server,
                success=False,
            )
        if getattr(args, "stream", False):
            emitter.log("FAIL", str(exc))
            emitter.emit("result", **err_obj)
        else:
            sys.stdout.write(json.dumps(err_obj, ensure_ascii=False) + "\n")
            sys.stdout.flush()
        return 1


if __name__ == "__main__":
    sys.exit(main())
