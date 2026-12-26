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
import re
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


# ---------------------------------------------------------------------------
# Perforce special-character path codec (%, @, #, *)
#
# Perforce conventions:
#   - Depot paths returned by `p4` (`depotFile`, warning messages) are ALREADY
#     wildcard-escaped (%40, %23, %25, %2A). Re-escaping them causes double
#     escaping (%40 -> %2540) and `no such file(s).` errors!
#   - Local filesystem paths (`clientFile`, `path` from `where`, local clobber
#     paths) are LITERAL unescaped paths (@, #, %, *). Passing them unescaped
#     to `p4 edit/delete/sync/fstat/revert` breaks revision/wildcard parsing.
#   - Exception: `p4 add -f` expects LITERAL unescaped local paths.
# ---------------------------------------------------------------------------

_P4_REV_SUFFIX_RE = re.compile(r"#(?:\d+|none|head)$", re.IGNORECASE)
_P4_UNESCAPE_RE = re.compile(r"%(25|40|23|2[aA])")
_P4_UNESCAPE_MAP = {
    "25": "%",
    "40": "@",
    "23": "#",
    "2a": "*",
    "2A": "*",
}
_P4_ESCAPE_MAP = {
    "%": "%25",
    "@": "%40",
    "#": "%23",
    "*": "%2A",
}
# Matches an existing valid P4 escape token OR a single raw special char to escape.
_P4_DEPOT_SAFE_RE = re.compile(r"%(?:25|40|23|2[aA])|([%@#\*])")


def strip_p4_rev(path: str) -> str:
    """Strip trailing Perforce revision suffix (#123, #head, #none)."""
    return _P4_REV_SUFFIX_RE.sub("", (path or "").strip())


def escape_p4_path(raw_path: str) -> str:
    """Escape a LITERAL (unescaped) local or display path into Perforce wildcard syntax once."""
    return (
        (raw_path or "")
        .replace("%", "%25")
        .replace("#", "%23")
        .replace("@", "%40")
        .replace("*", "%2A")
    )


def unescape_p4_path(p4_path: str) -> str:
    """Single-pass lossless unescape from Perforce depot syntax (%40/%23/%2A/%25) to literal path."""
    if not p4_path or "%" not in p4_path:
        return p4_path or ""
    return _P4_UNESCAPE_RE.sub(lambda m: _P4_UNESCAPE_MAP[m.group(1)], p4_path)


def to_p4_file_arg(path: str, *, is_depot_escaped: Optional[bool] = None) -> str:
    """
    Convert a depot or local path into a safe single-escaped Perforce file argument.

    - Strips trailing revision specifier (#rev/#head/#none).
    - If `is_depot_escaped=False`, always escapes literal wildcards once.
    - If `is_depot_escaped=True` or auto-detected (`//...`), preserves existing valid
      P4 escape sequences (%25/%40/%23/%2A) without double-escaping while still
      escaping any stray raw @, #, *, or bare %.
    """
    cleaned = strip_p4_rev(path)
    if not cleaned:
        return ""
    treat_as_depot = is_depot_escaped if is_depot_escaped is not None else cleaned.startswith("//")
    if not treat_as_depot:
        return escape_p4_path(cleaned)
    return _P4_DEPOT_SAFE_RE.sub(
        lambda m: _P4_ESCAPE_MAP[m.group(1)] if m.group(1) else m.group(0),
        cleaned,
    )


def depot_to_stream_relative(depot_file: str, stream_root: str, *, unescape: bool = True) -> str:
    """Convert a P4 depot path to stream-relative display/rule path (`/client/...`)."""
    dp = strip_p4_rev(depot_file)
    if stream_root and dp.lower().startswith(stream_root.rstrip("/").lower() + "/"):
        rel = "/" + dp[len(stream_root.rstrip("/")) + 1 :]
    else:
        rel = dp
    return unescape_p4_path(rel) if unescape else rel


def depot_to_local_path(depot_file: str, client_root: str, stream_root: str) -> str:
    """Map a P4-escaped depot path to a literal unescaped local filesystem path."""
    if not depot_file or not client_root:
        return ""
    rel = depot_to_stream_relative(depot_file, stream_root, unescape=True)
    if rel.startswith("/") and not rel.startswith("//"):
        return os.path.join(client_root, rel.lstrip("/"))
    return ""


def local_to_depot_path(client_file: str, client_root: str, stream_root: str) -> str:
    """Map a literal unescaped local filesystem path to a canonical P4-escaped depot path."""
    if not client_file or not client_root or not stream_root:
        return ""
    norm_root = os.path.normpath(client_root)
    norm_cf = os.path.normpath(client_file)
    if norm_cf == norm_root:
        return stream_root.rstrip("/")
    if norm_cf.startswith(norm_root + os.sep):
        rel = norm_cf[len(norm_root) :].replace(os.sep, "/")
        return stream_root.rstrip("/") + escape_p4_path(rel)
    return ""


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
