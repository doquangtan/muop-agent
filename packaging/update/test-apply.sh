#!/bin/sh
# Bộ kiểm thử tự động cho packaging/update/apply-linux.sh và apply-macos.sh.
# Không cần root, không gọi sudo/dpkg/apt-get/installer thật: mọi lệnh hệ thống
# đều được giả lập trong thư mục tạm đặt đầu PATH.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
APPLY_LINUX="$HERE/apply-linux.sh"
APPLY_MACOS="$HERE/apply-macos.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/muop-test-apply.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT INT TERM

PASS_COUNT=0
FAIL_COUNT=0

# Mật khẩu thử chứa ký tự đặc biệt để kiểm tra không lộ trong argv/env/log
TEST_SECRET='S3cr3t*?[!] "muop"'

# ---------------------------------------------------------------------------
# Tạo bộ lệnh giả trong $WORK/mock-bin (đặt trước PATH hệ thống)
# ---------------------------------------------------------------------------
MOCK_BIN="$WORK/mock-bin"
mkdir -p "$MOCK_BIN"

cat > "$MOCK_BIN/sudo" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
# Ghi lại toàn bộ argv và env để test kiểm tra mật khẩu không bao giờ lọt vào đây
printf '%s\n' "$*" >> "$STATE/sudo-argv.log"
env >> "$STATE/sudo-env.log"

mode="pass"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -n) mode="nopass"; shift ;;
    -S) mode="stdin"; shift ;;
    -p) shift 2 ;;
    -k|-v) shift ;;
    --) shift; break ;;
    -*) shift ;;
    *) break ;;
  esac
done

if [ "$mode" = "nopass" ]; then
  if [ "${MOCK_SUDO_NOPASS:-0}" = "1" ]; then
    [ "$#" -gt 0 ] && exec "$@"
    exit 0
  fi
  echo "sudo: a password is required" >&2
  exit 1
fi

if [ "$mode" = "stdin" ]; then
  IFS= read -r got_pass || got_pass=""
  exp_pass=""
  if [ -f "$STATE/expected-pass" ]; then
    IFS= read -r exp_pass < "$STATE/expected-pass" || true
  fi
  if [ "$got_pass" != "$exp_pass" ]; then
    echo "sudo: Sorry, try again." >&2
    exit 1
  fi
  # Giả lập công cụ cố tình in lại mật khẩu ra stderr để kiểm tra apply.sh che được trong log
  if [ "${MOCK_SUDO_ECHO_SECRET:-0}" = "1" ]; then
    echo "noisy debug: $got_pass" >&2
  fi
fi

if [ "$#" -gt 0 ]; then
  exec "$@"
fi
exit 0
EOF

cat > "$MOCK_BIN/apt-get" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
printf '%s\n' "$*" >> "$STATE/apt.log"
deb=""
for a in "$@"; do
  deb="$a"
done
if [ -n "${MOCK_APT_FAIL_PATTERN:-}" ]; then
  case "$deb" in
    *"$MOCK_APT_FAIL_PATTERN"*)
      echo "E: giả lập lỗi apt-get cho $deb" >&2
      exit 100
      ;;
  esac
fi
base="$(basename "$deb")"
case "$base" in
  muop-agent-server_*.deb)
    rest="${base#muop-agent-server_}"
    ver="${rest%_*.deb}"
    printf '%s\n' "$ver" > "$STATE/current-server-ver"
    ;;
esac
echo "Setting up $base ..."
exit 0
EOF

cat > "$MOCK_BIN/dpkg" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
if [ "${1:-}" = "--print-architecture" ]; then
  echo "amd64"
  exit 0
fi
printf '%s\n' "$*" >> "$STATE/dpkg.log"
deb=""
for a in "$@"; do
  deb="$a"
done
base="$(basename "$deb")"
case "$base" in
  muop-agent-server_*.deb)
    rest="${base#muop-agent-server_}"
    ver="${rest%_*.deb}"
    printf '%s\n' "$ver" > "$STATE/current-server-ver"
    ;;
esac
echo "Unpacking $base ..."
exit 0
EOF

cat > "$MOCK_BIN/dpkg-query" <<'EOF'
#!/bin/sh
set -eu
pkg=""
for a in "$@"; do
  pkg="$a"
done
case "$pkg" in
  muop-agent-server)
    [ -n "${MOCK_DPKG_SERVER_VER:-}" ] || exit 1
    printf '%s' "$MOCK_DPKG_SERVER_VER"
    ;;
  muop-agent-ui)
    [ -n "${MOCK_DPKG_UI_VER:-}" ] || exit 1
    printf '%s' "$MOCK_DPKG_UI_VER"
    ;;
  *)
    exit 1
    ;;
esac
EOF

cat > "$MOCK_BIN/installer" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
printf '%s\n' "$*" >> "$STATE/installer.log"
pkg=""
plist=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -pkg) pkg="$2"; shift 2 ;;
    -applyChoiceChangesXML) plist="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$plist" ] && [ -f "$plist" ]; then
  cp "$plist" "$STATE/last-choices.plist"
fi
if [ -n "${MOCK_INSTALLER_FAIL_PATTERN:-}" ]; then
  case "$pkg" in
    *"$MOCK_INSTALLER_FAIL_PATTERN"*)
      echo "installer: lỗi giả lập cho $pkg" >&2
      exit 1
      ;;
  esac
fi
base="$(basename "$pkg")"
case "$base" in
  muop-agent-macos-*.pkg)
    rest="${base#muop-agent-macos-}"
    ver="${rest%.pkg}"
    printf '%s\n' "$ver" > "$STATE/current-server-ver"
    ;;
esac
echo "installer: The upgrade was successful."
exit 0
EOF

cat > "$MOCK_BIN/pkgutil" <<'EOF'
#!/bin/sh
set -eu
id=""
for a in "$@"; do
  id="$a"
done
case "$id" in
  vn.muop.agents.server)
    [ -n "${MOCK_PKG_SERVER_VER:-}" ] || exit 1
    printf 'package-id: %s\nversion: %s\n' "$id" "$MOCK_PKG_SERVER_VER"
    ;;
  vn.muop.agents.ui)
    [ -n "${MOCK_PKG_UI_VER:-}" ] || exit 1
    printf 'package-id: %s\nversion: %s\n' "$id" "$MOCK_PKG_UI_VER"
    ;;
  *)
    exit 1
    ;;
esac
EOF

cat > "$MOCK_BIN/launchctl" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
printf '%s\n' "$*" >> "$STATE/launchctl.log"
exit 0
EOF

cat > "$MOCK_BIN/curl" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
printf '%s\n' "$*" >> "$STATE/curl.log"

out_file=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out_file="$2"; shift 2 ;;
    --max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done

# Chế độ tải file từ MOCK_REMOTE_DIR
if [ -n "$out_file" ]; then
  fname="$(basename "$url")"
  src="${MOCK_REMOTE_DIR:-}/$fname"
  if [ -n "${MOCK_REMOTE_DIR:-}" ] && [ -f "$src" ]; then
    cp "$src" "$out_file"
    exit 0
  fi
  echo "curl: (22) 404 Not Found: $url" >&2
  exit 22
fi

# Chế độ kiểm sức khỏe
mode="${MOCK_HEALTH_MODE:-match-installed}"
cur_ver=""
[ -f "$STATE/current-server-ver" ] && cur_ver="$(cat "$STATE/current-server-ver")"

case "$mode" in
  match-installed)
    printf '{"status":"ok","serverVersion":" %s "}\n' "$cur_ver"
    ;;
  wrong-ver-on-target)
    if [ "$cur_ver" = "${MOCK_TARGET_VER:-}" ]; then
      printf '{"status":"ok","serverVersion":"9.9.9-wrong"}\n'
    else
      printf '{"status":"ok","serverVersion":"%s"}\n' "$cur_ver"
    fi
    ;;
  always-wrong)
    printf '{"status":"ok","serverVersion":"0.0.0-broken"}\n'
    ;;
  sleep-for-term)
    printf '{"status":"ok","serverVersion":"0.0.0-waiting"}\n'
    ;;
  *)
    exit 7
    ;;
esac
EOF

chmod 755 "$MOCK_BIN"/*

# ---------------------------------------------------------------------------
# Hàm tiện ích kiểm chứng
# ---------------------------------------------------------------------------
fail_case() {
  echo "  FAIL: $1" >&2
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
}

pass_case() {
  echo "  PASS: $1"
  PASS_COUNT=$(( PASS_COUNT + 1 ))
}

check_result_json() {
  _file="$1"
  _exp_status="$2"
  _exp_ver="$3"
  _exp_err_substr="$4"
  if [ ! -f "$_file" ]; then
    echo "Thiếu result file: $_file" >&2
    return 1
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$_file" "$_exp_status" "$_exp_ver" "$_exp_err_substr" <<'PY'
import json, re, sys
path, exp_status, exp_ver, exp_err = sys.argv[1:5]
with open(path, 'r', encoding='utf-8') as f:
    raw = f.read()
data = json.loads(raw)
for k in ("status", "version", "error", "finishedAt"):
    if k not in data or not isinstance(data[k], str):
        raise SystemExit(f"Thiếu hoặc sai kiểu khóa {k}: {data}")
if data["status"] != exp_status:
    raise SystemExit(f"status={data['status']!r}, mong đợi {exp_status!r} (toàn bộ: {data})")
if exp_ver and data["version"] != exp_ver:
    raise SystemExit(f"version={data['version']!r}, mong đợi {exp_ver!r}")
if not re.match(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$', data["finishedAt"]):
    raise SystemExit(f"finishedAt không đúng định dạng UTC ISO: {data['finishedAt']!r}")
if exp_status == "success":
    if data["error"] != "":
        raise SystemExit(f"status=success nhưng error không rỗng: {data['error']!r}")
else:
    if not data["error"]:
        raise SystemExit(f"status={exp_status} nhưng error rỗng")
    if exp_err and exp_err not in data["error"]:
        raise SystemExit(f"error={data['error']!r} không chứa {exp_err!r}")
PY
  elif command -v jq >/dev/null 2>&1; then
    jq -e --arg s "$_exp_status" --arg v "$_exp_ver" --arg e "$_exp_err_substr" '
      .status == $s and
      ($v == "" or .version == $v) and
      (.finishedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")) and
      (if $s == "success" then .error == "" else (.error | length > 0) and ($e == "" or (.error | contains($e))) end)
    ' "$_file" >/dev/null
  else
    echo "Cần python3 hoặc jq để kiểm tra JSON trong test" >&2
    return 1
  fi
}

check_no_secret_leak() {
  _pw_file="$1"
  _log_file="$2"
  _res_file="$3"
  _state="$4"
  _secret="$5"
  if [ -e "$_pw_file" ]; then
    echo "File mật khẩu chưa bị xóa: $_pw_file" >&2
    return 1
  fi
  for _f in "$_log_file" "$_res_file" "$_state/sudo-argv.log" "$_state/sudo-env.log"; do
    if [ -f "$_f" ] && grep -F -- "$_secret" "$_f" >/dev/null 2>&1; then
      echo "Mật khẩu bị lộ trong $_f!" >&2
      return 1
    fi
  done
  return 0
}

make_case_dir() {
  _cdir="$WORK/$1"
  rm -rf "$_cdir"
  mkdir -p "$_cdir/state" "$_cdir/pkgs" "$_cdir/prev" "$_cdir/remote" "$_cdir/run"
  # Ghi mật khẩu mong đợi vào file riêng của mock sudo (KHÔNG đưa vào env)
  printf '%s\n' "$TEST_SECRET" > "$_cdir/state/expected-pass"
  printf '%s' "$_cdir"
}

write_sha256sums() {
  _dir="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$_dir" && rm -f SHA256SUMS && sha256sum ./* > SHA256SUMS && sed -i.bak 's|  \./|  |' SHA256SUMS && rm -f SHA256SUMS.bak)
  else
    (cd "$_dir" && rm -f SHA256SUMS && shasum -a 256 ./* > SHA256SUMS && sed -i.bak 's|  \./|  |' SHA256SUMS && rm -f SHA256SUMS.bak)
  fi
}

# ---------------------------------------------------------------------------
# Kiểm tra cú pháp sh -n và shellcheck (nếu có)
# ---------------------------------------------------------------------------
echo "==> Kiểm tra cú pháp (sh -n)"
for s in "$APPLY_LINUX" "$APPLY_MACOS" "$0" "$HERE/../macos/build-pkg.sh"; do
  if sh -n "$s"; then
    pass_case "sh -n $(basename "$s")"
  else
    fail_case "sh -n $(basename "$s")"
  fi
done
for s in "$HERE/../build-deb.sh" "$HERE/../build-server-deb.sh"; do
  if bash -n "$s"; then
    pass_case "bash -n $(basename "$s")"
  else
    fail_case "bash -n $(basename "$s")"
  fi
done
if command -v shellcheck >/dev/null 2>&1; then
  for s in "$APPLY_LINUX" "$APPLY_MACOS" "$0"; do
    if shellcheck "$s"; then
      pass_case "shellcheck $(basename "$s")"
    else
      fail_case "shellcheck $(basename "$s")"
    fi
  done
fi

# ---------------------------------------------------------------------------
# Kịch bản LINUX
# ---------------------------------------------------------------------------
echo "==> Kiểm thử apply-linux.sh"

# 1. Linux: cài thành công (server + ui), kiểm thứ tự server trước ui, không lộ mật khẩu
(
  C="$(make_case_dir linux-success)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  echo "deb-ui-new" > "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_SUDO_ECHO_SECRET=1 \
  MOCK_DPKG_SERVER_VER="1.1.0-1" \
  MOCK_DPKG_UI_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="match-installed" \
  MUOP_HEALTH_TIMEOUT=2 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --ui "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb" \
      --components "server,ui" || exit 1

  check_result_json "$C/run/result.json" "success" "1.2.0-1" "" || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
  grep -F "[REDACTED]" "$C/run/apply.log" >/dev/null || { echo "Không thấy che mật khẩu [REDACTED] trong log" >&2; exit 1; }
  line1="$(sed -n '1p' "$C/state/apt.log")"
  line2="$(sed -n '2p' "$C/state/apt.log")"
  case "$line1" in *"--allow-downgrades"*muop-agent-server_1.2.0-1_amd64.deb*) ;; *) echo "Dòng 1 apt sai: $line1" >&2; exit 1 ;; esac
  case "$line2" in *"--allow-downgrades"*muop-agent-ui_1.2.0-1_amd64.deb*) ;; *) echo "Dòng 2 apt sai: $line2" >&2; exit 1 ;; esac
  [ ! -e "$C/run/apply.lock" ] || { echo "Chưa dọn apply.lock" >&2; exit 1; }
) && pass_case "Linux: cài thành công server+ui, đúng thứ tự, không lộ mật khẩu, xóa pw" \
  || fail_case "Linux: cài thành công server+ui"

# 2. Linux: chỉ UI -> không kiểm sức khỏe (curl không được gọi)
(
  C="$(make_case_dir linux-ui-only)" || exit 1
  echo "deb-ui-new" > "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb"
  printf '%s\n' "$TEST_SECRET" > "$C/run/pw"

  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MUOP_HEALTH_TIMEOUT=2 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --ui "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb" \
      --components "ui" || exit 1

  check_result_json "$C/run/result.json" "success" "1.2.0-1" "" || exit 1
  [ ! -f "$C/state/curl.log" ] || { echo "Không được kiểm sức khỏe khi chỉ cài UI" >&2; exit 1; }
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: chỉ cài UI bỏ qua kiểm sức khỏe" \
  || fail_case "Linux: chỉ cài UI"

# 3. Linux: sai mật khẩu sudo -> failed 'Mật khẩu không đúng'
(
  C="$(make_case_dir linux-wrong-pw)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  printf '%s' "wrong-password-123" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MUOP_HEALTH_TIMEOUT=2 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || { echo "Phải thoát mã lỗi khi sai mật khẩu" >&2; exit 1; }
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "Mật khẩu không đúng" || exit 1
  [ ! -f "$C/state/apt.log" ] || { echo "Không được gọi apt-get khi sai mật khẩu" >&2; exit 1; }
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "wrong-password-123" || exit 1
) && pass_case "Linux: sai mật khẩu sudo -> failed 'Mật khẩu không đúng', không lộ mật khẩu" \
  || fail_case "Linux: sai mật khẩu sudo"

# 4. Linux: health sai phiên bản -> rollback từ --prev-dir -> rolledback
(
  C="$(make_case_dir linux-rb-prev)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  echo "deb-ui-new" > "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb"
  echo "deb-server-old" > "$C/prev/muop-agent-server_1.1.0-1_amd64.deb"
  echo "deb-ui-old" > "$C/prev/muop-agent-ui_1.1.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_DPKG_SERVER_VER="1.1.0-1" \
  MOCK_DPKG_UI_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="wrong-ver-on-target" \
  MOCK_TARGET_VER="1.2.0-1" \
  MUOP_HEALTH_TIMEOUT=1 MUOP_HEALTH_INTERVAL=1 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --ui "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb" \
      --components "server,ui" || rc=$?

  [ "$rc" -ne 0 ] || { echo "Rollback phải thoát khác 0" >&2; exit 1; }
  check_result_json "$C/run/result.json" "rolledback" "1.2.0-1" "1.1.0-1" || exit 1
  grep -F "muop-agent-server_1.1.0-1_amd64.deb" "$C/state/apt.log" >/dev/null || exit 1
  grep -F "muop-agent-ui_1.1.0-1_amd64.deb" "$C/state/apt.log" >/dev/null || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: health sai phiên bản -> rollback từ --prev-dir -> rolledback" \
  || fail_case "Linux: rollback từ --prev-dir"

# 5. Linux: health sai phiên bản + --prev-dir trống -> tải từ --base-url + SHA256SUMS -> rolledback
(
  C="$(make_case_dir linux-rb-url)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  echo "deb-server-old-remote" > "$C/remote/muop-agent-server_1.1.0-1_amd64.deb"
  write_sha256sums "$C/remote" || exit 1
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_REMOTE_DIR="$C/remote" \
  MOCK_DPKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="wrong-ver-on-target" \
  MOCK_TARGET_VER="1.2.0-1" \
  MUOP_HEALTH_TIMEOUT=0 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "rolledback" "1.2.0-1" "1.1.0-1" || exit 1
  grep -F "https://agents.muop.vn/assets/downloads/SHA256SUMS" "$C/state/curl.log" >/dev/null || exit 1
  grep -F "https://agents.muop.vn/assets/downloads/muop-agent-server_1.1.0-1_amd64.deb" "$C/state/curl.log" >/dev/null || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: --prev-dir trống -> rollback tải từ --base-url + xác minh SHA256SUMS" \
  || fail_case "Linux: rollback từ --base-url"

# 6. Linux: rollback từ --base-url sai SHA256 -> failed nêu lệnh curl|sh
(
  C="$(make_case_dir linux-rb-bad-sha)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  echo "deb-server-old-remote" > "$C/remote/muop-agent-server_1.1.0-1_amd64.deb"
  write_sha256sums "$C/remote" || exit 1
  echo "CORRUPTED" > "$C/remote/muop-agent-server_1.1.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_REMOTE_DIR="$C/remote" \
  MOCK_DPKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="wrong-ver-on-target" \
  MOCK_TARGET_VER="1.2.0-1" \
  MUOP_HEALTH_TIMEOUT=0 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "curl -fsSL https://agents.muop.vn/install.sh | sh" || exit 1
  grep -F "Sai SHA-256" "$C/run/apply.log" >/dev/null || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: rollback sai SHA256 -> failed + hướng dẫn curl|sh" \
  || fail_case "Linux: rollback sai SHA256"

# 7. Linux: rollback cài lại xong nhưng health vẫn hỏng -> failed nêu lệnh curl|sh
(
  C="$(make_case_dir linux-rb-fail)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  echo "deb-server-old" > "$C/prev/muop-agent-server_1.1.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_DPKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="always-wrong" \
  MUOP_HEALTH_TIMEOUT=0 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "curl -fsSL https://agents.muop.vn/install.sh | sh" || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: rollback cũng hỏng -> failed + hướng dẫn curl|sh" \
  || fail_case "Linux: rollback cũng hỏng"

# 8. Linux: khóa chống chạy đôi
(
  C="$(make_case_dir linux-lock)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"
  mkdir -p "$C/run/apply.lock"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "đang chạy" || exit 1
  [ -d "$C/run/apply.lock" ] || { echo "Không được xóa lock của tiến trình khác" >&2; exit 1; }
  [ ! -f "$C/state/apt.log" ] || { echo "Không được chạy apt-get khi bị khóa" >&2; exit 1; }
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: khóa chống chạy đôi giữ nguyên lock, ghi failed, xóa pw" \
  || fail_case "Linux: khóa chống chạy đôi"

# 9. Linux: trap khi bị ngắt SIGTERM giữa chừng vẫn ghi result JSON hợp lệ & dọn lock
(
  C="$(make_case_dir linux-trap-term)" || exit 1
  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_DPKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="sleep-for-term" \
  MUOP_HEALTH_TIMEOUT=30 MUOP_HEALTH_INTERVAL=1 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --components "server" &
  pid=$!
  i=0
  while [ ! -f "$C/state/curl.log" ] && [ "$i" -lt 30 ]; do
    sleep 0.1 2>/dev/null || sleep 1
    i=$(( i + 1 ))
  done
  kill -TERM "$pid" 2>/dev/null || true
  rc=0
  wait "$pid" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "TERM" || exit 1
  [ ! -e "$C/run/apply.lock" ] || { echo "Trap phải dọn apply.lock" >&2; exit 1; }
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: trap SIGTERM giữa chừng ghi result JSON hợp lệ & dọn lock" \
  || fail_case "Linux: trap SIGTERM giữa chừng"

# 10. Linux: dự phòng dpkg -i khi thiếu apt-get + sudo -n không cần mật khẩu
(
  C="$(make_case_dir linux-dpkg-nopass)" || exit 1
  NO_APT_BIN="$C/no-apt-bin"
  mkdir -p "$NO_APT_BIN"
  for tool in sudo dpkg dpkg-query curl; do
    cp "$MOCK_BIN/$tool" "$NO_APT_BIN/$tool"
  done
  for sys_cmd in sh env cat sed awk tr date mkdir rm mv chmod basename dirname mktemp id sleep grep sha256sum shasum true; do
    if [ -x "/usr/bin/$sys_cmd" ]; then
      ln -sf "/usr/bin/$sys_cmd" "$NO_APT_BIN/$sys_cmd"
    elif [ -x "/bin/$sys_cmd" ]; then
      ln -sf "/bin/$sys_cmd" "$NO_APT_BIN/$sys_cmd"
    fi
  done

  echo "deb-server-new" > "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb"
  PATH="$NO_APT_BIN" \
  MOCK_STATE="$C/state" \
  MOCK_SUDO_NOPASS=1 \
  MOCK_DPKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="match-installed" \
  MUOP_HEALTH_TIMEOUT=2 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/nonexistent-pw" \
      --server "$C/pkgs/muop-agent-server_1.2.0-1_amd64.deb" \
      --components "server" || exit 1

  check_result_json "$C/run/result.json" "success" "1.2.0-1" "" || exit 1
  grep -F -- "-i" "$C/state/dpkg.log" >/dev/null || exit 1
) && pass_case "Linux: dự phòng dpkg -i khi thiếu apt-get + sudo -n" \
  || fail_case "Linux: dự phòng dpkg -i + sudo -n"

# ---------------------------------------------------------------------------
# Kịch bản MACOS
# ---------------------------------------------------------------------------
echo "==> Kiểm thử apply-macos.sh"

# 11. macOS: cài thành công server+ui, kiểm choices plist và LaunchAgent, không lộ mật khẩu
(
  C="$(make_case_dir macos-success)" || exit 1
  echo "pkg-new" > "$C/pkgs/muop-agent-macos-1.2.0-1.pkg"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_SUDO_ECHO_SECRET=1 \
  MOCK_PKG_SERVER_VER="1.1.0-1" \
  MOCK_PKG_UI_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="match-installed" \
  MUOP_HEALTH_TIMEOUT=2 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_MACOS" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --pkg "$C/pkgs/muop-agent-macos-1.2.0-1.pkg" \
      --components "server,ui" || exit 1

  check_result_json "$C/run/result.json" "success" "1.2.0-1" "" || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
  grep -F "[REDACTED]" "$C/run/apply.log" >/dev/null || exit 1
  grep -F -- "-applyChoiceChangesXML" "$C/state/installer.log" >/dev/null || exit 1
  grep -A2 '<string>server</string>' "$C/state/last-choices.plist" | grep -F '<integer>1</integer>' >/dev/null || exit 1
  grep -A2 '<string>ui</string>' "$C/state/last-choices.plist" | grep -F '<integer>1</integer>' >/dev/null || exit 1
  grep -F "vn.muop.agent-server" "$C/state/launchctl.log" >/dev/null || exit 1
) && pass_case "macOS: cài thành công server+ui, choices plist đúng, kiểm LaunchAgent, không lộ pw" \
  || fail_case "macOS: cài thành công server+ui"

# 12. macOS: chỉ UI -> choices server=0, ui=1, không kiểm sức khỏe
(
  C="$(make_case_dir macos-ui-only)" || exit 1
  echo "pkg-new" > "$C/pkgs/muop-agent-macos-1.2.0-1.pkg"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MUOP_HEALTH_TIMEOUT=2 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_MACOS" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --pkg "$C/pkgs/muop-agent-macos-1.2.0-1.pkg" \
      --components "ui" || exit 1

  check_result_json "$C/run/result.json" "success" "1.2.0-1" "" || exit 1
  grep -A2 '<string>server</string>' "$C/state/last-choices.plist" | grep -F '<integer>0</integer>' >/dev/null || exit 1
  grep -A2 '<string>ui</string>' "$C/state/last-choices.plist" | grep -F '<integer>1</integer>' >/dev/null || exit 1
  [ ! -f "$C/state/curl.log" ] || { echo "macOS UI-only không được gọi curl kiểm sức khỏe" >&2; exit 1; }
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "macOS: chỉ cài UI chọn server=0/ui=1, không kiểm sức khỏe" \
  || fail_case "macOS: chỉ cài UI"

# 13. macOS: sai mật khẩu admin
(
  C="$(make_case_dir macos-wrong-pw)" || exit 1
  echo "pkg-new" > "$C/pkgs/muop-agent-macos-1.2.0-1.pkg"
  printf '%s' "bad-admin-pw" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
    sh "$APPLY_MACOS" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --pkg "$C/pkgs/muop-agent-macos-1.2.0-1.pkg" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "Mật khẩu không đúng" || exit 1
  [ ! -f "$C/state/installer.log" ] || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "bad-admin-pw" || exit 1
) && pass_case "macOS: sai mật khẩu -> failed 'Mật khẩu không đúng'" \
  || fail_case "macOS: sai mật khẩu"

# 14. macOS: health sai phiên bản -> rollback từ --prev-dir (*.pkg)
(
  C="$(make_case_dir macos-rb-prev)" || exit 1
  echo "pkg-new" > "$C/pkgs/muop-agent-macos-1.2.0-1.pkg"
  echo "pkg-old" > "$C/prev/muop-agent-macos-1.1.0-1.pkg"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_PKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="wrong-ver-on-target" \
  MOCK_TARGET_VER="1.2.0-1" \
  MUOP_HEALTH_TIMEOUT=0 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_MACOS" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --pkg "$C/pkgs/muop-agent-macos-1.2.0-1.pkg" \
      --components "server,ui" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "rolledback" "1.2.0-1" "1.1.0-1" || exit 1
  grep -F "muop-agent-macos-1.1.0-1.pkg" "$C/state/installer.log" >/dev/null || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "macOS: health sai phiên bản -> rollback từ --prev-dir -> rolledback" \
  || fail_case "macOS: rollback từ --prev-dir"

# 15. macOS: health sai phiên bản + --prev-dir trống -> tải từ --base-url + SHA256SUMS
(
  C="$(make_case_dir macos-rb-url)" || exit 1
  echo "pkg-new" > "$C/pkgs/muop-agent-macos-1.2.0-1.pkg"
  echo "pkg-old-remote" > "$C/remote/muop-agent-macos-1.1.0-1.pkg"
  write_sha256sums "$C/remote" || exit 1
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_REMOTE_DIR="$C/remote" \
  MOCK_PKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="wrong-ver-on-target" \
  MOCK_TARGET_VER="1.2.0-1" \
  MUOP_HEALTH_TIMEOUT=0 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_MACOS" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --pkg "$C/pkgs/muop-agent-macos-1.2.0-1.pkg" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "rolledback" "1.2.0-1" "1.1.0-1" || exit 1
  grep -F "https://agents.muop.vn/assets/downloads/muop-agent-macos-1.1.0-1.pkg" "$C/state/curl.log" >/dev/null || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "macOS: --prev-dir trống -> rollback từ --base-url + SHA256SUMS" \
  || fail_case "macOS: rollback từ --base-url"

# 16. macOS: rollback cũng hỏng -> failed nêu lệnh curl|sh
(
  C="$(make_case_dir macos-rb-fail)" || exit 1
  echo "pkg-new" > "$C/pkgs/muop-agent-macos-1.2.0-1.pkg"
  echo "pkg-old" > "$C/prev/muop-agent-macos-1.1.0-1.pkg"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_PKG_SERVER_VER="1.1.0-1" \
  MOCK_HEALTH_MODE="always-wrong" \
  MUOP_HEALTH_TIMEOUT=0 MUOP_HEALTH_INTERVAL=0 \
    sh "$APPLY_MACOS" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --pkg "$C/pkgs/muop-agent-macos-1.2.0-1.pkg" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "curl -fsSL https://agents.muop.vn/install.sh | sh" || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "macOS: rollback cũng hỏng -> failed + hướng dẫn curl|sh" \
  || fail_case "macOS: rollback cũng hỏng"

# 17. macOS: khóa chống chạy đôi
(
  C="$(make_case_dir macos-lock)" || exit 1
  echo "pkg-new" > "$C/pkgs/muop-agent-macos-1.2.0-1.pkg"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"
  mkdir -p "$C/run/apply.lock"

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
    sh "$APPLY_MACOS" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --pkg "$C/pkgs/muop-agent-macos-1.2.0-1.pkg" \
      --components "server" || rc=$?

  [ "$rc" -ne 0 ] || exit 1
  check_result_json "$C/run/result.json" "failed" "1.2.0-1" "đang chạy" || exit 1
  [ -d "$C/run/apply.lock" ] || exit 1
  [ ! -f "$C/state/installer.log" ] || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "macOS: khóa chống chạy đôi giữ nguyên lock, ghi failed, xóa pw" \
  || fail_case "macOS: khóa chống chạy đôi"

# 18. Linux: cập nhật UI khi app đang chạy bản cũ -> tắt app cũ, mở lại bản mới với đúng env
(
  C="$(make_case_dir linux-ui-restart)" || exit 1
  echo "ui-new" > "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"
  printf '%s' "$TEST_SECRET" > "$C/state/expected-pass"
  echo "1.1.0-1" > "$C/state/current-ui-ver"

  # Tạo binary UI giả giữ tên sleep (coreutils multicall dựa vào argv[0]) để có /proc/<pid>/exe thật
  mkdir -p "$C/ui" "$C/extra-bin"
  cp /bin/sleep "$C/ui/sleep"
  chmod +x "$C/ui/sleep"
  cat > "$C/fake-ui-launch" <<'EOF'
#!/bin/sh
printf '%s\n' "launched display=${DISPLAY:-} wayland=${WAYLAND_DISPLAY:-}" >> "${MOCK_STATE:?}/ui-launch.log"
EOF
  chmod +x "$C/fake-ui-launch"

  cat > "$C/extra-bin/systemd-run" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
printf '%s\n' "$*" >> "$STATE/systemd-run.log"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --user|--collect|--unit=*) shift ;;
    --setenv=*)
      kv="${1#--setenv=}"
      export "$kv"
      shift
      ;;
    *) break ;;
  esac
done
[ "$#" -gt 0 ] && exec "$@"
EOF
  chmod +x "$C/extra-bin/systemd-run"

  cat > "$C/extra-bin/dpkg-query" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
pkg=""
for a in "$@"; do pkg="$a"; done
case "$pkg" in
  muop-agent-ui)
    [ -f "$STATE/current-ui-ver" ] || exit 1
    tr -d '\r\n' < "$STATE/current-ui-ver"
    ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$C/extra-bin/dpkg-query"

  cat > "$C/extra-bin/apt-get" <<'EOF'
#!/bin/sh
set -eu
STATE="${MOCK_STATE:?}"
printf '%s\n' "$*" >> "$STATE/apt.log"
deb=""
for a in "$@"; do deb="$a"; done
base="$(basename "$deb")"
case "$base" in
  muop-agent-ui_*.deb)
    rest="${base#muop-agent-ui_}"
    ver="${rest%_*.deb}"
    printf '%s\n' "$ver" > "$STATE/current-ui-ver"
    ;;
esac
echo "Setting up $base ..."
exit 0
EOF
  chmod +x "$C/extra-bin/apt-get"

  DISPLAY=":99" WAYLAND_DISPLAY="wayland-99" "$C/ui/sleep" 30 >/dev/null 2>&1 &
  OLD_UI_PID=$!
  sleep 0.1
  kill -0 "$OLD_UI_PID" 2>/dev/null || exit 1

  # Thay thế binary trên đĩa để exe của tiến trình đang chạy thành "(deleted)"
  rm -f "$C/ui/sleep"
  cp /bin/sleep "$C/ui/sleep"
  chmod +x "$C/ui/sleep"

  rc=0
  PATH="$C/extra-bin:$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MUOP_UI_BIN="$C/ui/sleep" \
  MUOP_UI_LAUNCH="$C/fake-ui-launch" \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --ui "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb" \
      --components "ui" || rc=$?

  if kill -0 "$OLD_UI_PID" 2>/dev/null; then
    kill -KILL "$OLD_UI_PID" 2>/dev/null || true
    echo "UI cũ chưa bị tắt!" >&2
    exit 1
  fi
  [ "$rc" -eq 0 ] || exit 1
  check_result_json "$C/run/result.json" "success" "1.2.0-1" "" || exit 1
  [ -f "$C/state/ui-launch.log" ] || exit 1
  grep -F "display=:99" "$C/state/ui-launch.log" >/dev/null || exit 1
  grep -F "wayland=wayland-99" "$C/state/ui-launch.log" >/dev/null || exit 1
  check_no_secret_leak "$C/run/pw" "$C/run/apply.log" "$C/run/result.json" "$C/state" "$TEST_SECRET" || exit 1
) && pass_case "Linux: cập nhật UI khi app đang mở -> tắt bản cũ, mở lại bản mới" \
  || fail_case "Linux: tắt/mở lại UI khi cập nhật"

# 19. Linux: cập nhật UI khi app đang chạy đúng bản (không deleted, không đổi version) -> không tắt/mở lại
(
  C="$(make_case_dir linux-ui-same)" || exit 1
  echo "ui-same" > "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb"
  printf '%s' "$TEST_SECRET" > "$C/run/pw"
  printf '%s' "$TEST_SECRET" > "$C/state/expected-pass"

  mkdir -p "$C/ui"
  cp /bin/sleep "$C/ui/sleep"
  chmod +x "$C/ui/sleep"
  cat > "$C/fake-ui-launch" <<'EOF'
#!/bin/sh
echo "should-not-launch" >> "${MOCK_STATE:?}/ui-launch.log"
EOF
  chmod +x "$C/fake-ui-launch"

  "$C/ui/sleep" 30 >/dev/null 2>&1 &
  UI_PID=$!
  sleep 0.1
  kill -0 "$UI_PID" 2>/dev/null || exit 1

  rc=0
  PATH="$MOCK_BIN:$PATH" \
  MOCK_STATE="$C/state" \
  MOCK_DPKG_UI_VER="1.2.0-1" \
  MUOP_UI_BIN="$C/ui/sleep" \
  MUOP_UI_LAUNCH="$C/fake-ui-launch" \
    sh "$APPLY_LINUX" \
      --result-file "$C/run/result.json" \
      --log-file "$C/run/apply.log" \
      --prev-dir "$C/prev" \
      --target-version "1.2.0-1" \
      --base-url "https://agents.muop.vn" \
      --health-url "http://127.0.0.1:8787/health" \
      --password-file "$C/run/pw" \
      --ui "$C/pkgs/muop-agent-ui_1.2.0-1_amd64.deb" \
      --components "ui" || rc=$?

  alive=0
  kill -0 "$UI_PID" 2>/dev/null && alive=1
  kill -KILL "$UI_PID" 2>/dev/null || true
  [ "$rc" -eq 0 ] || exit 1
  [ "$alive" -eq 1 ] || exit 1
  [ ! -f "$C/state/ui-launch.log" ] || exit 1
  check_result_json "$C/run/result.json" "success" "1.2.0-1" "" || exit 1
) && pass_case "Linux: UI đang chạy đúng bản -> giữ nguyên, không khởi động lại" \
  || fail_case "Linux: giữ nguyên UI khi đúng bản"

echo ""
echo "Tổng kết: $PASS_COUNT pass, $FAIL_COUNT fail"
[ "$FAIL_COUNT" -eq 0 ]
