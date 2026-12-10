#!/bin/bash
# Kiểm thử đầu cuối FUSE (Linux): instance A là máy gửi có project, instance B mount project của A.
# Mỗi instance có HOME tạm và cổng riêng nên không đụng tới server đang chạy của người dùng.
# Cần: /dev/fuse, fusermount3, python3, curl. Binary mặc định: server/target/debug/muop-agent-server
# (đặt MUOP_SERVER_BIN để dùng binary khác). Chạy: bash server/scripts/test_fsmount_e2e.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${MUOP_SERVER_BIN:-$SCRIPT_DIR/../target/debug/muop-agent-server}"
PORT_A="${PORT_A:-8790}"
PORT_B="${PORT_B:-8791}"
T="$(mktemp -d /tmp/muop-fs-e2e.XXXXXX)"
PASS=0
FAIL=0
MNT=""
PID_A=""
PID_B=""

ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
check() {
  local desc="$1"
  shift
  if "$@"; then ok "$desc"; else bad "$desc"; fi
}

cleanup() {
  [ -n "$MNT" ] && fusermount3 -uz "$MNT" 2>/dev/null
  [ -n "$PID_A" ] && kill "$PID_A" 2>/dev/null
  [ -n "$PID_B" ] && kill "$PID_B" 2>/dev/null
  sleep 1
  rm -rf "$T"
}
trap cleanup EXIT

if [ ! -x "$BIN" ]; then
  echo "Không thấy binary: $BIN (chạy cargo build trước)"
  exit 2
fi

mkdir -p "$T/a/home" "$T/b/home" "$T/a/ws/proj/lib"
echo "hello" > "$T/a/ws/proj/lib/main.dart"
echo "readme" > "$T/a/ws/proj/README.md"
head -c 5242880 /dev/urandom > "$T/a/ws/proj/big.bin"
P="$T/a/ws/proj"

# --- A: máy gửi
HOME="$T/a/home" PORT="$PORT_A" "$BIN" > "$T/a.log" 2>&1 &
PID_A=$!
sleep 4
# Khởi tạo xong + thư mục project: ghi thẳng vào bảng app_settings (server đọc lại mỗi lần gọi)
python3 -I - "$T/a/home/.local/share/muop-agent/muop-agent.db" "$T/a/ws" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
for k, v in [("setup_completed", "1"), ("workspace_root", sys.argv[2])]:
    db.execute("INSERT OR REPLACE INTO app_settings (key, value, updated_at) VALUES (?, ?, '2026-12-05')", (k, v))
db.commit()
PY
check "A trả lời ping" curl -sf "http://127.0.0.1:$PORT_A/api/ping" -o /dev/null

# --- B: máy mount
HOME="$T/b/home" PORT="$PORT_B" "$BIN" > "$T/b.log" 2>&1 &
PID_B=$!
sleep 4
RESP=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/fsmount/ensure" -H 'Content-Type: application/json' \
  -d "{\"urls\":[\"http://127.0.0.1:$PORT_A\"],\"projectPath\":\"$P\",\"originHost\":\"a\"}")
echo "ensure: $RESP"
MNT=$(printf '%s' "$RESP" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d.get("mountPoint",""))')
if [ -z "$MNT" ] || [ ! -d "$MNT" ]; then
  bad "mount tạo được"
  echo "log B:"
  tail -20 "$T/b.log"
  exit 1
fi
ok "mount tạo được tại $MNT"

# 1. Đọc
check "ls thấy README" test -f "$MNT/README.md"
check "cat đọc đúng" test "$(cat "$MNT/README.md")" = "readme"

# 2. Ghi nối đuôi (đoạn ghi chờ, đẩy bằng patch)
echo "more" >> "$MNT/README.md"
sleep 0.2
check "nối đuôi lên máy gửi" test "$(cat "$P/README.md")" = "$(printf 'readme\nmore')"

# 3. sed -i (ghi tệp tạm rồi đổi tên)
sed -i 's/hello/HELLO/' "$MNT/lib/main.dart"
check "sed -i lên máy gửi" test "$(cat "$P/lib/main.dart")" = "HELLO"

# 4. File lớn: cp (nhiều lần ghi) rồi so sha256
cp "$P/big.bin" "$MNT/big2.bin"
check "cp file 5MB khớp sha256" test "$(sha256sum < "$P/big.bin")" = "$(sha256sum < "$MNT/big2.bin")"
check "đọc lại file 5MB từ mount khớp" test "$(sha256sum < "$MNT/big.bin")" = "$(sha256sum < "$P/big.bin")"

# 5. Nhiều ghi nhỏ liên tiếp
rm -f "$MNT/app.txt"
for i in $(seq 1 200); do echo "line$i" >> "$MNT/app.txt"; done
check "200 dòng ghi nhỏ đủ trên máy gửi" test "$(wc -l < "$P/app.txt")" = "200"

# 6. Cắt file
truncate -s 10 "$MNT/big2.bin"
check "truncate giảm kích thước" test "$(stat -c %s "$P/big2.bin")" = "10"
check "getattr trên mount báo đúng kích thước" test "$(stat -c %s "$MNT/big2.bin")" = "10"

# 7. Đổi tên khi handle còn mở: ghi tiếp phải vào tệp mới
exec 3>>"$MNT/rename_me.txt"
echo "before" >&3
mv "$MNT/rename_me.txt" "$MNT/renamed.txt"
echo "after" >&3
exec 3>&-
sleep 0.2
check "handle mở trước khi đổi tên ghi vào tệp mới" test "$(cat "$P/renamed.txt")" = "$(printf 'before\nafter')"
check "tệp cũ đã biến mất trên máy gửi" test ! -e "$P/rename_me.txt"

# 8. Thư mục: tạo, ghi, rmdir không rỗng bị từ chối
mkdir "$MNT/newdir" && echo x > "$MNT/newdir/f"
check "mkdir + ghi file trong thư mục mới" test -f "$P/newdir/f"
check "rmdir thư mục không rỗng bị từ chối" bash -c "! rmdir '$MNT/newdir' 2>/dev/null"

# 9. Xóa
rm -f "$MNT/app.txt"
check "rm đưa file đi" test ! -e "$P/app.txt"

# 10. Thay đổi do máy gửi tự làm hiện sau TTL cache (2 giây)
echo "changed-on-a" > "$P/README.md"
check "đọc được thay đổi trên máy gửi sau TTL" bash -c "sleep 3; grep -q changed-on-a '$MNT/README.md'"

# 11. Ghi đè liên tiếp: đọc lại thấy bản mới nhất
echo "v1" > "$MNT/v.txt"
echo "v2" > "$MNT/v.txt"
check "ghi đè liên tiếp, đọc lại thấy bản mới" test "$(cat "$MNT/v.txt")" = "v2"

echo
echo "KẾT QUẢ: $PASS đạt, $FAIL lỗi"
[ "$FAIL" -eq 0 ]
