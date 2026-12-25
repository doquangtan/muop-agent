#!/bin/sh
# Đăng script cài và các gói cài đặt lên thư mục web, để cài bằng một lệnh curl.
#   sh packaging/publish-web.sh <public-url> <web-dir> <version> [<pkg-file>]
# Ví dụ: sh packaging/publish-web.sh https://agents.muop.vn /tmp/site 1.1.0-12 muop-agent-macos-1.1.0-12.pkg
# Kết quả:
#   <web-dir>/install.sh                          (script đã gắn <public-url>; đọc latest.txt để biết bản mới nhất)
#   <web-dir>/assets/downloads/muop-agent-server_<v>_amd64.deb, muop-agent-ui_<v>_amd64.deb,
#                              muop-agent-macos-<v>.pkg, install-muop-agent.sh, latest.txt,
#                              latest.json, latest.json.sig, SHA256SUMS
# Nâng cấp: đăng bản mới rồi ghi lại latest.txt, latest.json và latest.json.sig (qua release-manifest.sh);
#           install.sh không cần đăng lại. Yêu cầu biến môi trường MUOP_UPDATE_KEY (khóa riêng Ed25519).
#           Tùy chọn: MUOP_SERVER_BIN (mặc định server/target/release/muop-agent-server), MANDATORY=1.
# Chạy lại an toàn: ghi đè các file cùng tên, KHÔNG xóa các bản .deb/.pkg cũ trong downloads (dùng cho rollback).
#           make build-web giữ nguyên thư mục downloads và install.sh.
set -eu

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
  echo "Cách dùng: $0 <public-url> <web-dir> <version> [<pkg-file>]" >&2
  exit 2
fi
PUBLIC_URL="${1%/}"
WEB_DIR="$2"
VERSION="$3"
PKG_FILE="${4:-}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
DEB_DIR="$HERE/build/deb"
DL="$WEB_DIR/assets/downloads"

SERVER_DEB="$DEB_DIR/muop-agent-server_${VERSION}_amd64.deb"
UI_DEB="$DEB_DIR/muop-agent-ui_${VERSION}_amd64.deb"
for f in "$SERVER_DEB" "$UI_DEB" "$DEB_DIR/install-muop-agent.sh"; do
  [ -f "$f" ] || { echo "Thiếu file: $f (chạy make deb trước)" >&2; exit 1; }
done
if [ -n "$PKG_FILE" ] && [ ! -f "$PKG_FILE" ]; then
  echo "Thiếu file pkg: $PKG_FILE" >&2
  exit 1
fi
if [ -z "${MUOP_UPDATE_KEY:-}" ]; then
  echo "Lỗi: thiếu biến môi trường MUOP_UPDATE_KEY (đường dẫn tới khóa riêng Ed25519)." >&2
  echo "Cách đặt: MUOP_UPDATE_KEY=/duong/dan/muop-update-ed25519.key $0 \"$PUBLIC_URL\" \"$WEB_DIR\" \"$VERSION\"${PKG_FILE:+ \"$PKG_FILE\"}" >&2
  exit 1
fi

mkdir -p "$DL"
cp "$SERVER_DEB" "$UI_DEB" "$DEB_DIR/install-muop-agent.sh" "$DL/"
if [ -n "$PKG_FILE" ]; then
  cp "$PKG_FILE" "$DL/"
fi

# Phiên bản mới nhất: install.sh đọc file này để nâng cấp mà không cần đăng lại script
printf '%s\n' "$VERSION" > "$DL/latest.txt"

# install.sh gắn địa chỉ công khai; phiên bản dự phòng là bản vừa đăng
sed -e "s|__PUBLIC_URL__|$PUBLIC_URL|g" -e "s|__VERSION__|$VERSION|g" \
  "$HERE/packaging/install.sh.in" > "$WEB_DIR/install.sh.tmp"
mv "$WEB_DIR/install.sh.tmp" "$WEB_DIR/install.sh"
chmod 644 "$WEB_DIR/install.sh"

# Sinh và ký manifest OTA (latest.json + latest.json.sig) trước khi tạo SHA256SUMS
sh "$HERE/packaging/release-manifest.sh" "$WEB_DIR" "$VERSION"

# Checksum của mọi file trong downloads (gồm latest.json và latest.json.sig)
if command -v sha256sum >/dev/null 2>&1; then
  SHA_MODE="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  SHA_MODE="shasum"
else
  echo "Lỗi: thiếu công cụ sha256sum hoặc shasum để tính SHA-256." >&2
  exit 1
fi
(
  cd "$DL"
  rm -f SHA256SUMS SHA256SUMS.tmp
  for f in *; do
    [ -f "$f" ] || continue
    [ "$f" = "SHA256SUMS" ] && continue
    [ "$f" = "SHA256SUMS.tmp" ] && continue
    if [ "$SHA_MODE" = "sha256sum" ]; then
      sha256sum "$f"
    else
      shasum -a 256 "$f"
    fi
  done > SHA256SUMS.tmp
  mv SHA256SUMS.tmp SHA256SUMS
  chmod 644 SHA256SUMS
)

echo "✅ Đã đăng lên $WEB_DIR (phiên bản $VERSION):"
echo "   Linux và macOS:  curl -fsSL $PUBLIC_URL/install.sh | sh"
ls -1 "$DL" | sed 's/^/   assets\/downloads\//'
