#!/usr/bin/env python3
"""
Shared self-contained Perforce runtime helper for XYY_Mac_Helper Python backends.

Eliminates reliance on externally installed `p4` CLI and external `~/.p4tickets` / `p4 set`:
1. Resolves App-bundled arm64 `p4` (`Contents/Resources/bin/p4`) first.
2. Reads credentials from explicit args -> process env -> Helper UserDefaults plist.
3. Isolates `P4TICKETS` inside AppSupport when a password is configured so expired
   external tickets never break Helper, and auto-runs `p4 login` if a server requires tickets.
"""
from __future__ import annotations

import os
import plistlib
import shutil
import subprocess
from typing import Optional

APP_SUPPORT_DIR = os.path.expanduser("~/Library/Application Support/XYY_Mac_Helper")
ISOLATED_TICKETS_PATH = os.path.join(APP_SUPPORT_DIR, "p4tickets")
HELPER_PLIST_PATH = os.path.expanduser("~/Library/Preferences/local.tools.xyy-mac-helper.plist")

SYSTEM_P4_PATHS = (
    "/usr/local/bin/p4",
    "/opt/homebrew/bin/p4",
    "/usr/bin/p4",
)

_AUTH_ERROR_MARKERS = (
    "your session has expired",
    "please login again",
    "perforce password (p4passwd) invalid or unset",
    "password not allowed at this server security level",
    "password invalid",
    "must login",
)


def _is_executable(path: Optional[str]) -> bool:
    return bool(path and os.path.isfile(path) and os.access(path, os.X_OK))


def load_helper_p4_prefs() -> dict[str, str]:
    """Read Helper's saved Perforce settings from its UserDefaults plist."""
    if not os.path.isfile(HELPER_PLIST_PATH):
        return {}
    try:
        with open(HELPER_PLIST_PATH, "rb") as f:
            data = plistlib.load(f)
        if not isinstance(data, dict):
            return {}
        return {
            "binary": str(data.get("xyy.p4Binary") or "").strip(),
            "port": str(data.get("xyy.p4Port") or "").strip(),
            "client": str(data.get("xyy.p4Client") or "").strip(),
            "user": str(data.get("xyy.p4User") or "").strip(),
            "password": str(data.get("xyy.p4Password") or "").strip(),
        }
    except Exception:
        return {}


def find_bundled_p4() -> Optional[str]:
    """Locate the arm64 `p4` binary bundled inside XYY_Mac_Helper.app (or dev Resources/bin)."""
    here = os.path.dirname(os.path.abspath(__file__))
    candidates = (
        os.path.join(here, "bin", "p4"),
        "/Applications/XYY_Mac_Helper.app/Contents/Resources/bin/p4",
        os.path.join(APP_SUPPORT_DIR, "bin", "p4"),
    )
    for cand in candidates:
        if _is_executable(cand):
            return cand
    return None


def find_p4_binary(preferred: Optional[str] = None) -> str:
    """Resolve `p4` binary: explicit non-system override -> App-bundled -> system fallback."""
    prefs = load_helper_p4_prefs()
    configured = (
        (preferred or "").strip()
        or (os.environ.get("XYY_P4_BINARY") or "").strip()
        or prefs.get("binary", "")
    )

    # Respect an explicit custom binary outside standard system install paths
    if configured and configured not in SYSTEM_P4_PATHS and _is_executable(configured):
        return configured

    bundled = find_bundled_p4()
    if bundled:
        return bundled

    if _is_executable(configured):
        return configured

    for cand in (*SYSTEM_P4_PATHS, shutil.which("p4")):
        if _is_executable(cand):
            return cand  # type: ignore[return-value]
    return "p4"


def resolve_p4_config(
    port: Optional[str] = None,
    user: Optional[str] = None,
    client: Optional[str] = None,
    password: Optional[str] = None,
    binary: Optional[str] = None,
) -> dict[str, str]:
    """Merge explicit args > process env > Helper UserDefaults plist."""
    prefs = load_helper_p4_prefs()
    resolved_port = (port or "").strip() or (os.environ.get("P4PORT") or "").strip() or prefs.get("port", "")
    resolved_user = (user or "").strip() or (os.environ.get("P4USER") or "").strip() or prefs.get("user", "")
    resolved_client = (client or "").strip() or (os.environ.get("P4CLIENT") or "").strip() or prefs.get("client", "")
    resolved_password = (password or "").strip() or (os.environ.get("P4PASSWD") or "").strip() or prefs.get("password", "")
    resolved_binary = find_p4_binary(binary)
    return {
        "binary": resolved_binary,
        "port": resolved_port,
        "user": resolved_user,
        "client": resolved_client,
        "password": resolved_password,
    }


def build_p4_env(
    base_env: Optional[dict[str, str]] = None,
    port: str = "",
    user: str = "",
    client: str = "",
    password: str = "",
    binary: str = "",
) -> dict[str, str]:
    """Build subprocess env with Helper P4 credentials and isolated P4TICKETS when password is set."""
    env = dict(base_env) if base_env is not None else os.environ.copy()
    home = os.path.expanduser("~")
    env.setdefault("HOME", home)
    env.setdefault("LANG", "en_US.UTF-8")
    env.setdefault("LC_ALL", "en_US.UTF-8")
    env.setdefault("P4CHARSET", "utf8")

    extra_bins: list[str] = []
    if binary and os.path.isfile(binary):
        extra_bins.append(os.path.dirname(os.path.abspath(binary)))
    bundled = find_bundled_p4()
    if bundled:
        extra_bins.append(os.path.dirname(os.path.abspath(bundled)))
    extra_bins.extend([
        os.path.join(home, ".local", "bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
    ])
    old_parts = [p for p in env.get("PATH", "").split(":") if p]
    merged: list[str] = []
    for p in extra_bins + old_parts:
        if p and p not in merged:
            merged.append(p)
    env["PATH"] = ":".join(merged)

    if binary:
        env["XYY_P4_BINARY"] = binary
    if port:
        env["P4PORT"] = port
    if user:
        env["P4USER"] = user
    if client:
        env["P4CLIENT"] = client
    if password:
        env["P4PASSWD"] = password
        try:
            os.makedirs(APP_SUPPORT_DIR, exist_ok=True)
        except OSError:
            pass
        env["P4TICKETS"] = ISOLATED_TICKETS_PATH
    return env


def global_p4_flags(port: str = "", user: str = "", client: str = "") -> list[str]:
    flags = ["-C", "utf8"]
    if port:
        flags.extend(["-p", port])
    if user:
        flags.extend(["-u", user])
    if client:
        flags.extend(["-c", client])
    return flags


def is_p4_auth_error(text: str) -> bool:
    low = (text or "").lower()
    return any(marker in low for marker in _AUTH_ERROR_MARKERS)


def try_auto_login(
    binary: str,
    env: dict[str, str],
    port: str = "",
    user: str = "",
    password: str = "",
    workspace: str = "",
) -> tuple[bool, str]:
    """Mint a ticket into Helper's isolated P4TICKETS using configured password (needed for security>=3)."""
    if not password:
        return False, "未配置 P4 密码"
    cmd = [binary, "-C", "utf8"]
    if port:
        cmd.extend(["-p", port])
    if user:
        cmd.extend(["-u", user])
    cmd.append("login")
    login_env = dict(env)
    # Remove P4PASSWD during `p4 login` so stdin password is used cleanly across server versions
    login_env.pop("P4PASSWD", None)
    try:
        os.makedirs(APP_SUPPORT_DIR, exist_ok=True)
        login_env["P4TICKETS"] = ISOLATED_TICKETS_PATH
        proc = subprocess.run(
            cmd,
            cwd=workspace if workspace and os.path.isdir(workspace) else None,
            env=login_env,
            input=(password + "\n").encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=15,
        )
        if os.path.isfile(ISOLATED_TICKETS_PATH):
            try:
                os.chmod(ISOLATED_TICKETS_PATH, 0o600)
            except OSError:
                pass
        if proc.returncode == 0:
            return True, ""
        err = (proc.stderr or proc.stdout).decode("utf-8", errors="replace").strip()
        return False, err or f"p4 login exit={proc.returncode}"
    except Exception as exc:
        return False, str(exc)
