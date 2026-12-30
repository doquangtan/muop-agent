#!/usr/bin/env python3
"""Kiểm chứng tương đương: agy chạy trong sandbox bwrap của một tài khoản so với yêu cầu của agy ngoài.

Chạy (thư viện chuẩn, không cần cài gì thêm):

    python3 -I server/scripts/test_agy_sandbox_parity.py --account sb-xxxxxxxxxxxx
    python3 -I server/scripts/test_agy_sandbox_parity.py --account sb-xxxxxxxxxxxx --live-chat

Tùy chọn:
    --account <sb-id>      Bắt buộc. Id tài khoản sandbox (`sb-` + 12 ký tự hex).
    --server <url>         Mặc định http://127.0.0.1:8787.
    --live-chat            Gửi một lượt agy thật (TỐN QUOTA). Mặc định bỏ qua mục (6).

Ý nghĩa kết quả mỗi mục:
    PASS  đạt yêu cầu.
    FAIL  không đạt; dòng sau dấu `:` nêu lý do. Mã thoát khác 0.
    SKIP  chưa đủ điều kiện để kiểm (ví dụ chưa đăng nhập, hub chưa chạy, chưa bật --live-chat).
          SKIP không làm mã thoát khác 0, nhưng phải đọc lý do.

Ràng buộc của script:
    - Không kill, không ngắt, không sửa tiến trình nào.
    - Không đọc nội dung ~/.ssh hay ~/.git-credentials; chỉ kiểm sự tồn tại.
    - Không in token, email hay nội dung khóa. Mọi chuỗi in ra đều đi qua `redact()`.
    - Mục (6) tạo thư mục tạm và xóa khi xong; đây là thư mục duy nhất script ghi.
      Lượt chat thật vẫn tạo một conversation trong dữ liệu của server (xem docs/handoff/8.31).
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

DEFAULT_SERVER = "http://127.0.0.1:8787"
ACCOUNT_RE = re.compile(r"^sb-[0-9a-f]{12}$")
EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+")
SECRET_CHECK_RE = re.compile(r"TOKEN|KEY|SECRET", re.IGNORECASE)
DROP_ENV_RE = re.compile(r"TOKEN|KEY|SECRET|PASSWORD|PASSWD|CREDENTIAL", re.IGNORECASE)
HUB_CSRF_ENV = "ANTIGRAVITY_SERVER_CSRF_TOKEN"
TOOLS = ("flutter", "dart", "cargo", "node", "npm", "go", "git", "gh")
CACHE_REL_DIRS = (
    ("pub_cache", ".pub-cache"),
    ("cargo_registry", ".cargo/registry"),
    ("flutter_cache", "flutter/bin/cache"),
)
TOOLCHAIN_ENV_VARS = (
    "PUB_CACHE",
    "FLUTTER_ROOT",
    "CARGO_HOME",
    "RUSTUP_HOME",
    "GOPATH",
    "GOROOT",
    "NVM_DIR",
    "NVM_BIN",
    "ANDROID_HOME",
    "ANDROID_SDK_ROOT",
    "JAVA_HOME",
    "GRADLE_USER_HOME",
    "XDG_CACHE_HOME",
    "XDG_CONFIG_HOME",
)
SAFE_ENV = {"HOME", "PATH", "LANG", "LC_ALL", "MUOP_AGY_HOST", "AGY_ENABLE_HUB"}
PROBE_PASS_ENV = SAFE_ENV | set(TOOLCHAIN_ENV_VARS) | {
    "MUOP_AGY_ACCOUNT",
    "XDG_DATA_HOME",
    "TERM",
    "TMPDIR",
    "USER",
    "LOGNAME",
    "SHELL",
}
PROBE_NAMES = {
    "5a": "công cụ trong sandbox khớp máy chủ",
    "5b": "~/.ssh và ~/.git-credentials khớp cờ chia sẻ",
    "5c": "thư mục uploads hiển thị trong sandbox",
    "5e": "ghi cache/toolchain và project tạm",
    "5f": "cargo new và cargo test trong /tmp",
    "5g": "chặn ghi /usr",
    "5h": "biến toolchain và lọc bí mật",
}
BWRAP_ONE_ARG_FLAGS = {
    "--args", "--argv0", "--userns", "--userns2", "--pidns",
    "--uid", "--gid", "--hostname", "--chdir", "--unsetenv",
    "--lock-file", "--sync-fd", "--remount-ro", "--overlay-src",
    "--tmp-overlay", "--ro-overlay", "--exec-label", "--file-label",
    "--proc", "--dev", "--tmpfs", "--mqueue", "--dir",
    "--seccomp", "--add-seccomp-fd", "--block-fd", "--userns-block-fd",
    "--info-fd", "--json-status-fd", "--cap-add", "--cap-drop",
    "--perms", "--size",
}
BWRAP_TWO_ARG_FLAGS = {
    "--bind", "--bind-try", "--dev-bind", "--dev-bind-try",
    "--ro-bind", "--ro-bind-try", "--bind-fd", "--ro-bind-fd",
    "--file", "--bind-data", "--ro-bind-data", "--symlink",
    "--setenv", "--chmod",
}
BWRAP_THREE_ARG_FLAGS = {"--overlay"}
LIVE_TIMEOUT_S = 420
LIVE_POLL_S = 3

# Không dùng ProxyHandler mặc định: biến môi trường proxy không được đi qua server cục bộ.
_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def redact(text):
    """Che email (nếu server lỡ đưa vào chuỗi lỗi) trước khi in."""
    return EMAIL_RE.sub("<email>", str(text))


class Report:
    def __init__(self):
        self.rows = []

    def record(self, num, name, status, reason=""):
        assert status in ("PASS", "FAIL", "SKIP")
        self.rows.append((num, name, status, reason))
        line = f"[{status}] ({num}) {name}"
        if reason:
            line += f": {redact(reason)}"
        print(line, flush=True)

    def fails(self):
        return [r for r in self.rows if r[2] == "FAIL"]

    def summary(self):
        counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}
        for r in self.rows:
            counts[r[2]] += 1
        print()
        print(f"Tổng: {counts['PASS']} PASS, {counts['FAIL']} FAIL, {counts['SKIP']} SKIP")


class ServerDown(Exception):
    pass


def http(server, method, path, body=None, timeout=30):
    """Gọi REST, trả (status, json|None). Ném ServerDown nếu không kết nối được."""
    url = server.rstrip("/") + path
    data = None
    headers = {"Accept": "application/json"}
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with _OPENER.open(req, timeout=timeout) as resp:
            raw = resp.read()
            status = resp.status
    except urllib.error.HTTPError as e:
        raw = e.read()
        status = e.code
    except (urllib.error.URLError, OSError) as e:
        raise ServerDown(str(e))
    try:
        return status, json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return status, None


def find_daemon_env(bwrap_pid=None, server_port=None):
    """Đọc PATH và biến toolchain từ /proc/<daemon>/environ (không đọc biến bí mật)."""
    wanted = {"PATH"} | set(TOOLCHAIN_ENV_VARS)
    if bwrap_pid is not None and os.path.isdir("/proc"):
        pid = bwrap_pid
        while pid > 1:
            proc_dir = f"/proc/{pid}"
            try:
                with open(f"{proc_dir}/status", "r", encoding="utf-8", errors="replace") as f:
                    parent = next(ln for ln in f if ln.startswith("PPid:"))
                pid = int(parent.split()[1])
                if os.path.basename(os.readlink(f"/proc/{pid}/exe")) == "muop-agent-server":
                    return _read_proc_subset(f"/proc/{pid}/environ", wanted), f"daemon pid {pid}"
            except (OSError, StopIteration, ValueError):
                break
    if server_port == 8787 and os.path.isdir("/proc"):
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            try:
                if os.stat(f"/proc/{entry}").st_uid != os.getuid():
                    continue
                if os.path.basename(os.readlink(f"/proc/{entry}/exe")) == "muop-agent-server":
                    return _read_proc_subset(f"/proc/{entry}/environ", wanted), f"daemon pid {entry}"
            except OSError:
                continue
    return {k: v for k, v in os.environ.items() if k in wanted and not DROP_ENV_RE.search(k)}, "env hiện tại"


def _read_proc_subset(environ_path, keys):
    out = {}
    with open(environ_path, "rb") as f:
        for part in f.read().split(b"\0"):
            if b"=" not in part:
                continue
            k, _, v = part.partition(b"=")
            key = k.decode("utf-8", "replace")
            if key in keys and not DROP_ENV_RE.search(key):
                out[key] = v.decode("utf-8", "replace")
    return out


def host_toolchain_bins(host_home):
    dirs = []
    for rel in ("flutter/bin", ".cargo/bin", "go/bin", ".pub-cache/bin", ".local/bin"):
        candidate = os.path.join(host_home, rel)
        if os.path.isdir(candidate):
            dirs.append(candidate)
    nvm_versions = os.path.join(host_home, ".nvm", "versions", "node")
    if os.path.isdir(nvm_versions):
        try:
            entries = sorted(os.listdir(nvm_versions), reverse=True)
        except OSError:
            entries = []
        for entry in entries:
            bin_dir = os.path.join(nvm_versions, entry, "bin")
            if os.path.isdir(bin_dir):
                dirs.append(bin_dir)
    return dirs


def find_bwrap_for_account(account_id):
    """Trả (pid, argv, safe_env, all_env_keys, nonempty_env_keys, is_hub) của tiến trình bwrap của tài khoản.

    Đọc `/proc/<pid>/cmdline` và `/proc/<pid>/environ` của chính người dùng này; không gửi tín hiệu.
    """
    if not os.path.isdir("/proc"):
        return None, "không có /proc (không phải Linux)"
    needle = re.compile(r"/agy-sandboxes/" + re.escape(account_id) + r"(/|$)")
    candidates = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            if os.stat(f"/proc/{entry}").st_uid != os.getuid():
                continue
            with open(f"/proc/{entry}/cmdline", "rb") as f:
                parts = f.read().split(b"\0")
        except OSError:
            continue
        argv = [p.decode("utf-8", "replace") for p in parts if p]
        if not argv or os.path.basename(argv[0]) != "bwrap":
            continue
        if not any(needle.search(a) for a in argv):
            continue
        if "--" not in argv:
            continue
        candidates.append((int(entry), argv))
    if not candidates:
        return None, "không có tiến trình bwrap của tài khoản (hub chưa chạy?)"

    def is_hub(argv):
        tail = argv[argv.index("--") + 1 :]
        return "--hub" in tail

    candidates.sort(key=lambda c: (not is_hub(c[1]), c[0]))
    pid, argv = candidates[0]
    try:
        with open(f"/proc/{pid}/environ", "rb") as f:
            env_parts = f.read().split(b"\0")
    except OSError as e:
        return None, f"không đọc được environ của bwrap (pid {pid}): {e.strerror}"
    safe_env = {}
    all_keys = set()
    nonempty_keys = set()
    for part in env_parts:
        if b"=" not in part:
            continue
        k, _, v = part.partition(b"=")
        key = k.decode("utf-8", "replace")
        val = v.decode("utf-8", "replace")
        all_keys.add(key)
        if val:
            nonempty_keys.add(key)
        if DROP_ENV_RE.search(key):
            # Không cần biến bí mật để kiểm công cụ; không đưa qua tiến trình con.
            continue
        if key in PROBE_PASS_ENV:
            safe_env[key] = val
    return (pid, argv, safe_env, all_keys, nonempty_keys, is_hub(argv)), None


def parse_bwrap_head(head, account_id):
    safe_head = [head[0]]
    uploads = None
    profile_home = None
    host_home = None
    argv_setenv_keys = set()
    argv_setenv_nonempty = set()
    expected = ("agy-sandboxes", account_id, "home")
    index = 1
    while index < len(head):
        flag = head[index]
        if flag in BWRAP_TWO_ARG_FLAGS and index + 2 < len(head):
            first, second = head[index + 1], head[index + 2]
            if flag in ("--bind", "--bind-try"):
                parts = tuple(p for p in first.split("/") if p)
                if len(parts) >= 3 and parts[-3:] == expected:
                    profile_home, host_home = first, second
            if flag == "--ro-bind-try" and first == second and first.endswith("/uploads"):
                uploads = first
            if flag == "--setenv":
                argv_setenv_keys.add(first)
                if second:
                    argv_setenv_nonempty.add(first)
                if not DROP_ENV_RE.search(first) and first in (SAFE_ENV | set(TOOLCHAIN_ENV_VARS)):
                    safe_head.extend((flag, first, second))
            else:
                safe_head.extend((flag, first, second))
            index += 3
        elif flag in BWRAP_THREE_ARG_FLAGS and index + 3 < len(head):
            safe_head.extend(head[index : index + 4])
            index += 4
        elif flag in BWRAP_ONE_ARG_FLAGS and index + 1 < len(head):
            safe_head.extend(head[index : index + 2])
            index += 2
        else:
            safe_head.append(flag)
            index += 1
    return safe_head, uploads, profile_home, host_home, argv_setenv_keys, argv_setenv_nonempty


SANDBOX_PROBE = r'''
uploads="$1"
tag="$2"
tmp_proj="$3"
chk_pub="$4"
chk_cargo_reg="$5"
chk_flutter_cache="$6"

cargo_tmp=""
cleanup() {
  if [ -n "$cargo_tmp" ] && [ -d "$cargo_tmp" ]; then
    rm -rf -- "$cargo_tmp" 2>/dev/null || true
  fi
}
trap cleanup EXIT

tool_ver_arg() {
  case "$1" in
    go) printf 'version' ;;
    *) printf '%s' '--version' ;;
  esac
}

for tool in flutter dart cargo node npm go git gh; do
  if command -v "$tool" >/dev/null 2>&1; then
    varg=$(tool_ver_arg "$tool")
    if "$tool" "$varg" </dev/null >/dev/null 2>&1; then
      printf 'TOOL %s ok\n' "$tool"
    else
      printf 'TOOL %s ver_fail\n' "$tool"
    fi
  else
    printf 'TOOL %s missing\n' "$tool"
  fi
done

if [ -e "$HOME/.ssh" ]; then printf 'SSH 1\n'; else printf 'SSH 0\n'; fi
if [ -e "$HOME/.git-credentials" ] || [ -e "$HOME/.config/git" ]; then printf 'GIT 1\n'; else printf 'GIT 0\n'; fi
if [ -n "$uploads" ] && [ -d "$uploads" ] && [ -r "$uploads" ]; then printf 'UPLOADS 1\n'; else printf 'UPLOADS 0\n'; fi

wt_dir_check() {
  label="$1"
  dir="$2"
  f="$dir/.parity_wt_$tag"
  if [ ! -d "$dir" ]; then
    printf 'WRITE %s 0 missing\n' "$label"
    return
  fi
  if [ ! -e "$f" ] && ( : > "$f" ) 2>/dev/null; then
    if rm -f -- "$f" 2>/dev/null && [ ! -e "$f" ]; then
      printf 'WRITE %s 1 ok\n' "$label"
    else
      printf 'WRITE %s 0 rm_failed\n' "$label"
    fi
  else
    rm -f -- "$f" 2>/dev/null || true
    printf 'WRITE %s 0 readonly_or_denied\n' "$label"
  fi
}

if [ "$chk_pub" = "1" ]; then wt_dir_check pub_cache "$HOME/.pub-cache"; fi
if [ "$chk_cargo_reg" = "1" ]; then wt_dir_check cargo_registry "$HOME/.cargo/registry"; fi
if [ "$chk_flutter_cache" = "1" ]; then wt_dir_check flutter_cache "$HOME/flutter/bin/cache"; fi
if [ -n "$tmp_proj" ]; then wt_dir_check project_tmp "$tmp_proj"; fi

if command -v cargo >/dev/null 2>&1; then
  cargo_tmp=$(mktemp -d /tmp/parity-cargo-XXXXXX 2>/dev/null)
  if [ -n "$cargo_tmp" ] && [ -d "$cargo_tmp" ]; then
    if cargo new --vcs none --quiet "$cargo_tmp/crate" </dev/null >/dev/null 2>&1 \
       && (cd "$cargo_tmp/crate" && cargo test --offline --quiet </dev/null >/dev/null 2>&1); then
      printf 'CARGO_TEST ok\n'
    else
      printf 'CARGO_TEST fail\n'
    fi
    rm -rf -- "$cargo_tmp" 2>/dev/null || true
    cargo_tmp=""
  else
    printf 'CARGO_TEST fail\n'
  fi
else
  printf 'CARGO_TEST skip\n'
fi

if [ "$(id -u)" -eq 0 ]; then
  printf 'USR_RO skip_root\n'
else
  usr_f="/usr/.parity_ro_$tag"
  if [ ! -e "$usr_f" ] && ( : > "$usr_f" ) 2>/dev/null; then
    rm -f -- "$usr_f" 2>/dev/null || true
    printf 'USR_RO writable\n'
  else
    printf 'USR_RO blocked\n'
  fi
fi

if command -v env >/dev/null 2>&1; then
  env 2>/dev/null | while IFS='=' read -r k v; do
    case "$k" in
      ''|[0-9]*|*[!A-Za-z0-9_]*) ;;
      *)
        if [ -n "$v" ]; then
          printf 'ENVKEY %s 1\n' "$k"
        else
          printf 'ENVKEY %s 0\n' "$k"
        fi
        ;;
    esac
  done
fi
'''


def run_sandbox_probe(safe_head, env, uploads, tag, tmp_proj, cache_flags):
    probe_head = safe_head + ["--bind", tmp_proj, tmp_proj]
    probe_args = [
        uploads or "",
        tag,
        tmp_proj,
        cache_flags["pub_cache"],
        cache_flags["cargo_registry"],
        cache_flags["flutter_cache"],
    ]
    cmd = probe_head + ["--", "/bin/sh", "-c", SANDBOX_PROBE, "probe", *probe_args]
    try:
        proc = subprocess.run(
            cmd,
            env={k: v for k, v in env.items() if k in PROBE_PASS_ENV},
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            errors="replace",
        )
    except OSError:
        return None, "không chạy được bwrap probe"
    if proc.returncode != 0:
        return None, f"bwrap probe thoát mã {proc.returncode}"
    result = {
        "tools": {},
        "writes": {},
        "cargo_test": "skip",
        "usr_ro": "",
        "env_all": set(),
        "env_nonempty": set(),
    }
    for line in proc.stdout.splitlines():
        parts = line.split()
        if not parts:
            continue
        if len(parts) == 3 and parts[0] == "TOOL":
            result["tools"][parts[1]] = parts[2]
        elif len(parts) == 2 and parts[0] in ("SSH", "GIT", "UPLOADS"):
            result[parts[0].lower()] = parts[1] == "1"
        elif len(parts) == 4 and parts[0] == "WRITE":
            result["writes"][parts[1]] = (parts[2] == "1", parts[3])
        elif len(parts) == 2 and parts[0] == "CARGO_TEST":
            result["cargo_test"] = parts[1]
        elif len(parts) == 2 and parts[0] == "USR_RO":
            result["usr_ro"] = parts[1]
        elif len(parts) == 3 and parts[0] == "ENVKEY":
            result["env_all"].add(parts[1])
            if parts[2] == "1":
                result["env_nonempty"].add(parts[1])
    return result, ""


def host_has(rel, host_home=None):
    base = host_home or os.path.expanduser("~")
    return os.path.lexists(os.path.join(base, rel))


def check_sandbox_and_account(report, server, account_id, state):
    status, body = http(server, "GET", "/api/agy/sandbox")
    if status != 200 or not isinstance(body, dict):
        report.record(1, "GET /api/agy/sandbox", "FAIL", f"HTTP {status}")
        return
    if not body.get("supported"):
        report.record(1, "sandbox được hỗ trợ trên máy này", "FAIL", body.get("reason") or "supported=false")
        return

    status, accounts = http(server, "GET", "/api/agy/sandbox/accounts")
    if status != 200 or not isinstance(accounts, list):
        report.record(1, "GET /api/agy/sandbox/accounts", "FAIL", f"HTTP {status}")
        return
    acc = next((a for a in accounts if isinstance(a, dict) and a.get("id") == account_id), None)
    if acc is None:
        report.record(1, "tài khoản sandbox tồn tại", "FAIL", f"không có tài khoản {account_id}")
        return

    state["hub_running"] = bool(acc.get("hubRunning"))
    state["logged_in"] = acc.get("loggedIn") is True
    state["share_git"] = acc.get("shareGit")
    state["share_ssh"] = acc.get("shareSsh")
    state["keyring_ready"] = acc.get("keyringReady")
    state["label"] = str(acc.get("label", ""))

    problems = []
    if not state["logged_in"]:
        problems.append("chưa đăng nhập (đăng nhập lại trong màn Tài khoản)")
    if "keyringReady" not in acc:
        problems.append(
            "API chưa trả keyringReady: daemon đang chạy có thể là bản cũ "
            "(cần make build-server rồi make restart-daemon)"
        )
    elif acc.get("keyringReady") is not True:
        problems.append("phiên D-Bus + keyring riêng của tài khoản chưa sẵn sàng")
    for key in ("shareGit", "shareSsh"):
        if key not in acc:
            problems.append(f"API chưa trả {key} (daemon đang chạy có thể là bản cũ)")
    if problems:
        report.record(1, "sandbox khả dụng, tài khoản đăng nhập, keyring sẵn sàng", "FAIL", "; ".join(problems))
    else:
        report.record(
            1,
            "sandbox khả dụng, tài khoản đăng nhập, keyring sẵn sàng",
            "PASS",
            f"hubRunning={state['hub_running']}, shareGit={state['share_git']}, shareSsh={state['share_ssh']}",
        )


def check_meta_models(report, server, account_id, state):
    status, meta = http(server, "GET", "/api/meta")
    if status != 200 or not isinstance(meta, dict):
        report.record(2, "/api/meta có agySandboxModels", "FAIL", f"HTTP {status}")
        return None
    entries = meta.get("agySandboxModels") or []
    entry = next((e for e in entries if isinstance(e, dict) and e.get("accountId") == account_id), None)
    model_ids = (entry or {}).get("modelIds") or []
    if entry and model_ids:
        report.record(2, "/api/meta có agySandboxModels cho tài khoản", "PASS", f"{len(model_ids)} model")
        return model_ids
    if state.get("logged_in") and state.get("keyring_ready") is True and state.get("hub_running"):
        report.record(2, "/api/meta có agySandboxModels cho tài khoản", "FAIL", "hub đang chạy nhưng không có model nào của tài khoản")
    else:
        report.record(
            2,
            "/api/meta có agySandboxModels cho tài khoản",
            "SKIP",
            "hub chưa chạy hoặc tài khoản chưa đăng nhập/keyring chưa sẵn sàng nên chưa có danh sách model",
        )
    return None


def check_quota(report, server, account_id, state):
    q = urllib.parse.urlencode({"accountId": account_id})
    status, body = http(server, "GET", f"/api/quota/agy?{q}")
    if status != 200 or not isinstance(body, dict):
        report.record(3, "GET /api/quota/agy?accountId có groups", "FAIL", f"HTTP {status}")
        return
    groups = body.get("groups") or []
    if groups:
        report.record(3, "GET /api/quota/agy?accountId có groups", "PASS", f"{len(groups)} nhóm quota")
        return
    err = body.get("error") or "không có groups"
    if state.get("logged_in") and state.get("keyring_ready") is True:
        report.record(
            3,
            "GET /api/quota/agy?accountId có groups",
            "FAIL",
            f"đã đăng nhập và keyring sẵn sàng nhưng groups rỗng (hubRunning={state.get('hub_running')}): {err}",
        )
    else:
        report.record(
            3,
            "GET /api/quota/agy?accountId có groups",
            "SKIP",
            f"hub chưa có token (chưa đăng nhập hoặc keyring chưa sẵn sàng): {err}",
        )


def check_permission_mode(report, server, account_id, state):
    q = urllib.parse.urlencode({"provider": "agy", "accountId": account_id})
    status, body = http(server, "GET", f"/api/settings/permission?{q}")
    if status != 200 or not isinstance(body, dict):
        report.record(4, "GET /api/settings/permission (agy, accountId) trả ok", "FAIL", f"HTTP {status}")
        return
    if body.get("ok") is True:
        got = body.get("accountId")
        if got != account_id:
            if "accountId" not in body:
                report.record(
                    4,
                    "GET /api/settings/permission (agy, accountId) trả ok",
                    "FAIL",
                    "thiếu trường accountId (daemon đang chạy có thể là bản cũ)",
                )
            else:
                report.record(
                    4,
                    "GET /api/settings/permission (agy, accountId) trả ok",
                    "FAIL",
                    f"accountId trả về không khớp (đã nhận {got!r})",
                )
            return
        report.record(
            4,
            "GET /api/settings/permission (agy, accountId) trả ok",
            "PASS",
            f"mode={body.get('mode')}, preset={body.get('preset', '')}",
        )
        return
    err = body.get("error") or "ok=false"
    if not state.get("hub_running"):
        report.record(4, "GET /api/settings/permission (agy, accountId) trả ok", "SKIP", f"hub chưa sẵn sàng: {err}")
    else:
        report.record(4, "GET /api/settings/permission (agy, accountId) trả ok", "FAIL", err)


def check_sandbox_tools(report, account_id, state, server_port=None):
    found = find_bwrap_for_account(account_id)
    if found[0] is None:
        reason = found[1]
        for num, name in PROBE_NAMES.items():
            report.record(num, name, "SKIP", reason)
        return
    pid, argv, safe_env, proc_all_keys, proc_nonempty_keys, is_hub = found[0]
    sep = argv.index("--")
    safe_head, uploads, _profile_home, parsed_host_home, argv_setenv_keys, argv_setenv_nonempty = parse_bwrap_head(
        argv[:sep], account_id
    )
    host_home = parsed_host_home or safe_env.get("HOME") or os.path.expanduser("~")
    if uploads is None:
        report.record("5c", PROBE_NAMES["5c"], "FAIL", "argv bwrap không có --ro-bind-try cho uploads")

    cache_flags = {
        label: "1" if os.path.isdir(os.path.join(host_home, rel)) else "0"
        for label, rel in CACHE_REL_DIRS
    }
    tag = uuid.uuid4().hex
    with tempfile.TemporaryDirectory(prefix="agy-parity-proj-") as tmp_proj:
        probe, err = run_sandbox_probe(safe_head, safe_env, uploads, tag, tmp_proj, cache_flags)
    if probe is None:
        for num, name in PROBE_NAMES.items():
            if num == "5c" and uploads is None:
                continue
            report.record(num, name, "FAIL", err)
        return

    kind = "hub" if is_hub else "lượt chat"
    daemon_env, daemon_src = find_daemon_env(pid, server_port)
    daemon_path = daemon_env.get("PATH", "")
    extra_bins = host_toolchain_bins(host_home)
    search_parts = [p for p in [daemon_path, *extra_bins] if p]
    host_search_path = os.pathsep.join(search_parts) if search_parts else os.defpath

    # 5a (a): công cụ phải có và chạy được version khi host có
    tools = probe.get("tools", {})
    host_present = [t for t in TOOLS if shutil.which(t, path=host_search_path)]
    host_missing = [t for t in TOOLS if t not in host_present]
    sb_missing = [t for t in host_present if tools.get(t, "missing") == "missing"]
    sb_ver_fail = [t for t in host_present if tools.get(t) == "ver_fail"]
    if sb_missing or sb_ver_fail:
        parts = []
        if sb_missing:
            parts.append("thiếu: " + ", ".join(sb_missing))
        if sb_ver_fail:
            parts.append("lỗi version: " + ", ".join(sb_ver_fail))
        report.record(
            "5a",
            PROBE_NAMES["5a"],
            "FAIL",
            f"{'; '.join(parts)} ({kind} pid {pid}, so với {daemon_src})",
        )
    elif not host_present:
        report.record("5a", PROBE_NAMES["5a"], "SKIP", f"host ({daemon_src}) và toolchain chuẩn không có công cụ nào trong danh sách")
    else:
        note = f"đạt command -v + version: {', '.join(host_present)}"
        if host_missing:
            note += f"; vắng trên host: {', '.join(host_missing)}"
        report.record("5a", PROBE_NAMES["5a"], "PASS", note)

    # 5b (f): ~/.ssh và ~/.git-credentials chỉ hiện khi bật cờ (chỉ kiểm tồn tại, không đọc nội dung)
    if state.get("share_ssh") is None or state.get("share_git") is None:
        report.record(
            "5b",
            PROBE_NAMES["5b"],
            "SKIP",
            "API chưa trả shareGit/shareSsh nên không biết cờ kỳ vọng (daemon đang chạy có thể là bản cũ)",
        )
    else:
        check_share_flags(report, probe, bool(state["share_ssh"]), bool(state["share_git"]), host_home)

    # 5c: uploads
    _check_uploads(report, uploads, probe)

    # 5e (b): ghi/xoá file tạm trong cache/toolchain (nếu có trên host) và project tạm
    checked_write = [label for label, _ in CACHE_REL_DIRS if cache_flags[label] == "1"] + ["project_tmp"]
    skipped_caches = [label for label, _ in CACHE_REL_DIRS if cache_flags[label] == "0"]
    write_fails = []
    write_ok = []
    for label in checked_write:
        ok, code = probe["writes"].get(label, (False, "no_output"))
        if ok:
            write_ok.append(label)
        else:
            write_fails.append(f"{label} ({code})")
    if write_fails:
        report.record("5e", PROBE_NAMES["5e"], "FAIL", "không ghi/xoá được: " + ", ".join(write_fails))
    elif not write_ok:
        report.record("5e", PROBE_NAMES["5e"], "SKIP", "không có thư mục cache hoặc project tạm để kiểm")
    else:
        note = "ghi/xoá OK: " + ", ".join(write_ok)
        if skipped_caches:
            note += "; vắng trên host: " + ", ".join(skipped_caches)
        report.record("5e", PROBE_NAMES["5e"], "PASS", note)

    # 5f (c): cargo new + cargo test trong /tmp
    cargo_state = probe["cargo_test"]
    if cargo_state == "ok":
        report.record("5f", PROBE_NAMES["5f"], "PASS", "cargo new --vcs none và cargo test --offline đạt")
    elif cargo_state == "skip":
        report.record("5f", PROBE_NAMES["5f"], "SKIP", "cargo không có trong sandbox")
    else:
        report.record("5f", PROBE_NAMES["5f"], "FAIL", "cargo new hoặc cargo test thất bại trong /tmp")

    # 5g (d): KHÔNG ghi được /usr
    usr_state = probe["usr_ro"]
    if usr_state == "blocked":
        report.record("5g", PROBE_NAMES["5g"], "PASS", "bị chặn ghi vào /usr đúng kỳ vọng")
    elif usr_state == "skip_root":
        report.record("5g", PROBE_NAMES["5g"], "SKIP", "đang chạy với uid 0 nên không kiểm chặn ghi /usr")
    else:
        report.record("5g", PROBE_NAMES["5g"], "FAIL", "sandbox ghi được vào /usr hoặc không xác nhận được")

    # 5h (e): biến toolchain từ daemon/host có trong env sandbox và KHÔNG có TOKEN/KEY/SECRET
    # Ngoại lệ duy nhất theo thiết kế hub (bwrap.rs): ANTIGRAVITY_SERVER_CSRF_TOKEN chỉ được phép
    # trong environ của hub (không trên argv --setenv).
    all_sb_keys = proc_all_keys | argv_setenv_keys | probe["env_all"]
    nonempty_sb_keys = proc_nonempty_keys | argv_setenv_nonempty | probe["env_nonempty"]
    allowed_hub_csrf = is_hub and HUB_CSRF_ENV in proc_all_keys and HUB_CSRF_ENV not in argv_setenv_keys
    leaked_secrets = sorted(
        k for k in all_sb_keys
        if SECRET_CHECK_RE.search(k) and not (allowed_hub_csrf and k == HUB_CSRF_ENV)
    )
    expected_tc = sorted(k for k in TOOLCHAIN_ENV_VARS if daemon_env.get(k))
    missing_tc = [k for k in expected_tc if k not in nonempty_sb_keys]
    hub_note = f"; ngoại lệ hub: {HUB_CSRF_ENV}" if allowed_hub_csrf else ""
    if leaked_secrets:
        report.record("5h", PROBE_NAMES["5h"], "FAIL", "phát hiện biến nhạy cảm (chỉ tên): " + ", ".join(leaked_secrets))
    elif missing_tc:
        report.record("5h", PROBE_NAMES["5h"], "FAIL", f"thiếu biến toolchain từ {daemon_src}: " + ", ".join(missing_tc))
    elif not expected_tc:
        report.record("5h", PROBE_NAMES["5h"], "SKIP", f"{daemon_src} không đặt biến toolchain; không phát hiện biến TOKEN/KEY/SECRET{hub_note}")
    else:
        report.record("5h", PROBE_NAMES["5h"], "PASS", f"đủ {len(expected_tc)} biến toolchain ({', '.join(expected_tc)}), không có biến TOKEN/KEY/SECRET{hub_note}")


def check_share_flags(report, probe, share_ssh, share_git, host_home=None):
    ssh_expected = host_has(".ssh", host_home) if share_ssh else False
    git_expected = (host_has(".git-credentials", host_home) or host_has(os.path.join(".config", "git"), host_home)) if share_git else False
    problems = []
    if probe.get("ssh") != ssh_expected:
        problems.append(
            f"~/.ssh trong sandbox={'có' if probe.get('ssh') else 'không'}, "
            f"kỳ vọng={'có' if ssh_expected else 'không'} (shareSsh={share_ssh})"
        )
    if probe.get("git") != git_expected:
        problems.append(
            f"~/.git-credentials/~/.config/git trong sandbox={'có' if probe.get('git') else 'không'}, "
            f"kỳ vọng={'có' if git_expected else 'không'} (shareGit={share_git})"
        )
    if problems:
        report.record("5b", "~/.ssh và ~/.git-credentials khớp cờ chia sẻ", "FAIL", "; ".join(problems))
    else:
        report.record(
            "5b",
            "~/.ssh và ~/.git-credentials khớp cờ chia sẻ",
            "PASS",
            f"shareSsh={share_ssh}, shareGit={share_git} (chỉ kiểm tồn tại)",
        )


def _check_uploads(report, uploads, probe):
    if uploads is None:
        return  # đã ghi FAIL (5c) ở nơi gọi
    if not os.path.isdir(uploads):
        report.record("5c", "thư mục uploads hiển thị trong sandbox", "SKIP", "máy chủ chưa có thư mục uploads (chưa có tệp đính kèm)")
    elif probe.get("uploads"):
        report.record("5c", "thư mục uploads hiển thị trong sandbox", "PASS", "đọc được trong sandbox")
    else:
        report.record("5c", "thư mục uploads hiển thị trong sandbox", "FAIL", "có trên máy chủ nhưng sandbox không đọc được")


def pick_live_model(model_ids):
    if not model_ids:
        return None
    low = [m for m in model_ids if m.endswith("-low")]
    return (low or model_ids)[0]


def classify_route(conversation_id, since_epoch):
    """Đọc journalctl (nếu có) để biết lượt đi qua hub (`[AGY_CASCADE]`) hay ACP. Trả (nhãn, ghi chú)."""
    if shutil.which("journalctl") is None:
        return None, "không có journalctl"
    proc = subprocess.run(
        ["journalctl", "--user", "--no-pager", "-o", "cat", "--since", f"@{int(since_epoch)}"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        return None, "không đọc được journalctl --user (server có thể không chạy dưới systemd)"
    lines = [ln for ln in proc.stdout.splitlines() if conversation_id in ln]
    if any("[AGY_CASCADE]" in ln for ln in lines):
        return "hub", "qua hub (RPC Cascade)"
    if any("acp" in ln.lower() for ln in lines):
        return "acp", "qua ACP dự phòng"
    return None, "journalctl không có dòng nào của lượt này"


def check_live_chat(report, server, account_id, state, model_ids):
    if not state.get("logged_in") or state.get("keyring_ready") is not True or not state.get("hub_running"):
        report.record(6, "lượt chat thật qua sandbox", "SKIP", "cần tài khoản đăng nhập, keyring sẵn sàng và hub đang chạy")
        return
    model = pick_live_model(model_ids)
    if model is None:
        report.record(6, "lượt chat thật qua sandbox", "SKIP", "không có model nào của tài khoản (mục 2)")
        return

    tmp = tempfile.mkdtemp(prefix="agy-parity-")
    try:
        started = time.time()
        body = {
            "prompt": "Trả lời đúng một từ tiếng Việt, không dùng công cụ, không đọc hay sửa tệp: lá cây thường có màu gì?",
            "projectPath": tmp,
            "conversationId": "",
            "model": model,
            "agyAccountId": account_id,
            "clientMessageId": f"parity-{uuid.uuid4().hex}",
        }
        status, resp = http(server, "POST", "/api/chat/send", body, timeout=60)
        if status != 200 or not isinstance(resp, dict) or not resp.get("ok"):
            err = (resp or {}).get("error") if isinstance(resp, dict) else f"HTTP {status}"
            report.record(6, "lượt chat thật qua sandbox", "FAIL", f"gửi lượt lỗi: {err}")
            return
        cid = resp.get("conversationId") or ""
        if not cid:
            report.record(6, "lượt chat thật qua sandbox", "FAIL", "server không trả conversationId")
            return

        deadline = time.time() + LIVE_TIMEOUT_S
        sess = None
        while time.time() < deadline:
            st, s = http(server, "GET", "/api/session?" + urllib.parse.urlencode({"id": cid}), timeout=30)
            if st == 200 and isinstance(s, dict):
                sess = s
                if s.get("status") in ("completed", "interrupted", "error", "failed"):
                    break
            time.sleep(LIVE_POLL_S)

        if sess is None:
            report.record(6, "lượt chat thật qua sandbox", "FAIL", "không đọc được session")
            return
        status_now = sess.get("status")
        if status_now != "completed":
            report.record(
                6,
                "lượt chat thật qua sandbox",
                "FAIL",
                f"trạng thái session={status_now!r} sau {LIVE_TIMEOUT_S}s (lượt có thể vẫn đang chạy trên server)",
            )
            return

        answer = ""
        for step in reversed(sess.get("steps") or []):
            if isinstance(step, dict) and step.get("source") == "MODEL" and (step.get("content") or "").strip():
                answer = step.get("content", "")
                break
        ok_answer = "xanh" in answer.lower()
        acc_ok = sess.get("agyAccountId") == account_id
        route, route_note = classify_route(cid, started)

        problems = []
        if not ok_answer:
            problems.append(f"câu trả lời không chứa 'xanh' (độ dài {len(answer)} ký tự)")
        if not acc_ok:
            problems.append(f"agyAccountId của session không khớp (đã nhận {sess.get('agyAccountId')!r})")
        if problems:
            report.record(6, "lượt chat thật qua sandbox", "FAIL", "; ".join(problems))
        else:
            report.record(6, "lượt chat thật qua sandbox", "PASS", f"model={model}, trả lời đúng; {route_note or 'không rõ đường chạy'}")
        if route is None:
            report.record(6, "đường chạy hub hay ACP", "SKIP", route_note)
        else:
            report.record(6, "đường chạy hub hay ACP", "PASS" if route == "hub" else "FAIL", route_note)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


class SafeArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse có thể lặp lại giá trị tham số sai, kể cả URL có credential.
        super().error("tham số không hợp lệ, dùng --help để xem cú pháp")


def main(argv=None):
    ap = SafeArgumentParser(description="Kiểm chứng tương đương agy sandbox với agy ngoài")
    ap.add_argument("--account", required=True, help="id tài khoản sandbox, ví dụ sb-0123456789ab")
    ap.add_argument("--server", default=DEFAULT_SERVER, help="địa chỉ server (mặc định %(default)s)")
    ap.add_argument("--live-chat", action="store_true", help="gửi một lượt agy thật (tốn quota)")
    args = ap.parse_args(argv)

    if not ACCOUNT_RE.match(args.account):
        ap.error("--account")
    try:
        url = urllib.parse.urlsplit(args.server)
        if (url.scheme not in ("http", "https") or not url.hostname or url.query or url.fragment
                or url.username is not None or url.password is not None or url.port == 0):
            ap.error("--server")
    except ValueError:
        ap.error("--server")
    server_port = url.port or (443 if url.scheme == "https" else 80)

    report = Report()
    state = {}
    print(f"Kiểm chứng agy sandbox {args.account} trên {redact(args.server)}")
    print()

    try:
        check_sandbox_and_account(report, args.server, args.account, state)
        model_ids = check_meta_models(report, args.server, args.account, state)
        check_quota(report, args.server, args.account, state)
        check_permission_mode(report, args.server, args.account, state)
        check_sandbox_tools(report, args.account, state, server_port)
        if args.live_chat:
            check_live_chat(report, args.server, args.account, state, model_ids)
        else:
            report.record(6, "lượt chat thật qua sandbox", "SKIP", "không bật --live-chat (lượt thật tốn quota)")
    except ServerDown as e:
        print(f"[FAIL] server không phản hồi tại {args.server}: {redact(e)}")
        print("Hãy chạy server (make server) rồi thử lại.")
        return 1

    report.summary()
    return 1 if report.fails() else 0


if __name__ == "__main__":
    sys.exit(main())
