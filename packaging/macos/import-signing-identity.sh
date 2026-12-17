#!/bin/sh
# Nạp chứng chỉ ký "Muop Agents Local Signing" vào keychain muop-signing của máy build (chạy TRÊN MAC).
# Máy Linux gửi /tmp/muop-agent-signing.p12 và /tmp/p12.pw (xem target `mac-import-signing` trong Makefile),
# script này nạp vào keychain rồi XÓA cả hai file. Ký bằng cùng chứng chỉ nên macOS coi các bản build là một app
# và giữ quyền TCC (Ghi màn hình, Trợ năng) qua các lần build/cài.
#
# Chứng chỉ khóa (SHA-1) phải khớp EXPECTED_SHA1; khác thì dừng, không ký bằng chứng chỉ lạ.
set -e

EXPECTED_SHA1="6BA5A2D49A7AF707FA82788ED902D29DEF280907"
P12="/tmp/muop-agent-signing.p12"
PW_FILE="/tmp/p12.pw"
KEYCHAIN="$HOME/Library/Keychains/muop-signing.keychain-db"
KPW_FILE="$HOME/muop-install/signing/pw"

cleanup() { rm -f "$P12" "$PW_FILE"; }
trap cleanup EXIT

if [ ! -f "$P12" ] || [ ! -f "$PW_FILE" ]; then
  echo "Thiếu $P12 hoặc $PW_FILE (máy Linux chưa gửi)" >&2
  exit 1
fi
if [ ! -f "$KPW_FILE" ]; then
  echo "Thiếu $KPW_FILE (mật khẩu keychain ký)" >&2
  exit 1
fi
KPW="$(cat "$KPW_FILE")"

if [ ! -f "$KEYCHAIN" ]; then
  security create-keychain -p "$KPW" "$KEYCHAIN"
fi
security unlock-keychain -p "$KPW" "$KEYCHAIN"
# Đưa keychain vào danh sách tìm kiếm (codesign cần), giữ login keychain
security list-keychains -d user -s "$KEYCHAIN" "$HOME/Library/Keychains/login.keychain-db"

# Nạp khóa; nếu đã có thì bỏ qua lỗi trùng, kiểm tra ở bước dưới
security import "$P12" -k "$KEYCHAIN" -P "$(cat "$PW_FILE")" -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 || true
# Cho phép codesign dùng khóa mà không hiện hộp thoại (build qua SSH không có GUI để bấm)
if ! security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KPW" "$KEYCHAIN" >/dev/null; then
  echo "Không cấp được quyền cho codesign trên khóa (set-key-partition-list)" >&2
  exit 1
fi

if ! security find-identity -p codesigning "$KEYCHAIN" | grep -q "$EXPECTED_SHA1"; then
  echo "Không thấy chứng chỉ $EXPECTED_SHA1 trong keychain sau khi nạp" >&2
  exit 1
fi
echo "IDENTITY_OK $EXPECTED_SHA1"
