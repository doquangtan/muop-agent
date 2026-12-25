#!/bin/sh
# Script cài đặt cập nhật OTA tách rời cho Mướp Agent trên macOS.
# Được server Rust sao chép ra ngoài và chạy tách rời (launchctl submit) vì
# scripts/server/preinstall của .pkg sẽ bootout LaunchAgent và pkill server.
#
# Hợp đồng gọi:
#   sh apply.sh --result-file F --log-file F --prev-dir D --target-version V \
#     --base-url U --health-url URL --password-file F \
#     --pkg <pkg> [--components server,ui]
set -eu

RESULT_FILE=""
LOG_FILE=""
PREV_DIR=""
TARGET_VERSION=""
BASE_URL=""
HEALTH_URL=""
PASSWORD_FILE=""
PKG_PATH=""
COMPONENTS=""

SUDO_PASS=""
AUTH_MODE=""
WANT_SERVER=0
WANT_UI=0

RESULT_WRITTEN=0
LOCK_ACQUIRED=0
LOCK_DIR=""
TMP_DIR=""
EXIT_REASON=""
HEALTH_LAST_SEEN=""

HEALTH_TIMEOUT="${MUOP_HEALTH_TIMEOUT:-90}"
HEALTH_INTERVAL="${MUOP_HEALTH_INTERVAL:-2}"
CR_CHAR="$(printf '\r')"

# ---------------------------------------------------------------------------
# Che mật khẩu, escape JSON, ghi log & kết quả nguyên tử
# ---------------------------------------------------------------------------
redact_secret() {
  _text="$1"
  if [ -z "$SUDO_PASS" ]; then
    printf '%s' "$_text"
    return 0
  fi
  _res=""
  while :; do
    case "$_text" in
      *"$SUDO_PASS"*)
        _prefix="${_text%%"$SUDO_PASS"*}"
        _res="${_res}${_prefix}[REDACTED]"
        _text="${_text#*"$SUDO_PASS"}"
        ;;
      *)
        _res="${_res}${_text}"
        break
        ;;
    esac
  done
  printf '%s' "$_res"
}

json_escape() {
  _s="$1"
  _out=""
  while [ -n "$_s" ]; do
    case "$_s" in
      \\*)
        _out="${_out}\\\\"
        _s="${_s#\\}"
        ;;
      \"*)
        _out="${_out}\\\""
        _s="${_s#\"}"
        ;;
      "	"*)
        _out="${_out}\\t"
        _s="${_s#	}"
        ;;
      "$CR_CHAR"*)
        _out="${_out}\\r"
        _s="${_s#"$CR_CHAR"}"
        ;;
      "
"*)
        _out="${_out}\\n"
        _s="${_s#
}"
        ;;
      *)
        _c="${_s%"${_s#?}"}"
        _out="${_out}${_c}"
        _s="${_s#?}"
        ;;
    esac
  done
  printf '%s' "$_out"
}

log_msg() {
  _ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo 'unknown-time')"
  _safe="$(redact_secret "$1")"
  if [ -n "$LOG_FILE" ]; then
    _ldir="$(dirname "$LOG_FILE")"
    mkdir -p "$_ldir" 2>/dev/null || true
    printf '[%s] %s\n' "$_ts" "$_safe" >> "$LOG_FILE" 2>/dev/null || true
  else
    printf '[%s] %s\n' "$_ts" "$_safe" >&2
  fi
}

log_file_content() {
  _f="$1"
  [ -f "$_f" ] || return 0
  while IFS= read -r _line || [ -n "$_line" ]; do
    log_msg "  | $_line"
  done < "$_f"
}

write_result() {
  _status="$1"
  _err="$2"
  [ -n "$RESULT_FILE" ] || return 0
  _rdir="$(dirname "$RESULT_FILE")"
  mkdir -p "$_rdir" 2>/dev/null || true
  _finished="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  _safe_err="$(redact_secret "$_err")"
  _j_status="$(json_escape "$_status")"
  _j_ver="$(json_escape "$TARGET_VERSION")"
  _j_err="$(json_escape "$_safe_err")"
  _j_fin="$(json_escape "$_finished")"
  _tmp="${RESULT_FILE}.tmp.$$"
  printf '{"status":"%s","version":"%s","error":"%s","finishedAt":"%s"}\n' \
    "$_j_status" "$_j_ver" "$_j_err" "$_j_fin" > "$_tmp"
  mv -f "$_tmp" "$RESULT_FILE"
  RESULT_WRITTEN=1
}

fail_and_exit() {
  _msg="$1"
  EXIT_REASON="$_msg"
  log_msg "ERROR: $_msg"
  write_result "failed" "$_msg"
  exit 1
}

on_signal() {
  _sig="$1"
  EXIT_REASON="Tiến trình cập nhật bị ngắt đột ngột (tín hiệu $_sig)"
  exit 130
}

on_exit() {
  _rc=$?
  # Đảm bảo file mật khẩu luôn bị xóa dù thoát ở nhánh nào
  if [ -n "$PASSWORD_FILE" ] && [ -e "$PASSWORD_FILE" ]; then
    rm -f "$PASSWORD_FILE" 2>/dev/null || true
  fi
  if [ "$RESULT_WRITTEN" = 0 ] && [ -n "$RESULT_FILE" ]; then
    if [ "$_rc" -eq 0 ]; then
      write_result "success" ""
    else
      _msg="${EXIT_REASON:-Lỗi không xác định khi cài đặt bản cập nhật (mã thoát $_rc)}"
      log_msg "ERROR: $_msg"
      write_result "failed" "$_msg"
    fi
  fi
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR" 2>/dev/null || true
  fi
  if [ "$LOCK_ACQUIRED" = 1 ] && [ -n "$LOCK_DIR" ]; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
  fi
}

trap 'on_exit' EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP

# ---------------------------------------------------------------------------
# Đọc tham số dòng lệnh
# ---------------------------------------------------------------------------
while [ "$#" -gt 0 ]; do
  case "$1" in
    --result-file)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --result-file"; exit 2; }
      RESULT_FILE="$2"; shift 2 ;;
    --log-file)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --log-file"; exit 2; }
      LOG_FILE="$2"; shift 2 ;;
    --prev-dir)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --prev-dir"; exit 2; }
      PREV_DIR="$2"; shift 2 ;;
    --target-version)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --target-version"; exit 2; }
      TARGET_VERSION="$2"; shift 2 ;;
    --base-url)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --base-url"; exit 2; }
      BASE_URL="${2%/}"; shift 2 ;;
    --health-url)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --health-url"; exit 2; }
      HEALTH_URL="$2"; shift 2 ;;
    --password-file)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --password-file"; exit 2; }
      PASSWORD_FILE="$2"; shift 2 ;;
    --pkg)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --pkg"; exit 2; }
      PKG_PATH="$2"; shift 2 ;;
    --server|--ui)
      # Tham số dành cho Linux, bỏ qua nếu được truyền
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho $1"; exit 2; }
      shift 2 ;;
    --components)
      [ "$#" -ge 2 ] || { EXIT_REASON="Thiếu giá trị cho --components"; exit 2; }
      COMPONENTS="$2"; shift 2 ;;
    *)
      EXIT_REASON="Tham số không hợp lệ: $1"
      exit 2 ;;
  esac
done

# Đọc mật khẩu từ --password-file rồi XÓA file ngay lập tức
if [ -n "$PASSWORD_FILE" ]; then
  if [ -f "$PASSWORD_FILE" ]; then
    IFS= read -r SUDO_PASS < "$PASSWORD_FILE" || true
  fi
  rm -f "$PASSWORD_FILE" 2>/dev/null || true
fi

if [ -z "$RESULT_FILE" ]; then
  log_msg "ERROR: Thiếu tham số bắt buộc --result-file"
  exit 2
fi

log_msg "=== Bắt đầu áp dụng bản cập nhật macOS (target=${TARGET_VERSION:-n/a}, components=${COMPONENTS:-auto}) ==="

# Kiểm tra khóa chống chạy đôi (mkdir nguyên tử trong cùng thư mục với result-file)
RESULT_DIR="$(dirname "$RESULT_FILE")"
mkdir -p "$RESULT_DIR"
LOCK_DIR="$RESULT_DIR/apply.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  fail_and_exit "Đang có tiến trình cập nhật khác đang chạy"
fi
LOCK_ACQUIRED=1
printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/muop-apply.XXXXXX")"
chmod 700 "$TMP_DIR" 2>/dev/null || true

# Phân tích danh sách thành phần cần cài
if [ -n "$COMPONENTS" ]; then
  _old_ifs="$IFS"
  IFS=','
  for _comp in $COMPONENTS; do
    _comp="$(printf '%s' "$_comp" | tr -d ' \t\r\n')"
    case "$_comp" in
      server) WANT_SERVER=1 ;;
      ui) WANT_UI=1 ;;
      "") ;;
      *)
        IFS="$_old_ifs"
        fail_and_exit "Thành phần không hợp lệ: $_comp"
        ;;
    esac
  done
  IFS="$_old_ifs"
else
  WANT_SERVER=1
  WANT_UI=1
fi

if [ "$WANT_SERVER" = 0 ] && [ "$WANT_UI" = 0 ]; then
  fail_and_exit "Không có thành phần nào được chọn để cập nhật"
fi

if [ -z "$TARGET_VERSION" ]; then
  fail_and_exit "Thiếu tham số bắt buộc --target-version"
fi

if [ "$WANT_SERVER" = 1 ] && [ -z "$HEALTH_URL" ]; then
  fail_and_exit "Thiếu tham số bắt buộc --health-url cho thành phần máy chủ"
fi

if [ -z "$PKG_PATH" ] || [ ! -f "$PKG_PATH" ] || [ ! -r "$PKG_PATH" ]; then
  fail_and_exit "Không tìm thấy hoặc không đọc được gói cài đặt macOS: ${PKG_PATH:-rỗng}"
fi

# ---------------------------------------------------------------------------
# Quản trị quyền admin / sudo
# ---------------------------------------------------------------------------
run_priv() {
  _cmd_out="$TMP_DIR/priv.$$.out"
  _rc=0
  if [ "$AUTH_MODE" = "root" ]; then
    "$@" >"$_cmd_out" 2>&1 || _rc=$?
  elif [ "$AUTH_MODE" = "sudo_n" ]; then
    sudo -n "$@" >"$_cmd_out" 2>&1 || _rc=$?
  else
    # printf là shell builtin: mật khẩu chỉ đi qua stdin pipe, không qua argv/env
    printf '%s\n' "$SUDO_PASS" | sudo -S -p '' "$@" >"$_cmd_out" 2>&1 || _rc=$?
  fi
  if [ -f "$_cmd_out" ]; then
    log_file_content "$_cmd_out"
    rm -f "$_cmd_out"
  fi
  return "$_rc"
}

init_auth() {
  if [ "$(id -u)" -eq 0 ]; then
    AUTH_MODE="root"
    log_msg "Đang chạy với quyền root."
    return 0
  fi
  if ! command -v sudo >/dev/null 2>&1; then
    fail_and_exit "Không tìm thấy lệnh sudo để nâng quyền cài đặt"
  fi
  if sudo -n true >/dev/null 2>&1; then
    AUTH_MODE="sudo_n"
    log_msg "Dùng sudo không cần mật khẩu (sudo -n)."
    return 0
  fi
  if [ -z "$SUDO_PASS" ]; then
    fail_and_exit "Mật khẩu không đúng"
  fi
  AUTH_MODE="sudo_s"
  if ! run_priv true; then
    fail_and_exit "Mật khẩu không đúng"
  fi
  log_msg "Xác thực sudo bằng mật khẩu admin thành công."
  return 0
}

# ---------------------------------------------------------------------------
# Hàm hỗ trợ cài .pkg, kiểm LaunchAgent, sức khỏe và rollback
# ---------------------------------------------------------------------------
get_installed_pkg_version() {
  _id="$1"
  command -v pkgutil >/dev/null 2>&1 || return 0
  pkgutil --pkg-info "$_id" 2>/dev/null | sed -n 's/^version: //p' | head -n 1 | tr -d ' \t\r\n' || true
}

write_choices_plist() {
  _plist="$1"
  cat > "$_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
  <dict>
    <key>choiceIdentifier</key><string>server</string>
    <key>choiceAttribute</key><string>selected</string>
    <key>attributeSetting</key><integer>${WANT_SERVER}</integer>
  </dict>
  <dict>
    <key>choiceIdentifier</key><string>ui</string>
    <key>choiceAttribute</key><string>selected</string>
    <key>attributeSetting</key><integer>${WANT_UI}</integer>
  </dict>
</array>
</plist>
PLIST
}

check_launch_agent() {
  # postinstall lo bootstrap LaunchAgent; kiểm tra trạng thái sau cài đặt, không gỡ thành phần khác
  command -v launchctl >/dev/null 2>&1 || return 0
  _uid="$(id -u)"
  if [ "$_uid" -eq 0 ]; then
    _cuser="$(stat -f %Su /dev/console 2>/dev/null || true)"
    if [ -n "$_cuser" ] && [ "$_cuser" != "root" ]; then
      _uid="$(id -u "$_cuser" 2>/dev/null || echo 0)"
    fi
  fi
  [ "$_uid" -gt 0 ] || return 0
  if launchctl print "gui/$_uid/vn.muop.agent-server" >/dev/null 2>&1; then
    log_msg "LaunchAgent vn.muop.agent-server đã bootstrap (gui/$_uid)."
  else
    log_msg "LaunchAgent vn.muop.agent-server chưa thấy trên gui/$_uid; thử bootstrap dự phòng."
    if [ -f /Library/LaunchAgents/vn.muop.agent-server.plist ]; then
      launchctl bootstrap "gui/$_uid" /Library/LaunchAgents/vn.muop.agent-server.plist >/dev/null 2>&1 || true
    fi
  fi
}

install_pkg_file() {
  _pkg="$1"
  _plist="$2"
  log_msg "Đang cài gói macOS: $_pkg (server=$WANT_SERVER, ui=$WANT_UI)"
  if ! command -v installer >/dev/null 2>&1; then
    log_msg "ERROR: Không tìm thấy lệnh installer"
    return 1
  fi
  run_priv installer -pkg "$_pkg" -target / -applyChoiceChangesXML "$_plist"
}

extract_server_version() {
  printf '%s' "$1" | tr '\r\n' '  ' | \
    sed -n 's/.*"serverVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | \
    tr -d ' \t\r\n'
}

wait_for_health() {
  _expected="$(printf '%s' "$1" | tr -d ' \t\r\n')"
  _start="$(date +%s)"
  _deadline=$(( _start + HEALTH_TIMEOUT ))
  _attempt=0
  HEALTH_LAST_SEEN=""
  log_msg "Kiểm tra sức khỏe tại $HEALTH_URL (mong đợi serverVersion=${_expected:-bất kỳ}, tối đa ${HEALTH_TIMEOUT}s)..."
  while :; do
    _attempt=$(( _attempt + 1 ))
    _body="$(curl -fsS --max-time 3 "$HEALTH_URL" 2>/dev/null || true)"
    if [ -n "$_body" ]; then
      if [ -z "$_expected" ]; then
        log_msg "Kiểm tra sức khỏe thành công (lần $_attempt)."
        return 0
      fi
      _got="$(extract_server_version "$_body")"
      HEALTH_LAST_SEEN="$_got"
      if [ -n "$_got" ] && [ "$_got" = "$_expected" ]; then
        log_msg "Kiểm tra sức khỏe thành công (lần $_attempt): serverVersion=$_got"
        return 0
      fi
      log_msg "Kiểm tra sức khỏe lần $_attempt: serverVersion='$_got' (mong đợi '$_expected')"
    else
      log_msg "Kiểm tra sức khỏe lần $_attempt: không nhận được phản hồi từ $HEALTH_URL"
    fi
    _now="$(date +%s)"
    if [ "$_now" -ge "$_deadline" ]; then
      break
    fi
    sleep "$HEALTH_INTERVAL"
  done
  return 1
}

find_latest_match() {
  _dir="$1"
  _pat="$2"
  [ -n "$_dir" ] && [ -d "$_dir" ] || return 0
  _best=""
  # shellcheck disable=SC2231
  for _f in "$_dir"/$_pat; do
    if [ -f "$_f" ] && [ -r "$_f" ]; then
      _best="$_f"
    fi
  done
  printf '%s' "$_best"
}

version_from_pkg_name() {
  _b="$(basename "$1")"
  _rest="${_b#muop-agent-macos-}"
  if [ "$_rest" = "$_b" ]; then
    return 0
  fi
  printf '%s' "${_rest%.pkg}"
}

verify_sha256() {
  _dir="$1"
  _fname="$2"
  _sums="$_dir/SHA256SUMS"
  [ -f "$_sums" ] || return 1
  _expected="$(awk -v f="$_fname" '{ name=$2; sub(/^\*/, "", name); if (name == f) { print $1; exit } }' "$_sums")"
  if [ -z "$_expected" ]; then
    log_msg "Không tìm thấy checksum của $_fname trong SHA256SUMS"
    return 1
  fi
  if command -v shasum >/dev/null 2>&1; then
    _actual="$(shasum -a 256 "$_dir/$_fname" | awk '{print $1}')"
  elif command -v sha256sum >/dev/null 2>&1; then
    _actual="$(sha256sum "$_dir/$_fname" | awk '{print $1}')"
  else
    log_msg "Không có công cụ shasum hoặc sha256sum"
    return 1
  fi
  if [ "$_actual" != "$_expected" ]; then
    log_msg "Sai SHA-256 cho $_fname (nhận=$_actual, mong đợi=$_expected)"
    return 1
  fi
  log_msg "Xác minh SHA-256 hợp lệ: $_fname"
  return 0
}

manual_install_hint() {
  if [ -n "$BASE_URL" ]; then
    printf 'curl -fsSL %s/install.sh | sh' "$BASE_URL"
  else
    printf 'curl -fsSL <base-url>/install.sh | sh'
  fi
}

download_prev_pkg() {
  _ver="$1"
  _rb_dir="$2"
  [ -n "$BASE_URL" ] || { log_msg "Không có --base-url để tải gói bản cũ"; return 1; }
  [ -n "$_ver" ] || { log_msg "Không rõ phiên bản cũ để tải về"; return 1; }
  _fname="muop-agent-macos-${_ver}.pkg"
  _dl_base="${BASE_URL}/assets/downloads"
  if [ ! -f "$_rb_dir/SHA256SUMS" ]; then
    log_msg "Tải SHA256SUMS từ $_dl_base/SHA256SUMS"
    if ! curl -fsSL --max-time 30 -o "$_rb_dir/SHA256SUMS" "$_dl_base/SHA256SUMS"; then
      log_msg "Không tải được SHA256SUMS từ $_dl_base/SHA256SUMS"
      return 1
    fi
  fi
  log_msg "Tải gói cũ $_fname từ $_dl_base/$_fname"
  if ! curl -fsSL --max-time 180 -o "$_rb_dir/$_fname" "$_dl_base/$_fname"; then
    log_msg "Không tải được $_fname"
    return 1
  fi
  if ! verify_sha256 "$_rb_dir" "$_fname"; then
    rm -f "$_rb_dir/$_fname"
    return 1
  fi
  printf '%s' "$_rb_dir/$_fname"
  return 0
}

do_rollback() {
  _reason="$1"
  log_msg "Bắt đầu ROLLBACK vì: $_reason"
  _rb_dir="$TMP_DIR/rollback"
  mkdir -p "$_rb_dir"

  _rb_pkg="$(find_latest_match "$PREV_DIR" "*.pkg")"
  if [ -n "$_rb_pkg" ]; then
    log_msg "Tìm thấy gói .pkg cũ trong --prev-dir: $_rb_pkg"
  else
    _prev_ver="${PREV_SERVER_VERSION:-$PREV_UI_VERSION}"
    log_msg "Không có .pkg trong --prev-dir, thử tải từ --base-url (phiên bản cũ: ${_prev_ver:-không rõ})"
    _rb_pkg="$(download_prev_pkg "$_prev_ver" "$_rb_dir" || true)"
  fi

  if [ -z "$_rb_pkg" ] || [ ! -f "$_rb_pkg" ]; then
    fail_and_exit "${_reason}. Khôi phục thất bại: không tìm thấy hoặc không tải được gói .pkg bản cũ. Cần cài lại thủ công bằng lệnh: $(manual_install_hint)"
  fi

  if ! install_pkg_file "$_rb_pkg" "$CHOICES_PLIST"; then
    fail_and_exit "${_reason}. Khôi phục thất bại khi cài lại gói .pkg bản cũ. Cần cài lại thủ công bằng lệnh: $(manual_install_hint)"
  fi

  _rb_expected="$PREV_SERVER_VERSION"
  if [ -z "$_rb_expected" ]; then
    _rb_expected="$(version_from_pkg_name "$_rb_pkg")"
  fi

  if [ "$WANT_SERVER" = 1 ]; then
    check_launch_agent
    if ! wait_for_health "$_rb_expected"; then
      fail_and_exit "${_reason}. Đã cài lại bản cũ (${_rb_expected:-không rõ}) nhưng kiểm tra sức khỏe vẫn thất bại. Cần cài lại thủ công bằng lệnh: $(manual_install_hint)"
    fi
  fi

  _rb_msg="${_reason}. Đã khôi phục thành công về phiên bản ${_rb_expected:-trước đó}."
  log_msg "ROLLBACK THÀNH CÔNG: $_rb_msg"
  write_result "rolledback" "$_rb_msg"
  exit 1
}

# ---------------------------------------------------------------------------
# Luồng chính
# ---------------------------------------------------------------------------
init_auth

PREV_SERVER_VERSION="$(get_installed_pkg_version vn.muop.agents.server)"
PREV_UI_VERSION="$(get_installed_pkg_version vn.muop.agents.ui)"
log_msg "Phiên bản hiện tại trước khi cài: server=${PREV_SERVER_VERSION:-chưa cài}, ui=${PREV_UI_VERSION:-chưa cài}"

CHOICES_PLIST="$TMP_DIR/choices.plist"
write_choices_plist "$CHOICES_PLIST"

if ! install_pkg_file "$PKG_PATH" "$CHOICES_PLIST"; then
  do_rollback "Cài đặt gói macOS phiên bản $TARGET_VERSION thất bại"
fi

if [ "$WANT_SERVER" = 1 ]; then
  check_launch_agent
  if ! wait_for_health "$TARGET_VERSION"; then
    if [ -n "$HEALTH_LAST_SEEN" ]; then
      do_rollback "Máy chủ báo phiên bản '$HEALTH_LAST_SEEN' thay vì '$TARGET_VERSION' sau ${HEALTH_TIMEOUT}s"
    else
      do_rollback "Máy chủ không phản hồi kiểm tra sức khỏe tại $HEALTH_URL sau ${HEALTH_TIMEOUT}s"
    fi
  fi
else
  log_msg "Chỉ cập nhật giao diện (ui), bỏ qua kiểm tra sức khỏe máy chủ."
fi

log_msg "=== Cập nhật macOS thành công lên phiên bản $TARGET_VERSION ==="
write_result "success" ""
exit 0
