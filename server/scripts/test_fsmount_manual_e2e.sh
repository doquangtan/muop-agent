#!/bin/bash
# Kiểm thử đầu cuối mount thủ công (Linux): instance A là máy gốc có project, instance B mount project của A
# rồi gỡ bằng API thủ công (`/api/fsmount/list|unmount`) và mount lại như máy chính (`/api/fsmount/ensure`).
# Mỗi instance có HOME tạm và cổng riêng nên không đụng tới server đang chạy của người dùng.
# Cần: /dev/fuse, fusermount3, python3, curl. Binary mặc định: server/target/debug/muop-agent-server
# (đặt MUOP_SERVER_BIN để dùng binary khác). Chạy: bash server/scripts/test_fsmount_manual_e2e.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${MUOP_SERVER_BIN:-$SCRIPT_DIR/../target/debug/muop-agent-server}"
PORT_A="${PORT_A:-8792}"
PORT_B="${PORT_B:-8793}"
T="$(mktemp -d /tmp/muop-fs-manual-e2e.XXXXXX)"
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
echo "readme" > "$T/a/ws/proj/README.md"
P="$T/a/ws/proj"

# --- A: máy gốc
HOME="$T/a/home" PORT="$PORT_A" "$BIN" > "$T/a.log" 2>&1 &
PID_A=$!
sleep 4
python3 -I - "$T/a/home/.local/share/muop-agent/muop-agent.db" "$T/a/ws" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
for k, v in [("setup_completed", "1"), ("workspace_root", sys.argv[2])]:
    db.execute("INSERT OR REPLACE INTO app_settings (key, value, updated_at) VALUES (?, ?, '2026-12-05')", (k, v))
db.commit()
PY
check "A trả lời ping" curl -sf "http://127.0.0.1:$PORT_A/api/ping" -o /dev/null

# --- B: máy mount (mount đầu tiên do lượt chat mô phỏng: /api/fsmount/ensure)
HOME="$T/b/home" PORT="$PORT_B" "$BIN" > "$T/b.log" 2>&1 &
PID_B=$!
sleep 4
RESP=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/fsmount/ensure" -H 'Content-Type: application/json' \
  -d "{\"urls\":[\"http://127.0.0.1:$PORT_A\"],\"projectPath\":\"$P\",\"originHost\":\"a\"}")
MNT=$(printf '%s' "$RESP" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d.get("mountPoint",""))')
if [ -z "$MNT" ] || [ ! -d "$MNT" ]; then
  bad "mount tạo được"
  tail -20 "$T/b.log"
  exit 1
fi
ok "mount tạo được tại $MNT"

list_json() { curl -s "http://127.0.0.1:$PORT_B/api/fsmount/list"; }
# Trả về 0 nếu có entry với mountPoint đã cho và live = $2 (true/false)
has_entry() {
  printf '%s' "$(list_json)" | python3 -I -c '
import json, sys
mp, want = sys.argv[1], sys.argv[2] == "true"
d = json.load(sys.stdin)
hits = [m for m in d.get("mounts", []) if m["mountPoint"] == mp]
sys.exit(0 if hits and hits[0]["live"] == want and hits[0]["originHost"] == "a" and hits[0]["projectPath"] == "'"$P"'" else 1)
' "$MNT" "$2"
}
in_mount_table() { grep -q " $1 " /proc/self/mountinfo; }

# 1. Danh sách thấy mount đang gắn
check "list: mount đang gắn (live=true, đúng máy gốc và project)" has_entry "$MNT" true
check "đọc được file qua mount" test "$(cat "$MNT/README.md")" = "readme"

# 2. Gỡ thủ công
UN=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/fsmount/unmount" -H 'Content-Type: application/json' \
  -d "{\"mountPoint\":\"$MNT\"}")
echo "unmount: $UN"
check "unmount trả ok" test "$(printf '%s' "$UN" | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("ok"))')" = "True"
check "sau gỡ: không còn trong bảng mount" bash -c "! grep -q ' $MNT ' /proc/self/mountinfo"
check "sau gỡ: list vẫn nhớ điểm mount (live=false)" has_entry "$MNT" false

# 3. Mount lại: chỉ máy chính được mount (qua /api/fsmount/ensure với remoteProject, như cầu nối làm)
RE=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/fsmount/ensure" -H 'Content-Type: application/json' \
  -d "{\"urls\":[\"http://127.0.0.1:$PORT_A\"],\"projectPath\":\"$P\",\"originHost\":\"a\"}")
echo "mount: $RE"
check "mount lại trả ok" test "$(printf '%s' "$RE" | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("ok"))')" = "True"
check "sau mount lại: list live=true" has_entry "$MNT" true
check "sau mount lại: đọc được file" test "$(cat "$MNT/README.md")" = "readme"

# 4. Gỡ điểm mount không thuộc máy này: từ chối, không ảnh hưởng gì
BAD=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/fsmount/unmount" -H 'Content-Type: application/json' \
  -d '{"mountPoint":"/tmp/khong-phai-mount"}')
check "gỡ điểm lạ: ok=false" test "$(printf '%s' "$BAD" | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("ok"))')" = "False"
check "gỡ điểm lạ: mount thật vẫn còn" has_entry "$MNT" true

echo "KẾT QUẢ: $PASS đạt, $FAIL lỗi"
[ "$FAIL" -eq 0 ]
