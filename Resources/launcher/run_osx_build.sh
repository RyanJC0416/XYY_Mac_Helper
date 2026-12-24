#!/usr/bin/env bash
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:${PATH}"

# XYY_Mac_Helper built-in macOS StandaloneOSX incremental build & packaging runner.
# Supports both Helper env-driven invocation:
#   XYY_BUILD_PROJECT_PATH=... XYY_SOURCE_WORKSPACE=... run_osx_build.sh [tag] [extra_params]
# and standalone CLI flags:
#   run_osx_build.sh --project-path <unity_dir> [--src-root <p4_root>] [--tag <tag>]
#                    [--incremental|--clean] [--skip-bundles] [--profile quiet|balanced|full]
#                    [--cl <num>] [--app-name Summer] [--extra-params ",k=v"] [--no-package]

PROJECT_PATH="${XYY_BUILD_PROJECT_PATH:-}"
SRC_ROOT="${XYY_SOURCE_WORKSPACE:-}"
UNITY_BIN="${XYY_UNITY_BIN:-}"

TAG="${XYY_BUILD_TAG:-build1}"
EXTRA_PARAMS=""
PROFILE="${XYY_THERMAL_PROFILE:-quiet}"
CLEAN_BUILD_CACHE="${XYY_CLEAN_BUILD_CACHE:-false}"
BUILD_BUNDLES="true"
APP_NAME="Summer"
CL_OVERRIDE="${XYY_BUILD_CL:-}"
TRIGGER_STAMP_OVERRIDE="${XYY_BUILD_TS:-}"
PACKAGE_NAME_OVERRIDE="${XYY_PACKAGE_NAME:-}"
SKIP_PACKAGE=0

usage() {
  cat <<'EOF'
Usage: run_osx_build.sh [OPTIONS] [TAG] [EXTRA_PARAMS]

Options:
  --project-path <dir>    Unity project directory containing Assets/ (or env XYY_BUILD_PROJECT_PATH)
  --src-root <dir>        Formal P4 workspace root for one-way sync & CL lookup (or env XYY_SOURCE_WORKSPACE)
  --unity-bin <path>      Unity executable path (auto-detected if omitted)
  --tag <name>            Build log/wrapper tag (default: build1)
  --incremental           Reuse Bee/IL2CPP/xasset caches (clean_build_cache=false, default)
  --clean                 Force clean player build cache (clean_build_cache=true; preserves Library/)
  --skip-bundles          Reuse existing StreamingAssets/PlayerAssets (build_bundles=false)
  --profile <mode>        CPU/thermal profile: quiet (default), balanced, or full
  --cl <number>           Override P4 changelist number (otherwise auto-detected)
  --app-name <name>       Output .app base name (default: Summer)
  --extra-params <str>    Extra comma-prefixed parameters appended to build_macros/PARAMS
  --no-package            Skip staging Build/OSX/Packages/XYY_Mac_CL<cl>_<yyyyMMdd_HHmm>/
  -h, --help              Show this help message
EOF
}

POSITIONAL=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --project-path)
      PROJECT_PATH="${2:?missing value for --project-path}"
      shift 2
      ;;
    --src-root)
      SRC_ROOT="${2:?missing value for --src-root}"
      shift 2
      ;;
    --unity-bin)
      UNITY_BIN="${2:?missing value for --unity-bin}"
      shift 2
      ;;
    --tag)
      TAG="${2:?missing value for --tag}"
      shift 2
      ;;
    --incremental)
      CLEAN_BUILD_CACHE="false"
      shift
      ;;
    --clean)
      CLEAN_BUILD_CACHE="true"
      shift
      ;;
    --skip-bundles)
      BUILD_BUNDLES="false"
      shift
      ;;
    --profile)
      PROFILE="${2:?missing value for --profile}"
      shift 2
      ;;
    --cl)
      CL_OVERRIDE="${2:?missing value for --cl}"
      shift 2
      ;;
    --app-name)
      APP_NAME="${2:?missing value for --app-name}"
      shift 2
      ;;
    --extra-params)
      EXTRA_PARAMS="${2:?missing value for --extra-params}"
      shift 2
      ;;
    --no-package)
      SKIP_PACKAGE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [ "${#POSITIONAL[@]}" -ge 1 ]; then
  TAG="${POSITIONAL[0]}"
fi
if [ "${#POSITIONAL[@]}" -ge 2 ]; then
  EXTRA_PARAMS="${POSITIONAL[1]}"
fi

# Resolve PROJECT_PATH from current working directory if not passed explicitly
if [ -z "$PROJECT_PATH" ]; then
  if [ -d "$PWD/client/unity/Assets" ] || [ -d "$PWD/client/unity/ProjectSettings" ]; then
    PROJECT_PATH="$PWD/client/unity"
  elif [ -d "$PWD/Assets" ] || [ -d "$PWD/ProjectSettings" ]; then
    PROJECT_PATH="$PWD"
  fi
fi

if [ -z "$PROJECT_PATH" ] || [ ! -d "$PROJECT_PATH" ]; then
  echo "ERROR: Unity build project path not found. Pass --project-path or set XYY_BUILD_PROJECT_PATH." >&2
  exit 2
fi

# Auto-detect Unity binary if not explicitly provided
if [ -z "$UNITY_BIN" ]; then
  if [ -x "/Applications/Unity/Unity.app/Contents/MacOS/Unity" ]; then
    UNITY_BIN="/Applications/Unity/Unity.app/Contents/MacOS/Unity"
  else
    HUB_UNITY="$(ls -dt /Applications/Unity/Hub/Editor/*/Unity.app/Contents/MacOS/Unity 2>/dev/null | head -n 1 || true)"
    if [ -n "$HUB_UNITY" ] && [ -x "$HUB_UNITY" ]; then
      UNITY_BIN="$HUB_UNITY"
    fi
  fi
fi

if [ -z "$UNITY_BIN" ] || [ ! -x "$UNITY_BIN" ]; then
  echo "ERROR: Unity executable not found (checked /Applications/Unity and Unity Hub)." >&2
  exit 2
fi

# Normalize thermal profile aliases from Helper (silent -> quiet)
case "$PROFILE" in
  silent|quiet) PROFILE="quiet" ;;
  balanced) PROFILE="balanced" ;;
  full|full_speed) PROFILE="full" ;;
  *)
    echo "ERROR: Invalid --profile '$PROFILE' (expected quiet|balanced|full)" >&2
    exit 2
    ;;
esac

resolve_cl() {
  if [ -n "$CL_OVERRIDE" ]; then
    echo "$CL_OVERRIDE"
    return 0
  fi
  local cl=""
  local p4_dir="$SRC_ROOT"
  if [ -z "$p4_dir" ] || [ ! -d "$p4_dir" ]; then
    p4_dir="$(cd "$PROJECT_PATH/../.." 2>/dev/null && pwd || echo "$PROJECT_PATH")"
  fi
  if command -v p4 >/dev/null 2>&1 && [ -d "$p4_dir" ]; then
    cl="$(p4 -d "$p4_dir" -ztag changes -m1 "$p4_dir/client/...#have" 2>/dev/null | awk '/^\.\.\. change / {print $3; exit}' || true)"
    if [ -z "$cl" ]; then
      cl="$(p4 -d "$p4_dir" -ztag changes -s submitted -m1 "$p4_dir/client/..." 2>/dev/null | awk '/^\.\.\. change / {print $3; exit}' || true)"
    fi
  fi
  if [ -z "$cl" ] && [ -n "${XYY_VCS_VERSION:-}" ]; then
    cl="$XYY_VCS_VERSION"
  fi
  if [ -z "$cl" ]; then
    cl="0"
  fi
  echo "$cl"
}

CL_NUM="$(resolve_cl)"
TRIGGER_STAMP="${TRIGGER_STAMP_OVERRIDE:-$(date +"%Y%m%d_%H%M")}"
PACKAGE_NAME="${PACKAGE_NAME_OVERRIDE:-XYY_Mac_CL${CL_NUM}_${TRIGGER_STAMP}}"

LOG_DIR="$PROJECT_PATH/Logs"
mkdir -p "$LOG_DIR"
mkdir -p "$PROJECT_PATH/Build/OSX/"{BuildLogs,Current/Bundles,BundlesCache,Players,Packages}
UNITY_LOG="$LOG_DIR/${TAG}_player_osx.log"
WRAP_LOG="$LOG_DIR/${TAG}_wrapper.log"

MACROS="BEHAVIAC_RELEASE;BEHAVIAC_EXPORT;ODIN_INSPECTOR;ODIN_INSPECTOR_3;SM_DEBUG;ODIN_INSPECTOR_3_1;FLOWCANVAS;INVECTOR_BASIC;INVECTOR_MELEE;ENABLE_LOG;MAGICACLOTH2;WWISE_ADDRESSABLES_23_1_OR_LATER;FLORA_PRESENT;GENA_PRO;GeNa_URP;GAIA_2_PRESENT;CROSS_PLATFORM_INPUT;BATTLE_DEBUG;WORLDEDITOR_ENABLED;ENABLE_DEBUG_LOG"
PARAMS="parameters:perform_type=3,build_type=2,updatable=0,build_bundles=${BUILD_BUNDLES},build_app_name=${APP_NAME},build_abi=arm64,hotupdate_script=true,dev_version=${CL_NUM},major_version=0,minor_version=0,branch_name=dev_program,region_name=cn,channel_name=tz,build_host=localhost,player_update_url=http://127.0.0.1/UpdateInfo,player_url=http://127.0.0.1/,preview_player_url=http://127.0.0.1/,clean_build_cache=${CLEAN_BUILD_CACHE},build_macros=${MACROS}${EXTRA_PARAMS}"

# Prevent MacOSCodeSignBundleCopy Permission denied from stale read-only .app or P4 read-only .bundle plugins
SRC_APP_PRE="$PROJECT_PATH/Build/OSX/Players/${APP_NAME}.app"
if [ -e "$SRC_APP_PRE" ]; then
  chmod -R u+w "$SRC_APP_PRE" 2>/dev/null || true
  rm -rf "$SRC_APP_PRE"
fi

# One-way sync writable Unity directories from formal workspace so builds NEVER write back to SRC_ROOT
if [ -n "$SRC_ROOT" ]; then
  SRC_UNITY="$SRC_ROOT"
  if [ -d "$SRC_ROOT/client/unity" ]; then
    SRC_UNITY="$SRC_ROOT/client/unity"
  fi
  REAL_SRC="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$SRC_UNITY" 2>/dev/null || echo "$SRC_UNITY")"
  REAL_DST="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$PROJECT_PATH" 2>/dev/null || echo "$PROJECT_PATH")"
  if [ "$REAL_SRC" != "$REAL_DST" ]; then
    for REL_DIR in "ProjectSettings" "Assets/Settings" "Assets/variants"; do
      SRC_D="$SRC_UNITY/$REL_DIR"
      DST_D="$PROJECT_PATH/$REL_DIR"
      if [ -d "$SRC_D" ]; then
        if [ -L "$DST_D" ]; then
          rm -f "$DST_D"
        fi
        mkdir -p "$DST_D"
        rsync -a --delete "$SRC_D/" "$DST_D/"
        chmod -R u+w "$DST_D" 2>/dev/null || true
      fi
    done
  fi
fi

START_EPOCH=$(date +%s)
START_ISO=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
{
  echo "[$TAG] START=$START_ISO"
  echo "[$TAG] CL=$CL_NUM TRIGGER_STAMP=$TRIGGER_STAMP PACKAGE_NAME=$PACKAGE_NAME PROFILE=$PROFILE CLEAN_BUILD_CACHE=$CLEAN_BUILD_CACHE"
} | tee "$WRAP_LOG"

CMD=(
  "$UNITY_BIN"
  -batchmode -quit
  -projectPath "$PROJECT_PATH"
  -buildTarget OSXUniversal
  -logFile "$UNITY_LOG"
  -executeMethod summer.editor.PerformBuilder.CommandLineBuildApp
  "$PARAMS"
)

set +e
# Always spawn Unity normally (PRI=31, NI=0) and apply taskpolicy via -p afterward,
# because macOS XNU makes `taskpolicy -b <cmd>` and `renice +15` irreversible for non-root.
"${CMD[@]}" >> "$WRAP_LOG" 2>&1 &
UNITY_PID=$!
trap 'kill -TERM "$UNITY_PID" 2>/dev/null || true' TERM INT
case "$PROFILE" in
  quiet)
    /usr/sbin/taskpolicy -b -p "$UNITY_PID" >/dev/null 2>&1 || true
    ;;
  balanced)
    /usr/sbin/taskpolicy -B -t 2 -l 3 -p "$UNITY_PID" >/dev/null 2>&1 || true
    ;;
  full)
    /usr/sbin/taskpolicy -B -t 0 -l 0 -p "$UNITY_PID" >/dev/null 2>&1 || true
    ;;
esac
wait "$UNITY_PID"
RC=$?
trap - TERM INT
set -e

END_EPOCH=$(date +%s)
END_ISO=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
ELAPSED=$((END_EPOCH - START_EPOCH))

PKG_DIR=""
SRC_APP="$PROJECT_PATH/Build/OSX/Players/${APP_NAME}.app"
if [ "$RC" -eq 0 ] && [ "$SKIP_PACKAGE" -eq 0 ] && [ -d "$SRC_APP" ]; then
  PKG_ROOT="$PROJECT_PATH/Build/OSX/Packages"
  PKG_DIR="$PKG_ROOT/$PACKAGE_NAME"
  mkdir -p "$PKG_DIR"
  rm -rf "$PKG_DIR/${APP_NAME}.app"
  if ! cp -c -R "$SRC_APP" "$PKG_DIR/${APP_NAME}.app" 2>/dev/null; then
    cp -R "$SRC_APP" "$PKG_DIR/${APP_NAME}.app"
  fi
  # Dereference any symlinks inside StreamingAssets & ad-hoc re-sign so codesign --verify passes cleanly
  SA_DIR="$PKG_DIR/${APP_NAME}.app/Contents/Resources/Data/StreamingAssets"
  if [ -d "$SA_DIR" ]; then
    find "$SA_DIR" -type l 2>/dev/null | while IFS= read -r lnk; do
      tgt="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$lnk")"
      if [ -f "$tgt" ]; then
        rm -f "$lnk" && cp "$tgt" "$lnk"
      fi
    done
  fi
  xattr -cr "$PKG_DIR/${APP_NAME}.app" 2>/dev/null || true
  codesign --force --sign - "$PKG_DIR/${APP_NAME}.app" >/dev/null 2>&1 || true
  python3 - "$PKG_DIR" "$PACKAGE_NAME" "$CL_NUM" "$TRIGGER_STAMP" "$START_ISO" "$END_ISO" "$ELAPSED" "$TAG" "$PROFILE" "$CLEAN_BUILD_CACHE" "$APP_NAME" "$UNITY_LOG" "$SRC_APP" <<'PY'
import json, os, plistlib, sys
(
    pkg_dir, pkg_name, cl_num, stamp, start_iso, end_iso, elapsed_str,
    tag, profile, clean_cache, app_name, unity_log, src_app
) = sys.argv[1:]
app_path = os.path.join(pkg_dir, f"{app_name}.app")
plist_path = os.path.join(app_path, "Contents", "Info.plist")
bundle_id = ""
short_ver = ""
bundle_ver = ""
if os.path.isfile(plist_path):
    with open(plist_path, "rb") as f:
        pl = plistlib.load(f)
    bundle_id = str(pl.get("CFBundleIdentifier") or "")
    short_ver = str(pl.get("CFBundleShortVersionString") or "")
    bundle_ver = str(pl.get("CFBundleVersion") or "")
meta = {
    "package_name": pkg_name,
    "cl": int(cl_num) if cl_num.isdigit() else cl_num,
    "build_timestamp": stamp,
    "start_utc": start_iso,
    "end_utc": end_iso,
    "elapsed_sec": int(elapsed_str),
    "build_tag": tag,
    "profile": profile,
    "incremental": clean_cache != "true",
    "clean_build_cache": clean_cache == "true",
    "app_name": f"{app_name}.app",
    "app_path": app_path,
    "player_source_path": src_app,
    "bundle_id": bundle_id,
    "short_version": short_ver,
    "bundle_version": bundle_ver,
    "arch": "arm64",
    "unity_log": unity_log,
}
with open(os.path.join(pkg_dir, "build_metadata.json"), "w", encoding="utf-8") as f:
    json.dump(meta, f, ensure_ascii=False, indent=2)
with open(os.path.join(os.path.dirname(pkg_dir), "latest.txt"), "w", encoding="utf-8") as f:
    f.write(pkg_name + "\n")
PY
  echo "[$TAG] PACKAGED=$PKG_DIR" | tee -a "$WRAP_LOG"
fi

echo "[$TAG] END=$END_ISO EXIT_CODE=$RC ELAPSED_SEC=$ELAPSED" | tee -a "$WRAP_LOG"
exit "$RC"
