#!/bin/sh
# Đóng gói .pkg cài đặt Mướp Agents cho macOS thành HAI thành phần có thể chọn:
#   - Máy chủ  (vn.muop.agents.server): "Muop Agents Server.app" (máy chủ + helper menu bar), LaunchAgent,
#     gói phụ thuộc (install-deps.command) và bản web (/Library/Application Support/MuopAgent/web, cổng 8788).
#   - Ứng dụng (vn.muop.agents.ui): "Mướp Agents.app" (giao diện macOS).
# Trình cài (distribution.xml.in) bắt buộc chọn ít nhất một; thành phần đã cài nhưng bỏ chọn sẽ bị gỡ.
# Máy chủ nằm trong app bundle riêng (bundle id vn.muop.agent-server) để macOS hiện đúng mục trong
# Privacy & Security → Screen Recording. Chạy trên máy Mac (sau khi đã build app và máy chủ). Dùng:
#   sh packaging/macos/build-pkg.sh <app.app> <muop-agent-server> <muop-agent-tray> <version> <out.pkg> <web-dir> <muop-agent-capture>
# web-dir (tuỳ chọn): thư mục build/web của Flutter; thuộc thành phần máy chủ.
# muop-agent-capture: helper quay riêng một cửa sổ (ScreenCaptureKit, macos/capture); nằm cạnh máy chủ
# trong bundle nên dùng chung quyền Ghi màn hình của vn.muop.agent-server. Truyền "" để bỏ qua web-dir.
set -eu

if [ "$#" -ne 7 ]; then
  echo "Cách dùng: $0 <app.app> <muop-agent-server> <muop-agent-tray> <version> <out.pkg> <web-dir> <muop-agent-capture>" >&2
  exit 2
fi
APP="$1"
SERVER="$2"
TRAY="$3"
VERSION="$4"
OUT="$5"
WEB="$6"
CAPTURE="$7"
HERE=$(cd "$(dirname "$0")" && pwd)
SERVER_BUNDLE_NAME="Muop Agents Server.app"
# Tên file app hiển thị trong Finder/Applications là tên bundle (không phải CFBundleDisplayName)
APP_BUNDLE_NAME="Mướp Agents.app"
WEB_DEST="Library/Application Support/MuopAgent/web"

if [ ! -x "$CAPTURE" ]; then
  echo "Thiếu helper quay cửa sổ: $CAPTURE" >&2
  exit 2
fi
if [ -n "$WEB" ] && [ ! -f "$WEB/index.html" ]; then
  echo "Thiếu bản web: $WEB/index.html" >&2
  exit 2
fi

SERVER_ROOT=$(mktemp -d /tmp/muop-pkg-server.XXXXXX)
UI_ROOT=$(mktemp -d /tmp/muop-pkg-ui.XXXXXX)
WORK=$(mktemp -d /tmp/muop-pkg-work.XXXXXX)
trap 'rm -rf "$SERVER_ROOT" "$UI_ROOT" "$WORK"' EXIT

# ---------------------------------------------------------------------------
# Thành phần MÁY CHỦ
# ---------------------------------------------------------------------------
BUNDLE="$SERVER_ROOT/Applications/$SERVER_BUNDLE_NAME"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources" "$SERVER_ROOT/Library/LaunchAgents"

# Máy chủ + helper menu bar nằm cùng thư mục MacOS của bundle server (helper được tìm theo current_exe)
cp "$SERVER" "$BUNDLE/Contents/MacOS/muop-agent-server"
cp "$TRAY" "$BUNDLE/Contents/MacOS/muop-agent-tray"
chmod 755 "$BUNDLE/Contents/MacOS/muop-agent-server" "$BUNDLE/Contents/MacOS/muop-agent-tray"
cp "$CAPTURE" "$BUNDLE/Contents/MacOS/muop-agent-capture"
chmod 755 "$BUNDLE/Contents/MacOS/muop-agent-capture"
# Icon cho bundle máy chủ (mục Screen Recording). Lấy từ app Flutter đã build, nên cần APP tồn tại.
cp "$APP/Contents/Resources/AppIcon.icns" "$BUNDLE/Contents/Resources/AppIcon.icns"
# Logo cho biểu tượng menu bar (helper muop-agent-tray đọc ../Resources/tray-icon.png)
cp "$HERE/tray-icon.png" "$BUNDLE/Contents/Resources/tray-icon.png"
cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>vn.muop.agent-server</string>
  <key>CFBundleName</key><string>Mướp Agents Server</string>
  <key>CFBundleDisplayName</key><string>Mướp Agents Server</string>
  <key>CFBundleExecutable</key><string>muop-agent-server</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Mướp Agents Server cần điều khiển System Events để agent thao tác giao diện máy này.</string>
</dict>
</plist>
PLIST
# Ký ad-hoc: helper ký trước, bundle ký sau (TCC nhận diện theo bundle id)
# Chữ ký: chứng chỉ cố định (MUOP_SIGN_ID, nạp từ máy Linux qua `make mac-import-signing`) để macOS giữ quyền
# TCC qua các lần build. Không có thì ký ad-hoc (quyền sẽ phải cấp lại mỗi bản).
SIGN_ID="${MUOP_SIGN_ID:--}"
codesign --force --sign "$SIGN_ID" "$BUNDLE/Contents/MacOS/muop-agent-tray"
codesign --force --sign "$SIGN_ID" --identifier vn.muop.agent-server.capture "$BUNDLE/Contents/MacOS/muop-agent-capture"
codesign --force --sign "$SIGN_ID" --identifier vn.muop.agent-server "$BUNDLE/Contents/MacOS/muop-agent-server"
codesign --force --sign "$SIGN_ID" "$BUNDLE"

# Bản web nằm NGOÀI bundle đã ký (không sửa bundle sau khi ký). Máy chủ phục vụ ở cổng 8788 qua MUOP_WEB_DIR (LaunchAgent).
if [ -n "$WEB" ]; then
  mkdir -p "$SERVER_ROOT/$WEB_DEST"
  cp -R "$WEB/." "$SERVER_ROOT/$WEB_DEST/"
fi

cp "$HERE/vn.muop.agent-server.plist" "$SERVER_ROOT/Library/LaunchAgents/vn.muop.agent-server.plist"
chmod 644 "$SERVER_ROOT/Library/LaunchAgents/vn.muop.agent-server.plist"

# Script cài gói phụ thuộc (Homebrew, ffmpeg, FUSE-T), postinstall của máy chủ mở nó trong Terminal khi còn thiếu
mkdir -p "$SERVER_ROOT/Library/Application Support/MuopAgent"
cp "$HERE/install-deps.command" "$SERVER_ROOT/Library/Application Support/MuopAgent/install-deps.command"
chmod 755 "$SERVER_ROOT/Library/Application Support/MuopAgent/install-deps.command"

# Script cài cập nhật OTA tách rời (ngoài bundle đã ký để không phá chữ ký; chạy qua launchctl submit)
APPLY_SCRIPT="$HERE/../update/apply-macos.sh"
if [ ! -f "$APPLY_SCRIPT" ]; then
  echo "Thiếu script cập nhật OTA: $APPLY_SCRIPT" >&2
  exit 2
fi
mkdir -p "$SERVER_ROOT/Library/Application Support/MuopAgent/update"
cp "$APPLY_SCRIPT" "$SERVER_ROOT/Library/Application Support/MuopAgent/update/apply.sh"
chmod 755 "$SERVER_ROOT/Library/Application Support/MuopAgent/update/apply.sh"

# ---------------------------------------------------------------------------
# Thành phần ỨNG DỤNG
# ---------------------------------------------------------------------------
mkdir -p "$UI_ROOT/Applications"
# ditto giữ nguyên chữ ký và thuộc tính mở rộng của bundle
ditto "$APP" "$UI_ROOT/Applications/$APP_BUNDLE_NAME"
# ---------------------------------------------------------------------------
# Component plist: không cho installer chuyển vị trí bundle sang bản cùng định danh đang có ở nơi khác
# (ví dụ ~/Applications). pkgbuild --analyze không luôn ghi khóa này nên đặt tay cho mọi bundle.
# ---------------------------------------------------------------------------
analyze_component() {
  root="$1"
  plist="$2"
  pkgbuild --analyze --root "$root" "$plist" >/dev/null
  i=0
  while /usr/libexec/PlistBuddy -c "Print :$i" "$plist" >/dev/null 2>&1; do
    if ! /usr/libexec/PlistBuddy -c "Set :$i:BundleIsRelocatable false" "$plist" 2>/dev/null; then
      /usr/libexec/PlistBuddy -c "Add :$i:BundleIsRelocatable bool false" "$plist"
    fi
    i=$((i + 1))
  done
}
analyze_component "$SERVER_ROOT" "$WORK/server-component.plist"
analyze_component "$UI_ROOT" "$WORK/ui-component.plist"

chmod 755 "$HERE"/scripts/server/* "$HERE"/scripts/ui/*
pkgbuild \
  --root "$SERVER_ROOT" \
  --component-plist "$WORK/server-component.plist" \
  --scripts "$HERE/scripts/server" \
  --identifier vn.muop.agents.server \
  --version "$VERSION" \
  --install-location / \
  "$WORK/server.pkg"
pkgbuild \
  --root "$UI_ROOT" \
  --component-plist "$WORK/ui-component.plist" \
  --scripts "$HERE/scripts/ui" \
  --identifier vn.muop.agents.ui \
  --version "$VERSION" \
  --install-location / \
  "$WORK/ui.pkg"

# ---------------------------------------------------------------------------
# Gói tổng có lựa chọn (distribution)
# ---------------------------------------------------------------------------
sed "s/__VERSION__/$VERSION/g" "$HERE/distribution.xml.in" > "$WORK/distribution.xml"
mkdir -p "$(dirname "$OUT")"
productbuild --distribution "$WORK/distribution.xml" --package-path "$WORK" "$OUT"
echo "PKG_BUILT=$OUT"
