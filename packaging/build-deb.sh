#!/usr/bin/env bash
# Đóng gói Mướp Agent cho Linux Desktop thành HAI gói .deb độc lập:
#   - muop-agent-server_<version>_amd64.deb: máy chủ Rust (dịch vụ systemd --user, cổng 8787) + bản web
#     (/usr/share/muop-agent/web, cổng 8788 do máy chủ phục vụ)
#   - muop-agent-ui_<version>_amd64.deb: ứng dụng Flutter (desktop)
# Kèm install-muop-agent.sh: hỏi chọn cài máy chủ / ứng dụng (bắt buộc chọn ít nhất một) và gỡ gói
# đã cài nhưng không được chọn (dữ liệu ~/.local/share/muop-agent được giữ).
#
# Cài nhanh:  sudo apt install ./build/deb/muop-agent-server_<v>_amd64.deb   (hoặc muop-agent-ui_...)
# Cài có chọn: sudo ./build/deb/install-muop-agent.sh
#
# Dùng: make deb   (hoặc bash packaging/build-deb.sh)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLUTTER="${FLUTTER:-flutter}"
CARGO="${CARGO:-cargo}"
SERVER_PKG="muop-agent-server"
UI_PKG="muop-agent-ui"
ARCH="$(dpkg --print-architecture)"

# pubspec: "version: 1.1.0+2" -> Debian version "1.1.0-2" (dấu + không hợp lệ trong version Debian)
PUB_VERSION="$(sed -n 's/^version: *\([0-9][0-9.]*\(+[0-9]*\)\?\).*/\1/p' "$ROOT/pubspec.yaml" | head -n1)"
if [ -z "$PUB_VERSION" ]; then
    echo "Không đọc được version trong pubspec.yaml" >&2
    exit 1
fi
DEB_VERSION="${PUB_VERSION/+/-}"

OUT="$ROOT/build/deb"
BUNDLE="$ROOT/build/linux/x64/release/bundle"
SERVER_STAGE="$OUT/${SERVER_PKG}_${DEB_VERSION}_${ARCH}"
UI_STAGE="$OUT/${UI_PKG}_${DEB_VERSION}_${ARCH}"

echo "==> Build server (Rust release, MUOP_APP_VERSION=$DEB_VERSION)"
(cd "$ROOT/server" && MUOP_APP_VERSION="$DEB_VERSION" "$CARGO" build --release)
SERVER_BIN="$ROOT/server/target/release/muop-agent-server"

echo "==> Build ứng dụng Linux (Flutter release)"
(cd "$ROOT" && "$FLUTTER" build linux --release)
if [ ! -x "$BUNDLE/muop_agent" ]; then
    echo "Thiếu bundle Flutter: $BUNDLE/muop_agent" >&2
    exit 1
fi

echo "==> Build bản web (Flutter web release), thuộc gói ứng dụng"
(cd "$ROOT" && "$FLUTTER" build web --release)
if [ ! -f "$ROOT/build/web/index.html" ]; then
    echo "Thiếu bản web: $ROOT/build/web/index.html" >&2
    exit 1
fi

# Tính phụ thuộc thư viện động của các file ELF cho một gói.
# Đối số: thư mục làm việc + danh sách file (dpkg-shlibdeps tự tìm .so riêng trong -l).
shlib_depends() {
    local work="$1" private_lib="$2"
    shift 2
    rm -rf "$work"
    mkdir -p "$work/debian"
    printf 'Source: tmp\n\nPackage: tmp\nArchitecture: any\nDescription: tmp\n' > "$work/debian/control"
    local targets=() f
    for f in "$@"; do
        targets+=("-e$f")
    done
    local out
    out="$(cd "$work" && dpkg-shlibdeps -O ${private_lib:+-l"$private_lib"} "${targets[@]}" 2>"$work/shlibdeps.log")"
    local deps
    deps="$(printf '%s\n' "$out" | sed -n 's/^shlibs:Depends=//p')"
    if [ -z "$deps" ]; then
        echo "dpkg-shlibdeps không trả về phụ thuộc; xem $work/shlibdeps.log" >&2
        exit 1
    fi
    printf '%s' "$deps"
}

# Gói gộp cũ "muop-agent" (server + ứng dụng một gói) được thay bởi hai gói này: Replaces/Breaks để apt gỡ gói cũ.
write_control() {
    # Đối số: thư mục stage, tên gói, phụ thuộc, mô tả (nhiều dòng, dòng sau bắt đầu bằng một khoảng trắng)
    local stage="$1" pkg="$2" depends="$3" description="$4"
    local installed_size
    installed_size="$(du -sk "$stage" | cut -f1)"
    cat > "$stage/DEBIAN/control" <<EOF
Package: $pkg
Version: $DEB_VERSION
Section: utils
Priority: optional
Architecture: $ARCH
Installed-Size: $installed_size
Maintainer: muop-agent packager <packaging@localhost>
Depends: $depends
Replaces: muop-agent (<< $DEB_VERSION)
Breaks: muop-agent (<< $DEB_VERSION)
Description: $description
EOF
}

echo "==> Chuẩn bị gói máy chủ ($SERVER_PKG)"
rm -rf "$SERVER_STAGE"
mkdir -p \
    "$SERVER_STAGE/DEBIAN" \
    "$SERVER_STAGE/usr/bin" \
    "$SERVER_STAGE/usr/lib/muop-agent/update" \
    "$SERVER_STAGE/usr/lib/systemd/user" \
    "$SERVER_STAGE/usr/share/icons/hicolor/256x256/apps" \
    "$SERVER_STAGE/usr/share/muop-agent/web" \
    "$SERVER_STAGE/usr/share/gnome-shell/extensions/muop-windows@muop.vn"
install -m 0755 "$SERVER_BIN" "$SERVER_STAGE/usr/bin/muop-agent-server"
# Script cài cập nhật OTA tách rời (chạy ngoài tiến trình server qua systemd-run --user)
install -m 0755 "$ROOT/packaging/update/apply-linux.sh" \
    "$SERVER_STAGE/usr/lib/muop-agent/update/apply.sh"
# Bản web: máy chủ phục vụ ở cổng 8788, đọc qua MUOP_WEB_DIR (xem packaging/muop-agent-server.service)
cp -a "$ROOT/build/web/." "$SERVER_STAGE/usr/share/muop-agent/web/"
install -m 0644 "$ROOT/packaging/muop-agent-server.service" \
    "$SERVER_STAGE/usr/lib/systemd/user/muop-agent-server.service"
# Tiện ích GNOME Shell cho "quay riêng một cửa sổ" (người dùng bật bằng gnome-extensions enable, rồi đăng nhập lại)
install -m 0644 "$ROOT/packaging/gnome-extension/muop-windows@muop.vn/metadata.json" \
    "$ROOT/packaging/gnome-extension/muop-windows@muop.vn/extension.js" \
    "$SERVER_STAGE/usr/share/gnome-shell/extensions/muop-windows@muop.vn/"
# Icon của tray (server): tên trùng icon_name trong server/src/infra/tray.rs. Tray không có theme riêng,
# nên icon phải nằm trong hicolor của hệ thống để GNOME/AppIndicator tìm thấy.
python3 -I -c "from PIL import Image; Image.open('$ROOT/assets/logo.png').convert('RGBA').resize((256,256), Image.LANCZOS).save('$SERVER_STAGE/usr/share/icons/hicolor/256x256/apps/muop-agent-server.png')" \
    || install -m 0644 "$ROOT/assets/logo.png" "$SERVER_STAGE/usr/share/icons/hicolor/256x256/apps/muop-agent-server.png"
SERVER_DEPENDS="$(shlib_depends "$OUT/shlibs-server" "" "$SERVER_STAGE/usr/bin/muop-agent-server")"
# Công cụ mà server dùng trực tiếp (wizard cũng kiểm tra các gói này)
write_control "$SERVER_STAGE" "$SERVER_PKG" \
    "$SERVER_DEPENDS, fuse3, git, curl, openssh-client" \
    "Mướp Agent server (dịch vụ nền, cổng 8787)
 muop-agent-server chạy nền qua systemd --user, phục vụ REST và Socket.IO (cổng 8787),
 và bản web Flutter (/usr/share/muop-agent/web, cổng 8788). Không bắt buộc cài ứng dụng
 desktop (muop-agent-ui): máy chủ vẫn chạy khi không có muop-agent-ui.
 Dữ liệu người dùng nằm trong ~/.local/share/muop-agent và không bị xóa khi gỡ gói."
install -m 0755 "$ROOT/packaging/debian/server/postinst" "$SERVER_STAGE/DEBIAN/postinst"
install -m 0755 "$ROOT/packaging/debian/server/prerm" "$SERVER_STAGE/DEBIAN/prerm"
install -m 0755 "$ROOT/packaging/debian/server/postrm" "$SERVER_STAGE/DEBIAN/postrm"

echo "==> Chuẩn bị gói ứng dụng ($UI_PKG)"
rm -rf "$UI_STAGE"
mkdir -p \
    "$UI_STAGE/DEBIAN" \
    "$UI_STAGE/usr/bin" \
    "$UI_STAGE/usr/lib/muop-agent" \
    "$UI_STAGE/usr/share/applications" \
    "$UI_STAGE/usr/share/icons/hicolor/512x512/apps"
cp -a "$BUNDLE/." "$UI_STAGE/usr/lib/muop-agent/"
install -m 0755 "$ROOT/packaging/muop-agent-launcher" "$UI_STAGE/usr/bin/muop-agent"
install -m 0644 "$ROOT/packaging/vn.muop.agents.desktop" \
    "$UI_STAGE/usr/share/applications/vn.muop.agents.desktop"
python3 -I -c "from PIL import Image; Image.open('$ROOT/assets/logo.png').convert('RGBA').resize((512,512), Image.LANCZOS).save('$UI_STAGE/usr/share/icons/hicolor/512x512/apps/vn.muop.agents.png')" \
    || install -m 0644 "$ROOT/assets/logo.png" "$UI_STAGE/usr/share/icons/hicolor/512x512/apps/vn.muop.agents.png"
UI_ELF=("$UI_STAGE/usr/lib/muop-agent/muop_agent")
for so in "$UI_STAGE/usr/lib/muop-agent/lib/"*.so; do
    [ -e "$so" ] && UI_ELF+=("$so")
done
UI_DEPENDS="$(shlib_depends "$OUT/shlibs-ui" "$UI_STAGE/usr/lib/muop-agent/lib" "${UI_ELF[@]}")"
write_control "$UI_STAGE" "$UI_PKG" "$UI_DEPENDS" \
    "Mướp Agent ứng dụng Linux Desktop (Flutter)
 Giao diện giám sát và trò chuyện với AI coding agent. Kết nối tới muop-agent-server
 (mặc định cùng máy)."
install -m 0755 "$ROOT/packaging/debian/ui/postinst" "$UI_STAGE/DEBIAN/postinst"
install -m 0755 "$ROOT/packaging/debian/ui/postrm" "$UI_STAGE/DEBIAN/postrm"

echo "==> Đóng gói .deb"
for stage in "$SERVER_STAGE" "$UI_STAGE"; do
    deb_file="$stage.deb"
    rm -f "$deb_file"
    dpkg-deb --root-owner-group --build "$stage" "$deb_file" >/dev/null
    echo "✅ Đã tạo: $deb_file"
done

echo "==> Chép script chọn cài"
install -m 0755 "$ROOT/packaging/install-muop-agent.sh" "$OUT/install-muop-agent.sh"
echo "✅ Script cài có chọn: $OUT/install-muop-agent.sh"
