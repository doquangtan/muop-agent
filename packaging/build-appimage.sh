#!/usr/bin/env bash
# Đóng gói CHỈ ứng dụng Linux Desktop (Flutter, không kèm server) thành file .AppImage.
#
# Dùng: make appimage   (hoặc bash packaging/build-appimage.sh)
# Kết quả: build/appimage/muop-agent-<version>-x86_64.AppImage
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLUTTER="${FLUTTER:-flutter}"
ARCH="${ARCH:-$(uname -m)}"

if [ "$ARCH" != "x86_64" ]; then
    echo "Hiện chỉ hỗ trợ build AppImage cho kiến trúc x86_64 (nhận được: $ARCH)" >&2
    exit 1
fi

PUB_VERSION="$(sed -n 's/^version: *\([0-9][0-9.]*\(+[0-9]*\)\?\).*/\1/p' "$ROOT/pubspec.yaml" | head -n1)"
if [ -z "$PUB_VERSION" ]; then
    echo "Không đọc được version trong pubspec.yaml" >&2
    exit 1
fi
APP_VERSION="${PUB_VERSION/+/-}"

OUT="$ROOT/build/appimage"
APPDIR="$OUT/AppDir"
BUNDLE="$ROOT/build/linux/x64/release/bundle"

echo "==> Build ứng dụng Linux (Flutter release, không kèm server)"
(cd "$ROOT" && "$FLUTTER" build linux --release)
if [ ! -x "$BUNDLE/muop_agent" ]; then
    echo "Thiếu bundle Flutter: $BUNDLE/muop_agent" >&2
    exit 1
fi

APPIMAGETOOL_BIN="${APPIMAGETOOL:-}"
if [ -z "$APPIMAGETOOL_BIN" ]; then
    if command -v appimagetool >/dev/null 2>&1; then
        APPIMAGETOOL_BIN="$(command -v appimagetool)"
    else
        APPIMAGETOOL_BIN="$OUT/tools/appimagetool-${ARCH}.AppImage"
        if [ ! -x "$APPIMAGETOOL_BIN" ]; then
            echo "==> Tải appimagetool cho $ARCH"
            mkdir -p "$OUT/tools"
            curl -fSL --retry 3 -o "$APPIMAGETOOL_BIN" \
                "https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-${ARCH}.AppImage"
            chmod +x "$APPIMAGETOOL_BIN"
        fi
    fi
fi

echo "==> Chuẩn bị AppDir (chỉ client Flutter, không server)"
rm -rf "$APPDIR"
mkdir -p \
    "$APPDIR/usr/bin" \
    "$APPDIR/usr/lib/muop-agent" \
    "$APPDIR/usr/share/applications" \
    "$APPDIR/usr/share/icons/hicolor/512x512/apps" \
    "$APPDIR/usr/share/icons/hicolor/256x256/apps"

cp -a "$BUNDLE/." "$APPDIR/usr/lib/muop-agent/"

cat > "$APPDIR/usr/bin/muop-agent" <<'EOF'
#!/bin/sh
HERE="$(cd "$(dirname "$0")/.." && pwd)"
exec "$HERE/lib/muop-agent/muop_agent" "$@"
EOF
chmod 0755 "$APPDIR/usr/bin/muop-agent"

cat > "$APPDIR/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
export PATH="$HERE/usr/bin:${PATH:-/usr/local/bin:/usr/bin:/bin}"
export XDG_DATA_DIRS="$HERE/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
exec "$HERE/usr/lib/muop-agent/muop_agent" "$@"
EOF
chmod 0755 "$APPDIR/AppRun"

sed 's#^Exec=.*#Exec=muop-agent#' "$ROOT/packaging/vn.muop.agents.desktop" \
    > "$APPDIR/vn.muop.agents.desktop"
install -m 0644 "$APPDIR/vn.muop.agents.desktop" \
    "$APPDIR/usr/share/applications/vn.muop.agents.desktop"

if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$APPDIR/vn.muop.agents.desktop"
fi

python3 -I -c "from PIL import Image; Image.open('$ROOT/assets/logo.png').convert('RGBA').resize((512,512), Image.LANCZOS).save('$APPDIR/usr/share/icons/hicolor/512x512/apps/vn.muop.agents.png')" \
    || install -m 0644 "$ROOT/assets/logo.png" "$APPDIR/usr/share/icons/hicolor/512x512/apps/vn.muop.agents.png"
python3 -I -c "from PIL import Image; Image.open('$ROOT/assets/logo.png').convert('RGBA').resize((256,256), Image.LANCZOS).save('$APPDIR/usr/share/icons/hicolor/256x256/apps/vn.muop.agents.png')" \
    || install -m 0644 "$ROOT/assets/logo.png" "$APPDIR/usr/share/icons/hicolor/256x256/apps/vn.muop.agents.png"

install -m 0644 "$APPDIR/usr/share/icons/hicolor/512x512/apps/vn.muop.agents.png" \
    "$APPDIR/vn.muop.agents.png"
ln -sf "vn.muop.agents.png" "$APPDIR/.DirIcon"

echo "==> Đóng gói AppImage"
APPIMAGE_FILE="$OUT/muop-agent-${APP_VERSION}-${ARCH}.AppImage"
rm -f "$APPIMAGE_FILE"
ARCH="$ARCH" APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL_BIN" --no-appstream "$APPDIR" "$APPIMAGE_FILE"
chmod +x "$APPIMAGE_FILE"

echo "✅ Đã tạo: $APPIMAGE_FILE"
ls -lh "$APPIMAGE_FILE"
