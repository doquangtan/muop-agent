#!/bin/sh
# Sinh và ký manifest OTA (latest.json + latest.json.sig) trong <web-dir>/assets/downloads/.
#   MUOP_UPDATE_KEY=/duong/dan/muop-update-ed25519.key sh packaging/release-manifest.sh <web-dir> <version>
# Biến môi trường:
#   MUOP_UPDATE_KEY       (bắt buộc) Đường dẫn tới khóa riêng Ed25519 (không có mặc định cứng).
#   MUOP_SERVER_BIN       (tùy chọn) Binary muop-agent-server; mặc định: server/target/release/muop-agent-server.
#   MANDATORY             (tùy chọn) Đặt MANDATORY=1 để đánh dấu bản cập nhật bắt buộc.
#   MIN_SUPPORTED_VERSION (tùy chọn) Phiên bản tối thiểu còn được hỗ trợ (ví dụ 1.1.0-1).
# Ghi chú phát hành (notes) lấy từ docs/RELEASE_NOTES_<version-không-build>.md nếu có; không có thì để chuỗi rỗng.
# Tự đo size và sha256 của các asset đang có trong downloads, bỏ qua asset không tồn tại
# (báo lỗi nếu thiếu cả linux-amd64-server lẫn linux-amd64-ui).
# Ghi nguyên tử qua file tạm rồi mv, ký, sau đó verify bằng --pub builtin; lỗi thì xóa cả hai file.
set -eu

if [ "$#" -ne 2 ]; then
  echo "Cách dùng: MUOP_UPDATE_KEY=/duong/dan/muop-update-ed25519.key $0 <web-dir> <version>" >&2
  exit 2
fi

WEB_DIR="$1"
VERSION="$2"
HERE=$(cd "$(dirname "$0")/.." && pwd)
DL="$WEB_DIR/assets/downloads"

if [ -z "$VERSION" ]; then
  echo "Lỗi: phiên bản không được rỗng." >&2
  exit 2
fi
case "$VERSION" in
  */*|*\\*|*..*)
    echo "Lỗi: phiên bản không hợp lệ: $VERSION" >&2
    exit 2
    ;;
esac

if [ ! -d "$DL" ]; then
  echo "Lỗi: không tìm thấy thư mục downloads: $DL" >&2
  exit 1
fi

if [ -z "${MUOP_UPDATE_KEY:-}" ]; then
  echo "Lỗi: thiếu biến môi trường MUOP_UPDATE_KEY (đường dẫn tới khóa riêng Ed25519)." >&2
  echo "Cách đặt: MUOP_UPDATE_KEY=/duong/dan/muop-update-ed25519.key $0 \"$WEB_DIR\" \"$VERSION\"" >&2
  exit 1
fi
if [ ! -f "$MUOP_UPDATE_KEY" ] || [ ! -r "$MUOP_UPDATE_KEY" ]; then
  echo "Lỗi: không đọc được file khóa riêng MUOP_UPDATE_KEY: $MUOP_UPDATE_KEY" >&2
  exit 1
fi

SERVER_BIN="${MUOP_SERVER_BIN:-$HERE/server/target/release/muop-agent-server}"
if [ ! -x "$SERVER_BIN" ]; then
  echo "Lỗi: không tìm thấy binary muop-agent-server có thể thực thi: $SERVER_BIN" >&2
  echo "Hãy chạy 'make build-server' hoặc đặt MUOP_SERVER_BIN=/duong/dan/muop-agent-server." >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Lỗi: thiếu python3 để tạo JSON manifest." >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  SHA_MODE="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  SHA_MODE="shasum"
else
  echo "Lỗi: thiếu công cụ sha256sum hoặc shasum để tính SHA-256." >&2
  exit 1
fi

sha256_of() {
  if [ "$SHA_MODE" = "sha256sum" ]; then
    sha256sum "$1" | awk '{print tolower($1)}'
  else
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  fi
}

size_of() {
  wc -c < "$1" | tr -d ' \t\r\n'
}

SERVER_DEB_NAME="muop-agent-server_${VERSION}_amd64.deb"
UI_DEB_NAME="muop-agent-ui_${VERSION}_amd64.deb"
MAC_PKG_NAME="muop-agent-macos-${VERSION}.pkg"
ANDROID_APK_NAME=""
if [ -f "$DL/muop-agent-${VERSION}.apk" ]; then
  ANDROID_APK_NAME="muop-agent-${VERSION}.apk"
elif [ -f "$DL/muop-agent-release.apk" ]; then
  ANDROID_APK_NAME="muop-agent-release.apk"
fi

HAS_SERVER_DEB=0
HAS_UI_DEB=0
[ -f "$DL/$SERVER_DEB_NAME" ] && HAS_SERVER_DEB=1
[ -f "$DL/$UI_DEB_NAME" ] && HAS_UI_DEB=1
if [ "$HAS_SERVER_DEB" -eq 0 ] && [ "$HAS_UI_DEB" -eq 0 ]; then
  echo "Lỗi: thiếu cả hai gói deb trong $DL ($SERVER_DEB_NAME và $UI_DEB_NAME)." >&2
  exit 1
fi

BASE_VERSION="${VERSION%%-*}"
BASE_VERSION="${BASE_VERSION%%+*}"
NOTES_FILE="$HERE/docs/RELEASE_NOTES_${BASE_VERSION}.md"
if [ ! -f "$NOTES_FILE" ]; then
  NOTES_FILE=""
fi

MANDATORY_VAL="${MANDATORY:-0}"
MIN_SUPPORTED_VAL="${MIN_SUPPORTED_VERSION:-}"

MANIFEST="$DL/latest.json"
SIG="$DL/latest.json.sig"
TMP_MANIFEST="$DL/.latest.json.tmp.$$"
TMP_SIG="$DL/.latest.json.sig.tmp.$$"
FAILED_AFTER_MOVE=0

cleanup() {
  rm -f "$TMP_MANIFEST" "$TMP_SIG"
  if [ "$FAILED_AFTER_MOVE" -eq 1 ]; then
    rm -f "$MANIFEST" "$SIG"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

set --
if [ "$HAS_SERVER_DEB" -eq 1 ]; then
  set -- "$@" "linux-amd64-server" "$SERVER_DEB_NAME" "$(size_of "$DL/$SERVER_DEB_NAME")" "$(sha256_of "$DL/$SERVER_DEB_NAME")"
fi
if [ "$HAS_UI_DEB" -eq 1 ]; then
  set -- "$@" "linux-amd64-ui" "$UI_DEB_NAME" "$(size_of "$DL/$UI_DEB_NAME")" "$(sha256_of "$DL/$UI_DEB_NAME")"
fi
if [ -f "$DL/$MAC_PKG_NAME" ]; then
  set -- "$@" "macos-arm64-pkg" "$MAC_PKG_NAME" "$(size_of "$DL/$MAC_PKG_NAME")" "$(sha256_of "$DL/$MAC_PKG_NAME")"
fi
if [ -n "$ANDROID_APK_NAME" ]; then
  set -- "$@" "android-apk" "$ANDROID_APK_NAME" "$(size_of "$DL/$ANDROID_APK_NAME")" "$(sha256_of "$DL/$ANDROID_APK_NAME")"
fi

python3 -I - "$VERSION" "$NOTES_FILE" "$MANDATORY_VAL" "$MIN_SUPPORTED_VAL" "$TMP_MANIFEST" "$@" <<'PYEOF'
import datetime
import json
import sys

version = sys.argv[1]
notes_file = sys.argv[2]
mandatory_raw = sys.argv[3]
min_supported_raw = sys.argv[4]
out_path = sys.argv[5]
asset_args = sys.argv[6:]

if len(asset_args) % 4 != 0:
    sys.stderr.write("Lỗi nội bộ: tham số asset không hợp lệ.\n")
    sys.exit(1)

notes = ""
if notes_file:
    with open(notes_file, "r", encoding="utf-8") as fh:
        notes = fh.read()

assets = {}
for i in range(0, len(asset_args), 4):
    key, file_name, size_str, sha256_hex = asset_args[i : i + 4]
    size = int(size_str)
    if size <= 0:
        sys.stderr.write(f"Lỗi: kích thước của gói '{key}' ({file_name}) phải lớn hơn 0.\n")
        sys.exit(1)
    assets[key] = {
        "file": file_name,
        "size": size,
        "sha256": sha256_hex,
    }

manifest = {
    "schema": 1,
    "version": version,
    "publishedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "notes": notes,
    "mandatory": mandatory_raw == "1",
    "minSupportedVersion": min_supported_raw if min_supported_raw else None,
    "assets": assets,
}

with open(out_path, "w", encoding="utf-8", newline="\n") as fh:
    json.dump(manifest, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PYEOF

chmod 644 "$TMP_MANIFEST"
mv "$TMP_MANIFEST" "$MANIFEST"
FAILED_AFTER_MOVE=1

if ! "$SERVER_BIN" release-sign --key "$MUOP_UPDATE_KEY" --manifest "$MANIFEST" --out "$TMP_SIG"; then
  echo "Lỗi: ký manifest thất bại; đã xóa latest.json và latest.json.sig." >&2
  exit 1
fi

chmod 644 "$TMP_SIG"
mv "$TMP_SIG" "$SIG"

if ! "$SERVER_BIN" release-verify --pub builtin --manifest "$MANIFEST" --sig "$SIG"; then
  echo "Lỗi: xác minh chữ ký manifest thất bại (--pub builtin); đã xóa latest.json và latest.json.sig." >&2
  exit 1
fi

FAILED_AFTER_MOVE=0
echo "✅ Đã tạo và ký manifest: $MANIFEST (+ .sig)"
