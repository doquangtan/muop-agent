#!/bin/bash
# Kiểm thử đầu cuối mount thủ công qua cầu nối (Linux): instance B là máy có project, kết nối tới instance A
# (máy mount). Bật/tắt mount project của B trên A bằng `/api/bridge/fsmount*`, kiểm tra cả hai phía.
# Mỗi instance có HOME tạm và cổng riêng nên không đụng tới server đang chạy của người dùng.
# Cần: /dev/fuse, fusermount3, python3, curl. Binary mặc định: server/target/debug/muop-agent-server
# (đặt MUOP_SERVER_BIN để dùng binary khác). Chạy: bash server/scripts/test_fsmount_bridge_e2e.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${MUOP_SERVER_BIN:-$SCRIPT_DIR/../target/debug/muop-agent-server}"
PORT_A="${PORT_A:-8796}"
PORT_B="${PORT_B:-8797}"
T="$(mktemp -d /tmp/muop-fs-bridge-e2e.XXXXXX)"
PASS=0
FAIL=0
PID_A=""
PID_B=""
MNT=""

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

# jget <json> <python-expr-over-d>: lấy một giá trị từ JSON, in ra stdout
jget() {
  printf '%s' "$1" | python3 -I -c "import json,sys; d=json.load(sys.stdin); print($2)"
}

mkdir -p "$T/a/home" "$T/b/home" "$T/b/ws/proj"
echo "readme" > "$T/b/ws/proj/README.md"
P="$T/b/ws/proj"
HOST="$(hostname)"

# --- A: máy mount (không cần project)
HOME="$T/a/home" PORT="$PORT_A" "$BIN" > "$T/a.log" 2>&1 &
PID_A=$!
sleep 4
check "A trả lời ping" curl -sf "http://127.0.0.1:$PORT_A/api/ping" -o /dev/null

# --- B: máy có project. Cần thư mục project (workspace) để đăng ký với máy kia
HOME="$T/b/home" PORT="$PORT_B" "$BIN" > "$T/b.log" 2>&1 &
PID_B=$!
sleep 4
python3 -I - "$T/b/home/.local/share/muop-agent/muop-agent.db" "$T/b/ws" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
for k, v in [("setup_completed", "1"), ("workspace_root", sys.argv[2])]:
    db.execute("INSERT OR REPLACE INTO app_settings (key, value, updated_at) VALUES (?, ?, '2026-12-05')", (k, v))
db.commit()
PY
# Khởi động lại B để nạp cấu hình workspace (đọc khi khởi động)
kill "$PID_B" 2>/dev/null; sleep 2
HOME="$T/b/home" PORT="$PORT_B" "$BIN" > "$T/b.log" 2>&1 &
PID_B=$!
sleep 4

PEER=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/bridge/peer" -H 'Content-Type: application/json' \
  -d "{\"url\":\"http://127.0.0.1:$PORT_A\"}")
echo "peer: $PEER"
CONNECTED=""
for _ in $(seq 1 20); do
  ST=$(curl -s "http://127.0.0.1:$PORT_B/api/bridge/status")
  [ "$(jget "$ST" "d.get('connected')")" = "True" ] && CONNECTED=1 && break
  sleep 1
done
check "B kết nối được tới A qua cầu nối" test -n "$CONNECTED"

# 1. Chưa có mount nào
L0=$(curl -s "http://127.0.0.1:$PORT_B/api/bridge/fsmount")
check "ban đầu: không có mount của máy B trên A" test "$(jget "$L0" "len(d.get('mounts', []))")" = "0"

# 2. Mount thủ công project của B lên A
M=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/bridge/fsmount/mount" -H 'Content-Type: application/json' \
  -d "{\"projectPath\":\"$P\"}")
echo "mount: $M"
check "mount thủ công trả ok" test "$(jget "$M" "d.get('ok')")" = "True"

L1=$(curl -s "http://127.0.0.1:$PORT_B/api/bridge/fsmount")
check "sau mount: B thấy mount live đúng project" test "$(jget "$L1" "any(m['live'] and m['projectPath']=='$P' for m in d['mounts'])")" = "True"
check "sau mount: mount mang đúng tên máy B" test "$(jget "$L1" "any(m['originHost']=='$HOST' for m in d['mounts'])")" = "True"

LA=$(curl -s "http://127.0.0.1:$PORT_A/api/fsmount/list")
MP=$(jget "$LA" "[m['mountPoint'] for m in d['mounts'] if m['projectPath']=='$P'][0]")
echo "điểm mount trên A: $MP"
check "A đọc được file của B qua mount" test "$(cat "$MP/README.md" 2>/dev/null)" = "readme"

# 3. Gỡ thủ công từ B
U=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/bridge/fsmount/unmount" -H 'Content-Type: application/json' \
  -d "{\"projectPath\":\"$P\"}")
echo "unmount: $U"
check "gỡ thủ công trả ok" test "$(jget "$U" "d.get('ok')")" = "True"
check "sau gỡ: không còn trong bảng mount của A" bash -c "! grep -q ' $MP ' /proc/self/mountinfo"
L2=$(curl -s "http://127.0.0.1:$PORT_B/api/bridge/fsmount")
check "sau gỡ: B thấy mount đã gỡ (live=false)" test "$(jget "$L2" "any((not m['live']) and m['projectPath']=='$P' for m in d['mounts'])")" = "True"

# 4. Mount lại từ B (máy gốc đã ghi nhớ trên A)
M2=$(curl -s -X POST "http://127.0.0.1:$PORT_B/api/bridge/fsmount/mount" -H 'Content-Type: application/json' \
  -d "{\"projectPath\":\"$P\"}")
check "mount lại trả ok" test "$(jget "$M2" "d.get('ok')")" = "True"
L3=$(curl -s "http://127.0.0.1:$PORT_B/api/bridge/fsmount")
check "mount lại: B thấy live=true" test "$(jget "$L3" "any(m['live'] and m['projectPath']=='$P' for m in d['mounts'])")" = "True"
MNT="$MP"

echo "KẾT QUẢ: $PASS đạt, $FAIL lỗi"
[ "$FAIL" -eq 0 ]
