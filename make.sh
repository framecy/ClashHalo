#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD="$ROOT/build"
mkdir -p "$BUILD"

# Local ad-hoc packaging stays the default. Set TEAM_ID + SIGNING_IDENTITY to
# produce a Developer ID signed build with the strict Helper requirement; the
# distribution path (notarization + DMG) is Scripts/package.sh.
TEAM_ID="${TEAM_ID:-}"
SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
SIGN_ID="${SIGNING_IDENTITY:--}"
HELPER_PLIST="$ROOT/Helper-Info.plist"
if [ -n "$TEAM_ID" ]; then
    HELPER_PLIST="$BUILD/Helper-Info.plist"
    cat > "$HELPER_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.clashhalo.helper</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>ClashHaloHelper</string>
    <key>CFBundleVersion</key><string>$(plutil -extract CFBundleVersion raw "$ROOT/Helper-Info.plist" 2>/dev/null || echo 1.0.37)</string>
    <key>SMAuthorizedClients</key>
    <array>
        <string>anchor apple generic and identifier "com.clashhalo.app" and certificate leaf[subject.OU] = "$TEAM_ID"</string>
    </array>
</dict>
</plist>
EOF
fi

echo "[1/4] Building Helper Tool…"

# Auto-increment build number
BUILD_NUM=$(grep -oE 'CURRENT_PROJECT_VERSION = [0-9]+' "$ROOT/ClashHalo.xcodeproj/project.pbxproj" | head -1 | awk '{print $3}' | tr -d ';')
ORIG_BUILD_NUM="$BUILD_NUM" # rollback anchor if the pre-DMG verification fails
NEW_BUILD=$((BUILD_NUM + 1))
sed -i '' "s/CURRENT_PROJECT_VERSION = $BUILD_NUM;/CURRENT_PROJECT_VERSION = $NEW_BUILD;/g" "$ROOT/ClashHalo.xcodeproj/project.pbxproj"
echo "      Bumped build number: $BUILD_NUM -> $NEW_BUILD"

# Note: Embed Info.plist into the binary for proper identification.
# -target pins the Helper's minimum OS to the product deployment target
# (macOS 14.0): without it swiftc defaults to the BUILD machine's OS version
# (e.g. minos 27.3) and dyld refuses to load the Helper on macOS 14–26.
# -O matches the Release optimization of the App build.
swiftc \
    "$ROOT/Sources/Helper/main.swift" "$ROOT/Sources/XPC/ProxyManager.swift" "$ROOT/Sources/XPC/HelperProtocol.swift" \
    -target arm64-apple-macosx14.0 -O \
    -o "$BUILD/com.clashhalo.helper" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$HELPER_PLIST"
echo "      Helper compiled and Info.plist embedded."

echo "[2/4] Building GUI (xcodebuild Release, sign later)…"
# Clean build when MARKETING_VERSION changed: incremental builds reuse cached
# Info.plist and the bundled CFBundleShortVersionString goes stale.
# Toggle the line below if you need a fast incremental build for testing.
if ! xcodebuild -project "$ROOT/ClashHalo.xcodeproj" -scheme ClashHalo \
    -configuration Release -derivedDataPath "$BUILD/dd" \
    -destination 'platform=macOS,arch=arm64' \
    CODE_SIGNING_ALLOWED=NO build > "$BUILD/build.log" 2>&1; then
    echo "❌ xcodebuild failed — last 40 lines of $BUILD/build.log:"
    tail -40 "$BUILD/build.log"
    exit 1
fi
APP="$BUILD/dd/Build/Products/Release/ClashHalo.app"
[ -d "$APP" ] || { echo "GUI build not found"; exit 1; }

echo "[3/4] Bundling Helper Tool + Geodata…"
RES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS"

# Clean manually-bundled artifacts from any previous incremental build so stale
# files (a removed plist, a 0-byte geodata) never linger in the shipped bundle.
rm -rf "$APP/Contents/Library/LaunchDaemons"
rm -f "$RES/GeoSite.dat" "$RES/geoip.metadb" "$RES/ASN.mmdb"

cp "$BUILD/com.clashhalo.helper" "$APP/Contents/MacOS/com.clashhalo.helper"
# B7: the LaunchDaemon plist is generated at install time by XPCManager.installDaemon
# (single source of truth). Bundling a separate plist here was dead/misleading config.

chmod 755 "$APP/Contents/MacOS/com.clashhalo.helper"

# Bundle geodata only when it passes format validation (never ship a misnamed
# GeoIP.dat disguised as geoip.metadb — the kernel rejects it as "MMDB invalid"
# and force-downloads at launch, breaking offline first-run & import preflight).
is_maxmind_mmdb() {
    # Real MaxMind DB ends with a metadata block preceded by \xAB\xCD\xEF"MaxMind.com"
    [ -s "$1" ] || return 1
    [ "$(wc -c < "$1" | tr -d ' ')" -ge 50000 ] || return 1
    python3 - "$1" <<'PY'
import sys
p = sys.argv[1]
with open(p, 'rb') as f:
    f.seek(0, 2)
    size = f.tell()
    f.seek(max(0, size - 512 * 1024))
    tail = f.read()
marker = bytes([0xAB, 0xCD, 0xEF]) + b'MaxMind.com'
sys.exit(0 if tail.rfind(marker) != -1 else 1)
PY
}

GEO_CACHE_DIR="$BUILD/geodata-cache"
mkdir -p "$GEO_CACHE_DIR"
for f in GeoSite.dat ASN.mmdb; do
    for src in "$GEO_CACHE_DIR/$f" "$HOME/.config/mihomo/$f" "$HOME/Library/Application Support/ClashHalo/$f"; do
        if [ -s "$src" ] && [ "$(wc -c < "$src")" -gt 100000 ]; then
            cp "$src" "$RES/$f" && break
        fi
    done
done

# MMDB: look for a genuinely valid MaxMind DB locally first; otherwise download
# country.mmdb (actual MaxMind binary) and cache it for offline rebuilds.
MMDB_FOUND=""
for src in "$GEO_CACHE_DIR/geoip.metadb" "$HOME/Library/Application Support/ClashHalo/geoip.metadb" "$HOME/Library/Application Support/ClashHalo/Country.mmdb" "$HOME/.config/mihomo/geoip.metadb"; do
    if is_maxmind_mmdb "$src"; then MMDB_FOUND="$src"; break; fi
done
if [ -z "$MMDB_FOUND" ]; then
    echo "      Downloading verified MaxMind geoip.metadb…"
    TMP_MMDB="$GEO_CACHE_DIR/geoip.metadb.tmp"
    for URL in \
        "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb" \
        "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb"; do
        if curl -fsSL --connect-timeout 10 --max-time 60 "$URL" -o "$TMP_MMDB" 2>/dev/null && is_maxmind_mmdb "$TMP_MMDB"; then
            mv "$TMP_MMDB" "$GEO_CACHE_DIR/geoip.metadb"
            MMDB_FOUND="$GEO_CACHE_DIR/geoip.metadb"
            echo "      Verified MaxMind geoip.metadb ✓ ($(du -h "$MMDB_FOUND" | cut -f1))"
            break
        fi
    done
    rm -f "$TMP_MMDB"
fi
if [ -n "$MMDB_FOUND" ]; then
    cp "$MMDB_FOUND" "$RES/geoip.metadb"
    # Also stage under Country.mmdb alias so profiles whose geox-url.mmdb ends in
    # country.mmdb find a local copy immediately on first offline launch.
    cp "$MMDB_FOUND" "$RES/Country.mmdb"
    echo "      Bundled verified MaxMind geoip.metadb (+ Country.mmdb alias) ✓"
else
    echo "      WARN: no verified MMDB available — kernel will download geoip on first online run" >&2
fi

echo "      Bundling local dashboards (Zashboard)…"
mkdir -p "$RES/Panels"
rm -rf "$RES/zashboard" # Remove old wrong path if exists
cp -R "$ROOT/Resources/Panels/zashboard/dist" "$RES/Panels/zashboard"

# Bundle a default mihomo kernel so the app works out of the box.
#
# The version is PINNED below and the trimmed binary lives IN THE REPOSITORY at
# Resources/Kernel/mihomo — that file is the source of truth, so every build of
# the same commit ships the exact same kernel without any network access.
# make.sh copies it into Contents/MacOS/mihomo; build-debug.sh does the same
# for Debug builds. Previously the kernel was fetched from GitHub at build time
# (or reused from an arbitrary local ~/Library copy), so two builds of one
# commit could ship different binaries and nothing in the repo recorded the
# intended one.
#
# To bump: replace Resources/Kernel/mihomo with the new arm64 binary, then
# update MIHOMO_VERSION and MIHOMO_SHA256 together. Get the digest from the
# release asset's `digest` field (or the published .sha256 file):
#   curl -fsSL https://api.github.com/repos/MetaCubeX/mihomo/releases/latest \
#     | grep -A3 'darwin-arm64-v.*\.gz"' | grep digest
# The checksum is verified on the download fallback path; a mismatch aborts
# the build rather than shipping a corrupted or substituted kernel.
MIHOMO_VERSION="v1.19.36"
MIHOMO_SHA256="49ef7ee8877093f645c1c3b233af7846411591fca2c02c95e9626ae558536acb"
MIHOMO_DST="$APP/Contents/MacOS/mihomo"
MIHOMO_REPO="$ROOT/Resources/Kernel/mihomo"

# Fallback URL, used only when the in-repo binary is missing or stale.
MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/$MIHOMO_VERSION/mihomo-darwin-arm64-$MIHOMO_VERSION.gz"

local_kernel_matches() {
    [ -s "$1" ] || return 1
    [ "$("$1" -v 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)" = "$MIHOMO_VERSION" ]
}

MIHOMO_SRC=""
# 1) In-repo kernel is the source of truth — no network needed.
if local_kernel_matches "$MIHOMO_REPO"; then
    MIHOMO_SRC="$MIHOMO_REPO"
    echo "      Using in-repo mihomo $MIHOMO_VERSION: $MIHOMO_REPO"
fi
# 2) Exact-version local copy (fallback when the repo binary is missing/stale).
if [ -z "$MIHOMO_SRC" ]; then
    for src in "$HOME/Library/Application Support/ClashHalo/bin/mihomo" \
               "$HOME/Library/Application Support/ClashHalo/kernels/$MIHOMO_VERSION/mihomo" \
               "$HOME/.config/mihomo/mihomo"; do
        if local_kernel_matches "$src"; then MIHOMO_SRC="$src"; break; fi
    done
    if [ -n "$MIHOMO_SRC" ]; then
        echo "      Reusing local mihomo $MIHOMO_VERSION: $MIHOMO_SRC"
    fi
fi

if [ -n "$MIHOMO_SRC" ]; then
    cp "$MIHOMO_SRC" "$MIHOMO_DST"
else
    echo "      Downloading pinned mihomo $MIHOMO_VERSION (darwin-arm64)…"
    TMPGZ="$(mktemp -t mihomo)"
    # EXIT (not RETURN): a RETURN trap never fires in the main script body,
    # so the temp file leaked on every early exit. EXIT covers all paths.
    trap 'rm -f "$TMPGZ"' EXIT
    if curl -fsSL "$MIHOMO_URL" -o "$TMPGZ"; then
        ACTUAL=$(shasum -a 256 "$TMPGZ" | awk '{print $1}')
        if [ "$ACTUAL" != "$MIHOMO_SHA256" ]; then
            echo "      ERROR: mihomo $MIHOMO_VERSION checksum mismatch"
            echo "        expected $MIHOMO_SHA256"
            echo "        actual   $ACTUAL"
            rm -f "$TMPGZ"
            exit 1
        fi
        echo "      Checksum verified ✓"
        gunzip -c "$TMPGZ" > "$MIHOMO_DST"
    else
        echo "      WARN: mihomo download FAILED ($MIHOMO_URL)"
    fi
    rm -f "$TMPGZ"
fi

if [ -s "$MIHOMO_DST" ]; then
    chmod 755 "$MIHOMO_DST"
    # Fail loudly if we somehow bundled the wrong kernel — a silent version
    # drift is exactly the bug this pinning exists to prevent.
    BUNDLED_VER="$("$MIHOMO_DST" -v 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
    if [ "$BUNDLED_VER" != "$MIHOMO_VERSION" ]; then
        echo "      ERROR: bundled kernel is $BUNDLED_VER, expected $MIHOMO_VERSION"
        exit 1
    fi
    echo "      mihomo kernel bundled ✓ ($MIHOMO_VERSION)"
else
    echo "      ============================================================"
    echo "      ⚠️  WARN: mihomo 内核未内置！App 将在首次启动时自动下载。"
    echo "      ⚠️  WARN: no mihomo bundled — app will download on first run."
    echo "      ============================================================"
fi

echo "[4/4] Ad-hoc signing + DMG…"
xattr -cr "$APP"
# Sign helper tool
if [ "$SIGN_ID" = "-" ]; then
    codesign --force --sign - "$APP/Contents/MacOS/com.clashhalo.helper"
else
    codesign --force --verify --verbose --options runtime --sign "$SIGN_ID" \
        "$APP/Contents/MacOS/com.clashhalo.helper"
fi
# Sign mihomo WITHOUT --options runtime: hardened runtime blocks AF_SYSTEM sockets
# (utun device creation) that mihomo needs for TUN mode even when running as root.
# Pre-signing before the bundle step prevents --deep from overriding this.
if [ -f "$APP/Contents/MacOS/mihomo" ]; then
    codesign --force --sign "$SIGN_ID" "$APP/Contents/MacOS/mihomo"
    # Hash MUST be taken AFTER signing: codesign writes LC_CODE_SIGNATURE into
    # the Mach-O, changing its bytes. Hashing before codesign made every
    # ad-hoc Release DMG fail Helper verification ("Root 模式启动失败").
    KERNEL_HASH=$(shasum -a 256 "$MIHOMO_DST" | awk '{print $1}')
    printf '[{"sha256":"%s","version":"%s","source":"bundled"}]\n' \
        "$KERNEL_HASH" "$MIHOMO_VERSION" > "$RES/kernel-manifest.json"
    echo "      Kernel manifest written AFTER codesign ($KERNEL_HASH)"
fi
# Sign the app bundle WITHOUT --deep (--deep would re-sign mihomo with runtime,
# breaking TUN). Pre-signed nested binaries are preserved in the bundle seal.
# --entitlements is required here: CODE_SIGNING_ALLOWED=NO above means the
# pbxproj's CODE_SIGN_ENTITLEMENTS never lands in the product, and hardened
# runtime without disable-library-validation/allow-unsigned-executable-memory
# diverges from the Debug build (build-debug.sh).
codesign --force --options runtime --entitlements "$ROOT/ClashHalo.entitlements" --sign "$SIGN_ID" "$APP"
# Assemble DMG staging: the app + an /Applications shortcut + a usage guide,
# so users can drag-install and read how to bypass Gatekeeper (ad-hoc signed).
STAGE="$BUILD/dmg"
rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/ClashHalo.app"
ln -s /Applications "$STAGE/Applications"

# One-click install + quarantine remover. Double-clicking a plain shell
# script from Finder does NOT trigger Gatekeeper's "unidentified developer"
# block (that check only applies to signed Mach-O binaries/.app bundles) —
# so this runs with no prompt, unlike opening ClashHalo.app itself first.
#
# Must COPY to /Applications rather than xattr-ing the app in place: a UDZO
# DMG mounts read-only, so `xattr -d` on "./ClashHalo.app" while still on the
# mounted volume fails outright ([Errno 30] Read-only file system) — this
# was the actual bug in the first version of this script, not a Gatekeeper
# issue. Copying first also means the user doesn't need a separate manual
# drag-to-Applications step afterward.
#
# Stripping quarantine before first launch matters beyond just letting the
# app open: XPCManager.installDaemon writes the Helper's LaunchDaemon plist
# at install time from the running app process — if that process is still
# under quarantine, the freshly-written plist can inherit the flag, and
# launchd refuses to spawn a service whose plist is quarantined (independent
# of the app's own Gatekeeper check). Running this first avoids that failure
# mode entirely instead of relying on the code-side mitigation alone.
cat > "$STAGE/0-重要！请先双击我.command" <<'PRECHECK'
#!/bin/bash
cd "$(dirname "$0")"
SRC="./ClashHalo.app"
DST="/Applications/ClashHalo.app"

echo "======================================"
echo " ClashHalo 首次安装准备"
echo "======================================"
echo ""
echo "本脚本会把 ClashHalo 装进「应用程序」并解除下载隔离标记，这一步不需要输入密码。"
echo ""

if [ ! -d "$SRC" ]; then
    echo "❌ 没有在同一目录下找到 ClashHalo.app"
    echo "   请确认这个文件和 ClashHalo.app 还在同一个文件夹里再运行。"
    echo ""
    read -n 1 -s -r -p "按任意键关闭窗口..."
    echo ""
    exit 1
fi

if pgrep -x ClashHalo >/dev/null 2>&1; then
    echo "⚠️ ClashHalo 正在运行。请先完全退出（⌘Q），再重新双击本脚本。"
    echo ""
    read -n 1 -s -r -p "按任意键关闭窗口..."
    echo ""
    exit 1
fi

echo "正在安装到「应用程序」文件夹…"
rm -rf "$DST" 2>/dev/null
# rm -rf 失败（权限/占用）时 DST 仍在：继续 cp 会把 App 拷进旧 App 里形成
# /Applications/ClashHalo.app/ClashHalo.app 嵌套且 cp 返回 0 → 假成功。
if [ -e "$DST" ]; then
    echo "❌ 旧版本未能删除：$DST 仍然存在。"
    echo "   请手动删除「应用程序」里的 ClashHalo 后重新运行本脚本。"
    echo ""
    read -n 1 -s -r -p "按任意键关闭窗口..."
    echo ""
    exit 1
fi
if ! cp -R "$SRC" "$DST" 2>/dev/null; then
    echo ""
    echo "⚠️ 复制到「应用程序」失败（可能没有写入权限）。"
    echo "   请手动把 ClashHalo 拖入「应用程序」文件夹，再执行："
    echo "   xattr -dr com.apple.quarantine /Applications/ClashHalo.app"
    echo ""
    read -n 1 -s -r -p "按任意键关闭窗口..."
    echo ""
    exit 1
fi

if [ ! -f "$DST/Contents/MacOS/ClashHalo" ]; then
    echo "❌ 安装不完整：$DST 里找不到主程序 ClashHalo。"
    echo "   请手动把 ClashHalo.app 拖入「应用程序」后重试。"
    echo ""
    read -n 1 -s -r -p "按任意键关闭窗口..."
    echo ""
    exit 1
fi

echo "正在解除下载隔离标记…"
if xattr -dr com.apple.quarantine "$DST"; then
    echo ""
    echo "✅ 完成！ClashHalo 已装进「应用程序」文件夹，并已解除下载隔离标记。"
    echo "   现在可以直接从「启动台」或「应用程序」打开。"
    echo ""
    echo "提示：首次开启「TUN 模式」时会弹出管理员授权，用于安装后台特权服务，属于正常流程。"
else
    echo ""
    echo "⚠️ 解除隔离标记失败。请在「终端」里手动执行："
    echo "   xattr -dr com.apple.quarantine /Applications/ClashHalo.app"
    echo "   若仍被拦截，再参考「使用说明.txt」里的备用方法。"
fi

echo ""
read -n 1 -s -r -p "按任意键关闭窗口..."
echo ""
PRECHECK
chmod +x "$STAGE/0-重要！请先双击我.command"

cat > "$STAGE/使用说明.txt" <<'GUIDE'
ClashHalo 使用说明
====================================

【重要！第一步，唯一需要做的事】
直接双击「0-重要！请先双击我.command」——它会自动把 ClashHalo 装进
「应用程序」文件夹并解除下载隔离标记，跑完就可以从「应用程序」或
「启动台」直接打开了。这一步不需要手动拖拽，也不需要输入密码；
之后首次开启「TUN 模式」时系统会另外弹出管理员授权，用于安装后台
特权服务，那是正常流程（见下方「基本使用」第 4 条）。

【关于签名（重要）】
本应用为本地构建版本，使用 ad-hoc 临时签名（无 Apple 开发者证书）。
不先执行上面那一步的话，首次打开 App 时 macOS Gatekeeper 会提示“无法打开，
因为无法验证开发者”，装 TUN 所需的后台服务也可能安装失败——这是未经
官方认证的预期行为，下方是手动处理的备用方法。

【如果没有双击运行第一步，首次打开被拦截时的备用方法】
方法零：手动把 ClashHalo 拖入「应用程序」(Applications) 文件夹。
方法一（推荐）：在「应用程序」中右键点击 ClashHalo → 选择「打开」→
            在弹窗中再次点击「打开」。仅首次需要。
方法二：若提示被拦截，打开「系统设置 → 隐私与安全性」，在底部找到
       被拦截提示，点击「仍要打开」。
方法三（终端，效果等同第一步的脚本）：
       xattr -dr com.apple.quarantine /Applications/ClashHalo.app

GUIDE
# 【内核】段落按实际是否内置了内核生成：下载失败时不能继续承诺「开箱即用」。
if [ -s "$MIHOMO_DST" ]; then
    cat >> "$STAGE/使用说明.txt" <<'GUIDE'
【内核】
本应用已内置官方 mihomo (Clash.Meta) 内核，开箱即用，无需额外配置。
如需更新或切换版本，在「网络 → 内核」下载并启用，
亦可随时切回内置内核。

GUIDE
else
    cat >> "$STAGE/使用说明.txt" <<'GUIDE'
【内核】
本应用未内置 mihomo (Clash.Meta) 内核：首次启动会自动下载内核，
需要能访问 GitHub 的网络环境；下载完成后即可正常使用。
也可在「网络 → 内核」手动下载并启用。

GUIDE
fi
cat >> "$STAGE/使用说明.txt" <<'GUIDE'
【基本使用】
1. 打开应用后会自动启动内核并连接（控制端口绑定回环 127.0.0.1）。
2. 在「配置编辑 / 订阅」导入你的 YAML 配置或订阅链接。
3. 「系统代理」开关：一键设置 / 清除 macOS 系统代理。
4. 「TUN 模式」开关：首次开启会弹出管理员授权以安装特权服务(Helper)，
   随后内核以 root 重启并接管全局流量（创建 utun 虚拟网卡）。
5. 「实时日志」默认仅显示 WARN/ERROR；调试时可在页面切到 INFO/DEBUG。

【系统要求】
macOS 14.0+ ，Apple Silicon (arm64)。

【卸载】
 · 删除 /Applications/ClashHalo.app
 · 删除数据目录 ~/Library/Application Support/ClashHalo
 · 若安装过 TUN 特权服务，在终端执行：
   sudo launchctl bootout system /Library/LaunchDaemons/com.clashhalo.helper.plist
   sudo rm -f /Library/LaunchDaemons/com.clashhalo.helper.plist \
              /Library/PrivilegedHelperTools/com.clashhalo.helper
GUIDE

VERSION=$(grep -oE 'MARKETING_VERSION = [0-9.]+' "$ROOT/ClashHalo.xcodeproj/project.pbxproj" | head -1 | awk '{print $3}')
BUILD_NUM=$(grep -oE 'CURRENT_PROJECT_VERSION = [0-9]+' "$ROOT/ClashHalo.xcodeproj/project.pbxproj" | head -1 | awk '{print $3}')
DMG_NAME="ClashHalo_v${VERSION}_build_${BUILD_NUM}_mac"
DMG="$BUILD/${DMG_NAME}.dmg"

# --- Pre-DMG verification (fail-fast BEFORE hdiutil / Desktop copy) ---
# A mismatched build must never reach the Desktop as a usable-looking DMG.
# On failure, roll back the auto-incremented CURRENT_PROJECT_VERSION so a
# failed packaging attempt does not pollute the build-number baseline.
BUNDLED_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist" 2>/dev/null || echo "?")
BUNDLED_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist" 2>/dev/null || echo "?")
if [ "$BUNDLED_VER" != "$VERSION" ] || [ "$BUNDLED_BUILD" != "$NEW_BUILD" ]; then
    echo ""
    echo "❌ VERSION MISMATCH! pbxproj=$VERSION ($NEW_BUILD) but Info.plist=$BUNDLED_VER ($BUNDLED_BUILD)"
    echo "   Stale incremental build — run with clean: rm -rf \"$BUILD/dd\" && bash make.sh"
    sed -i '' "s/CURRENT_PROJECT_VERSION = $NEW_BUILD;/CURRENT_PROJECT_VERSION = $ORIG_BUILD_NUM;/g" "$ROOT/ClashHalo.xcodeproj/project.pbxproj"
    echo "   Rolled back CURRENT_PROJECT_VERSION: $NEW_BUILD -> $ORIG_BUILD_NUM"
    exit 1
fi
# Kernel trust-manifest gate: the Helper refuses root start when SHA-256 of the
# signed binary on disk is absent from kernel-manifest.json. Never ship a DMG
# whose manifest and signed kernel disagree.
if [ -f "$MIHOMO_DST" ] && [ -f "$RES/kernel-manifest.json" ]; then
    ACTUAL_KERNEL_HASH=$(shasum -a 256 "$MIHOMO_DST" | awk '{print $1}')
    if ! grep -q "$ACTUAL_KERNEL_HASH" "$RES/kernel-manifest.json"; then
        echo ""
        echo "❌ KERNEL MANIFEST MISMATCH! $ACTUAL_KERNEL_HASH not in kernel-manifest.json"
        echo "   manifest=$(cat "$RES/kernel-manifest.json")"
        sed -i '' "s/CURRENT_PROJECT_VERSION = $NEW_BUILD;/CURRENT_PROJECT_VERSION = $ORIG_BUILD_NUM;/g" "$ROOT/ClashHalo.xcodeproj/project.pbxproj"
        echo "   Rolled back CURRENT_PROJECT_VERSION: $NEW_BUILD -> $ORIG_BUILD_NUM"
        exit 1
    fi
    echo "      Kernel manifest matches signed mihomo ✓"
fi
# Bundled MMDB format gate: if geoip.metadb is bundled, it MUST be a real MaxMind
# database (never a GeoIP.dat with a .metadb name). Prevents offline first-launch
# failures where the kernel rejects the bundled file as "MMDB invalid".
if [ -f "$APP/Contents/Resources/geoip.metadb" ]; then
    if ! is_maxmind_mmdb "$APP/Contents/Resources/geoip.metadb"; then
        echo ""
        echo "❌ BUNDLED MMDB INVALID! Contents/Resources/geoip.metadb lacks MaxMind metadata marker"
        sed -i '' "s/CURRENT_PROJECT_VERSION = $NEW_BUILD;/CURRENT_PROJECT_VERSION = $ORIG_BUILD_NUM;/g" "$ROOT/ClashHalo.xcodeproj/project.pbxproj"
        echo "   Rolled back CURRENT_PROJECT_VERSION: $NEW_BUILD -> $ORIG_BUILD_NUM"
        exit 1
    fi
    echo "      Bundled geoip.metadb MaxMind format verified ✓"
fi
# Helper minos gate: the Helper is compiled by bare swiftc outside Xcode, so
# the pbxproj deployment target does not apply to it. minos > 14.0 means dyld
# refuses to load it on macOS 14–26 (the product's supported range) — the
# build machine itself (newer OS) can never surface this at runtime.
HELPER_MINOS=$(otool -l "$APP/Contents/MacOS/com.clashhalo.helper" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')
if [ -z "$HELPER_MINOS" ] || ! awk -v v="$HELPER_MINOS" 'BEGIN{split(v,a,"."); ok=(a[1]+0<14)||(a[1]+0==14&&a[2]+0<=0); exit ok?0:1}'; then
    echo ""
    echo "❌ HELPER MINOS: com.clashhalo.helper minos='${HELPER_MINOS:-unreadable}' — must be <= 14.0"
    echo "   Check the swiftc -target arm64-apple-macosx14.0 flag in make.sh."
    sed -i '' "s/CURRENT_PROJECT_VERSION = $NEW_BUILD;/CURRENT_PROJECT_VERSION = $ORIG_BUILD_NUM;/g" "$ROOT/ClashHalo.xcodeproj/project.pbxproj"
    echo "   Rolled back CURRENT_PROJECT_VERSION: $NEW_BUILD -> $ORIG_BUILD_NUM"
    exit 1
fi

rm -f "$DMG"
hdiutil create -volname "ClashHalo v${VERSION}" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
# Deliver a copy to the Desktop for convenience.
cp -f "$DMG" "$HOME/Desktop/${DMG_NAME}.dmg"
echo ""
echo "=== Done ==="
echo "App: $APP"
echo "DMG: $DMG  ($(du -h "$DMG" | cut -f1))"
if [ -s "$APP/Contents/MacOS/mihomo" ]; then
    echo "Kernel: bundled mihomo ✓ ($(du -h "$APP/Contents/MacOS/mihomo" | cut -f1))"
else
    echo "Kernel: NONE bundled — app will download on first run"
fi
echo "Version: $BUNDLED_VER ($BUNDLED_BUILD) ✓  Helper minos: $HELPER_MINOS ✓"
