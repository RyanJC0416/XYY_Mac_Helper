#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP="XYY_Mac_Helper.app"
NAME="XYY_Mac_Helper"
BUNDLE_ID="local.tools.xyy-mac-helper"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

echo "Generating icons…"
ICON_TMP="$(mktemp -d /tmp/gsg-icons.XXXXXX)"
swift tools/generate_icons.swift "$ICON_TMP" >/dev/null
iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" "$ICON_TMP/AppIcon.iconset"
rm -rf "$ICON_TMP"

echo "Compiling…"
SWIFT_SOURCES=()
while IFS= read -r -d '' f; do
  SWIFT_SOURCES+=("$f")
done < <(find Sources -name '*.swift' -print0)

swiftc -O -target arm64-apple-macos15 -parse-as-library \
  -Xfrontend -disable-sandbox \
  -framework SwiftUI -framework AppKit -framework Foundation -framework UserNotifications \
  -o "$APP/Contents/MacOS/$NAME" "${SWIFT_SOURCES[@]}"

echo "Building xyy-pinfo…"
clang -O2 -mmacosx-version-min=15.0 -o "$APP/Contents/Resources/xyy-pinfo" tools/pinfo/pinfo.c

echo "Copying Resources…"
cp Resources/watchdog.sh.tmpl "$APP/Contents/Resources/"
cp kill-unity.sh "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/kill-unity.sh"
if [ -f "Resources/p4_helper.py" ]; then
  cp Resources/p4_helper.py "$APP/Contents/Resources/"
fi
if [ -f "Resources/agent_event_log.py" ]; then
  cp Resources/agent_event_log.py "$APP/Contents/Resources/"
fi

# Bundle standalone arm64 p4 CLI inside App so colleagues need zero external p4 install
P4_SRC=""
for cand in "Resources/bin/p4" "/usr/local/bin/p4" "/opt/homebrew/bin/p4" "$(command -v p4 2>/dev/null || true)"; do
  if [ -n "$cand" ] && [ -x "$cand" ] && file "$cand" 2>/dev/null | grep -q "arm64"; then
    P4_SRC="$cand"
    break
  fi
done
if [ -n "$P4_SRC" ]; then
  echo "Bundling arm64 p4 from ${P4_SRC}…"
  mkdir -p "$APP/Contents/Resources/bin"
  cp "$P4_SRC" "$APP/Contents/Resources/bin/p4"
  chmod +x "$APP/Contents/Resources/bin/p4"
else
  echo "WARN: no arm64 p4 binary found to bundle (will fall back to system p4 at runtime)" >&2
fi

# Copy Unity injection templates (runtime GPU safe — flat templates/)
if [ -d "Resources/patches" ]; then
  mkdir -p "$APP/Contents/Resources/patches"
  cp -R Resources/patches/* "$APP/Contents/Resources/patches/"
fi

if [ -d "Resources/templates" ]; then
  mkdir -p "$APP/Contents/Resources/templates"
  cp -R Resources/templates/* "$APP/Contents/Resources/templates/"
fi

if [ -d "Resources/exporter" ]; then
  mkdir -p "$APP/Contents/Resources/exporter"
  cp -R Resources/exporter/* "$APP/Contents/Resources/exporter/"
fi

if [ -d "Resources/submit" ]; then
  mkdir -p "$APP/Contents/Resources/submit"
  cp -R Resources/submit/* "$APP/Contents/Resources/submit/"
fi

if [ -d "Resources/psp" ]; then
  mkdir -p "$APP/Contents/Resources/psp"
  cp -R Resources/psp/* "$APP/Contents/Resources/psp/"
fi

if [ -d "Resources/launcher" ]; then
  mkdir -p "$APP/Contents/Resources/launcher"
  cp -R Resources/launcher/* "$APP/Contents/Resources/launcher/"
fi

if [ -d "Resources/unity_mcp/server_src" ]; then
  DOTNET_BIN=""
  for cand in "$HOME/.local/bin/dotnet" "/usr/local/share/dotnet/dotnet" "/opt/homebrew/bin/dotnet" "$(command -v dotnet 2>/dev/null || true)"; do
    if [ -n "$cand" ] && [ -x "$cand" ]; then
      DOTNET_BIN="$cand"
      break
    fi
  done
  if [ -n "$DOTNET_BIN" ]; then
    echo "Building AI-enhanced McpServer.dll…"
    "$DOTNET_BIN" build "Resources/unity_mcp/server_src/McpServer.csproj" -c Release -o "Resources/unity_mcp/server" --nologo -v minimal
  else
    echo "WARN: dotnet not found; using prebuilt Resources/unity_mcp/server/McpServer.dll if present" >&2
  fi
fi

if [ -d "Resources/unity_mcp" ]; then
  mkdir -p "$APP/Contents/Resources/unity_mcp"
  cp "Resources/unity_mcp/xyy_unity_mcp.py" "$APP/Contents/Resources/unity_mcp/"
  if [ -d "Resources/unity_mcp/server" ]; then
    mkdir -p "$APP/Contents/Resources/unity_mcp/server"
    cp "Resources/unity_mcp/server/McpServer.dll" \
       "Resources/unity_mcp/server/McpServer.deps.json" \
       "Resources/unity_mcp/server/McpServer.runtimeconfig.json" \
       "$APP/Contents/Resources/unity_mcp/server/"
  fi
fi

if [ -d "Resources/bincmd" ]; then
  mkdir -p "$APP/Contents/Resources/bincmd"
  cp -R Resources/bincmd/* "$APP/Contents/Resources/bincmd/"
fi

echo "Writing Info.plist…"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleDisplayName</key><string>XYY_Mac_Helper</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>2.18.17</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key><true/>
    </dict>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSRemovableVolumesUsageDescription</key><string>GpuSafeGuard 在扫描 Unity 项目和快照目录时可能遍历到挂载卷,需要授权读取以正常清理快照。</string>
    <key>NSDesktopFolderUsageDescription</key><string>GpuSafeGuard 可能需要读取桌面上的 Unity 项目文件。</string>
    <key>NSDocumentsFolderUsageDescription</key><string>GpuSafeGuard 可能需要读取文档目录中的 Unity 项目文件。</string>
    <key>NSDownloadsFolderUsageDescription</key><string>GpuSafeGuard 可能需要读取下载目录中的更新包。</string>
    <key>NSLocalNetworkUsageDescription</key><string>XYY_Mac_Helper 的 QA 御令台、PSP 服务器版本与打包版内网分发需要访问及提供局域网共享服务。</string>
</dict>
</plist>
EOF

echo "Writing entitlements…"
cat > "$APP/Contents/Resources/entitlements.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.files.user-selected.read-write</key><true/>
    <key>com.apple.security.files.bookmarks.app-scope</key><true/>
    <key>com.apple.security.network.client</key><true/>
    <key>com.apple.security.network.server</key><true/>
</dict>
</plist>
EOF

echo "Signing in clean staging dir…"
# iCloud Drive attaches FinderInfo/provenance xattrs that make codesign fail with
# "resource fork, Finder information, or similar detritus not allowed", leaving
# the app linker-signed with unbound Info.plist (breaking macOS Local Network privacy).
STAGE_DIR="$(mktemp -d /tmp/xyy-codesign.XXXXXX)"
STAGE_APP="$STAGE_DIR/$APP"
ditto --norsrc "$APP" "$STAGE_APP"
xattr -cr "$STAGE_APP"
if [ -f "$STAGE_APP/Contents/Resources/xyy-pinfo" ]; then
  codesign --force --sign - "$STAGE_APP/Contents/Resources/xyy-pinfo"
fi
if [ -f "$STAGE_APP/Contents/Resources/bin/p4" ]; then
  codesign --force --sign - "$STAGE_APP/Contents/Resources/bin/p4"
fi
codesign --force --sign - \
  --identifier "$BUNDLE_ID" \
  --entitlements "$STAGE_APP/Contents/Resources/entitlements.plist" \
  "$STAGE_APP"
codesign --verify --strict "$STAGE_APP"
rm -rf "$APP"
ditto --norsrc "$STAGE_APP" "$APP"
xattr -cr "$APP" 2>/dev/null || true
rm -rf "$STAGE_DIR"

echo "Built: $APP ($(du -sh "$APP" | cut -f1))"
