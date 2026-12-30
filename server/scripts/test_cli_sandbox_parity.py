#!/usr/bin/env python3
"""Đối chiếu sandbox Claude/Codex qua REST và trên máy Linux chạy server.

Mã thoát 0 khi không có FAIL, 1 khi có FAIL, 2 khi sai tham số.
SKIP là chưa đủ điều kiện kiểm. --live-chat gửi một lượt thật, tốn quota
và để lại conversation. Chạy cùng người dùng với server để kiểm /proc và
transcript. Script chỉ đọc metadata của tệp cấu hình và thông tin đăng nhập.
"""

import argparse
from http.client import HTTPException
import ipaddress
import json
import os
from pathlib import Path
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
ACCOUNT = re.compile(r"sb-[0-9a-f]{12}")
PROVIDER_KEYS = {"claude": "claude-cli", "codex": "codex"}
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
SAFE_ENV = {"HOME", "PATH", "LANG", "LC_ALL", "MUOP_CLI_HOST"}
PROBE_PASS_ENV = SAFE_ENV | set(TOOLCHAIN_ENV_VARS) | {
    "MUOP_CLI_PROVIDER",
    "MUOP_CLI_ACCOUNT",
    "XDG_DATA_HOME",
    "TERM",
    "TMPDIR",
    "USER",
    "LOGNAME",
    "SHELL",
}
EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+")
SECRET_CHECK_RE = re.compile(r"TOKEN|KEY|SECRET", re.IGNORECASE)
DROP_ENV_RE = re.compile(r"TOKEN|KEY|SECRET|PASSWORD|PASSWD|CREDENTIAL", re.IGNORECASE)
LIVE_TIMEOUT = 420
LIVE_POLL = 3
ANSWER = "PARITY-42"
PROBE_NAMES = {
    "5a": "Công cụ trong sandbox",
    "5b": "Chia sẻ SSH và Git",
    "5c": "Uploads trong sandbox",
    "5d": "HOME riêng và dữ liệu Main",
    "5e": "Ghi cache/toolchain và project tạm",
    "5f": "cargo new và cargo test trong /tmp",
    "5g": "Chặn ghi /usr",
    "5h": "Biến toolchain và lọc bí mật",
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


def redact(text):
    """Che địa chỉ email trước khi in ra màn hình."""
    return EMAIL_RE.sub("<email>", str(text))


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())


class Report:
    def __init__(self):
        self.counts = dict.fromkeys(("PASS", "FAIL", "SKIP"), 0)

    def record(self, number, name, result, reason):
        # Chỉ in nhãn cố định, tên công cụ đã biết, số lượng hoặc mã HTTP.
        # Không in payload, URL, argv, môi trường, ngoại lệ hay stdout/stderr của CLI.
        self.counts[result] += 1
        print(f"[{result}] ({number}) {name}: {redact(reason)}", flush=True)

    def finish(self):
        print("Tổng: " + ", ".join(f"{n} {key}" for key, n in self.counts.items()))
        return int(self.counts["FAIL"] > 0)


def http(server, path, query=None, body=None, timeout=30):
    if query:
        path += "?" + urllib.parse.urlencode(query)
    request = urllib.request.Request(
        server + path,
        data=json.dumps(body).encode("utf-8") if body is not None else None,
        headers={"Accept": "application/json", "Content-Type": "application/json"},
    )
    try:
        with OPENER.open(request, timeout=timeout) as response:
            status = response.status
            raw = response.read()
    except urllib.error.HTTPError as error:
        return error.code, None
    except (OSError, ValueError, HTTPException):
        return None, None
    try:
        return status, json.loads(raw)
    except (ValueError, UnicodeError):
        return status, None


def response_issue(status):
    return "không nhận được phản hồi HTTP" if status is None else f"HTTP {status} hoặc JSON sai dạng"


def check_api(report, args):
    provider, account_id = args.provider, args.account
    sandbox = f"/api/{provider}/sandbox"
    status, availability = http(args.server, sandbox)
    accounts_status, accounts = http(args.server, sandbox + "/accounts")
    matching = [item for item in accounts if isinstance(item, dict) and item.get("id") == account_id] if isinstance(accounts, list) else []
    account = matching[0] if len(matching) == 1 else {}
    required = ("loggedIn", "shareGit", "shareSsh")
    if status != 200 or not isinstance(availability, dict):
        reason = f"availability: {response_issue(status)}"
    elif availability.get("supported") is not True:
        reason = "availability không trả supported=true"
    elif accounts_status != 200 or not isinstance(accounts, list):
        reason = f"accounts: {response_issue(accounts_status)}"
    elif len(matching) != 1:
        reason = "cần đúng một mục có id tài khoản"
    elif any(type(account.get(key)) is not bool for key in required):
        missing = [key for key in required if type(account.get(key)) is not bool]
        reason = "thiếu hoặc sai kiểu boolean ở " + ", ".join(missing)
    elif not account["loggedIn"]:
        reason = "tài khoản chưa đăng nhập"
    else:
        reason = ""
    report.record(1, "Availability và tài khoản", "FAIL" if reason else "PASS", reason or "tài khoản đã đăng nhập, đủ cờ chia sẻ")

    status, meta = http(args.server, "/api/meta")
    field = provider + "SandboxModels"
    entries = meta.get(field) if isinstance(meta, dict) else None
    matches = [item for item in entries if isinstance(item, dict) and item.get("accountId") == account_id] if isinstance(entries, list) else []
    models = matches[0].get("modelIds") if len(matches) == 1 else []
    prefix = PROVIDER_KEYS[provider] + ":"
    if status != 200 or not isinstance(entries, list):
        report.record(2, field, "FAIL", f"thiếu mảng {field} hoặc {response_issue(status)}")
    elif len(matches) > 1 or not isinstance(models, list) or any(
        not isinstance(model, str) or not model.startswith(prefix) or not model[len(prefix):].strip()
        for model in models
    ):
        report.record(2, field, "FAIL", "mục tài khoản bị trùng hoặc modelIds sai dạng")
    else:
        record_list(report, 2, field, models, account)

    status, quota = http(args.server, f"/api/quota/{provider}", {"accountId": account_id})
    groups = quota.get("groups") if isinstance(quota, dict) else None
    if status != 200 or not isinstance(groups, list) or any(not isinstance(group, dict) for group in groups):
        report.record(3, "Quota theo tài khoản", "FAIL", f"thiếu mảng groups hoặc {response_issue(status)}")
    else:
        record_list(report, 3, "Quota theo tài khoản", groups, account)

    status, permission = http(args.server, "/api/settings/permission", {"provider": provider, "accountId": account_id})
    if status != 200 or not isinstance(permission, dict):
        report.record(4, "Quyền theo tài khoản", "FAIL", response_issue(status))
    elif (
        permission.get("ok") is not True
        or permission.get("provider") != provider
        or permission.get("accountId") != account_id
        or permission.get("mode") not in ("ask", "full")
    ):
        report.record(4, "Quyền theo tài khoản", "FAIL", "cần ok=true, đúng provider/accountId và mode ask hoặc full")
    else:
        report.record(4, "Quyền theo tài khoản", "PASS", "provider, accountId và mode hợp lệ")
    return account, models if isinstance(models, list) else []


def record_list(report, number, name, items, account):
    if items:
        report.record(number, name, "PASS", f"{len(items)} mục")
    elif account.get("loggedIn") is False:
        report.record(number, name, "SKIP", "tài khoản chưa đăng nhập")
    elif not account:
        report.record(number, name, "SKIP", "chưa xác định được tài khoản từ mục 1")
    else:
        report.record(number, name, "FAIL", "danh sách rỗng cho tài khoản đã đăng nhập")


def proc_fields(path):
    return [os.fsdecode(value) for value in path.read_bytes().split(b"\0") if value]


def proc_env(pid_dir, keys):
    pairs = (field.partition("=") for field in proc_fields(pid_dir / "environ"))
    return {key: value for key, sep, value in pairs if sep and key in keys}


def proc_env_all(pid_dir):
    pairs = (field.partition("=") for field in proc_fields(pid_dir / "environ"))
    all_keys = set()
    nonempty_keys = set()
    safe = {}
    for key, sep, value in pairs:
        if not sep:
            continue
        all_keys.add(key)
        if value:
            nonempty_keys.add(key)
        if not DROP_ENV_RE.search(key) and key in (PROBE_PASS_ENV | {"MUOP_CLI_PROVIDER", "MUOP_CLI_ACCOUNT"}):
            safe[key] = value
    return safe, all_keys, nonempty_keys


def find_daemon_env(bwrap_pid=None, server_port=None):
    """Đọc PATH và tên/giá trị biến toolchain từ /proc/<daemon>/environ (không đọc biến bí mật)."""
    wanted = {"PATH"} | set(TOOLCHAIN_ENV_VARS)
    if bwrap_pid is not None:
        pid = bwrap_pid
        while pid > 1:
            proc = Path("/proc") / str(pid)
            try:
                parent = next(line for line in (proc / "status").read_text().splitlines() if line.startswith("PPid:"))
                pid = int(parent.split()[1])
                if (Path("/proc") / str(pid) / "exe").readlink().name == "muop-agent-server":
                    return proc_env(Path("/proc") / str(pid), wanted), f"daemon pid {pid}"
            except (OSError, StopIteration, ValueError):
                break
    if server_port == 8787 and Path("/proc").is_dir():
        for pid_dir in Path("/proc").iterdir():
            if not pid_dir.name.isdecimal():
                continue
            try:
                if pid_dir.stat().st_uid != os.getuid():
                    continue
                if (pid_dir / "exe").readlink().name == "muop-agent-server":
                    return proc_env(pid_dir, wanted), f"daemon pid {pid_dir.name}"
            except OSError:
                continue
    return {k: v for k, v in os.environ.items() if k in wanted and not DROP_ENV_RE.search(k)}, "env hiện tại"


def host_toolchain_bins(host_home):
    dirs = []
    for rel in ("flutter/bin", ".cargo/bin", "go/bin", ".pub-cache/bin", ".local/bin"):
        candidate = host_home / rel
        if candidate.is_dir():
            dirs.append(str(candidate))
    nvm_versions = host_home / ".nvm" / "versions" / "node"
    if nvm_versions.is_dir():
        try:
            entries = sorted(nvm_versions.iterdir(), reverse=True)
        except OSError:
            entries = []
        for entry in entries:
            bin_dir = entry / "bin"
            if bin_dir.is_dir():
                dirs.append(str(bin_dir))
    return dirs


def find_bwrap(provider, account_id):
    proc = Path("/proc")
    if not sys.platform.startswith("linux") or not proc.is_dir():
        return None
    expected = (provider + "-sandboxes", account_id, "home")
    candidates = []
    for pid_dir in proc.iterdir():
        if not pid_dir.name.isdecimal():
            continue
        try:
            if pid_dir.stat().st_uid != os.getuid():
                continue
            argv = proc_fields(pid_dir / "cmdline")
            if not argv or Path(argv[0]).name != "bwrap" or "--" not in argv:
                continue
            sep = argv.index("--")
            head, tail = argv[:sep], argv[sep + 1:]
            if not any(Path(arg).parts[-3:] == expected for arg in head[1:]):
                continue
            safe_env, all_keys, nonempty_keys = proc_env_all(pid_dir)
        except OSError:
            continue
        if safe_env.get("MUOP_CLI_PROVIDER") != PROVIDER_KEYS[provider] or safe_env.get("MUOP_CLI_ACCOUNT") != account_id:
            continue
        long_lived = "app-server" in tail if provider == "codex" else "stream-json" in tail
        candidates.append((not long_lived, int(pid_dir.name), head, safe_env, all_keys, nonempty_keys))
    return min(candidates, default=None, key=lambda candidate: candidate[:2])


PROBE = r'''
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

for name in .ssh .git-credentials; do
  if [ -e "$HOME/$name" ] || [ -L "$HOME/$name" ]; then printf 'SHARE %s 1\n' "$name"; fi
done

if [ -n "$uploads" ] && [ -d "$uploads" ] && [ -r "$uploads" ] && [ -x "$uploads" ]; then
  printf 'UPLOADS 1\n'
fi

for name in . .claude .codex; do
  path="$HOME/$name"
  if [ -e "$path" ]; then
    id=$(/usr/bin/stat -Lc '%d:%i' -- "$path") || exit 1
    printf 'ID %s %s\n' "$name" "$id"
  else
    printf 'ID %s absent\n' "$name"
  fi
done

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


def identity(path):
    try:
        value = path.stat()
    except FileNotFoundError:
        return "absent"
    return f"{value.st_dev}:{value.st_ino}"


def parse_bwrap_head(head, provider, account_id):
    safe_head = [head[0]]
    uploads = ""
    host_home = None
    profile_home = None
    argv_setenv_keys = set()
    argv_setenv_nonempty = set()
    expected = (provider + "-sandboxes", account_id, "home")
    index = 1
    while index < len(head):
        flag = head[index]
        if flag in BWRAP_TWO_ARG_FLAGS and index + 2 < len(head):
            first, second = head[index + 1], head[index + 2]
            if flag in ("--bind", "--bind-try") and Path(first).parts[-3:] == expected:
                profile_home, host_home = Path(first), Path(second)
            if flag == "--ro-bind-try" and first == second and Path(first).name == "uploads":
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
            safe_head.extend(head[index:index + 4])
            index += 4
        elif flag in BWRAP_ONE_ARG_FLAGS and index + 1 < len(head):
            safe_head.extend(head[index:index + 2])
            index += 2
        else:
            safe_head.append(flag)
            index += 1
    return safe_head, uploads, profile_home, host_home, argv_setenv_keys, argv_setenv_nonempty


def parse_probe_output(stdout):
    parsed = {
        "tools": {},
        "shares": set(),
        "uploads": False,
        "ids": {},
        "writes": {},
        "cargo_test": "skip",
        "usr_ro": "",
        "env_all": set(),
        "env_nonempty": set(),
    }
    for line in stdout.splitlines():
        parts = line.split()
        if not parts:
            continue
        tag = parts[0]
        if tag == "TOOL" and len(parts) == 3:
            parsed["tools"][parts[1]] = parts[2]
        elif tag == "SHARE" and len(parts) == 3 and parts[2] == "1":
            parsed["shares"].add(parts[1])
        elif tag == "UPLOADS" and len(parts) == 2:
            parsed["uploads"] = parts[1] == "1"
        elif tag == "ID" and len(parts) == 3:
            parsed["ids"][parts[1]] = parts[2]
        elif tag == "WRITE" and len(parts) == 4:
            parsed["writes"][parts[1]] = (parts[2] == "1", parts[3])
        elif tag == "CARGO_TEST" and len(parts) == 2:
            parsed["cargo_test"] = parts[1]
        elif tag == "USR_RO" and len(parts) == 2:
            parsed["usr_ro"] = parts[1]
        elif tag == "ENVKEY" and len(parts) == 3:
            parsed["env_all"].add(parts[1])
            if parts[2] == "1":
                parsed["env_nonempty"].add(parts[1])
    return parsed


def check_probe(report, process, provider, account_id, account, local, server_port=None):
    if process is None:
        reason = "không có bwrap của tài khoản đọc được qua /proc" if local else "cần chạy trên cùng máy Linux với server"
        for number, name in PROBE_NAMES.items():
            report.record(number, name, "SKIP", reason)
        return

    _, bwrap_pid, head, env, proc_all_keys, proc_nonempty_keys = process
    safe_head, uploads, profile_home, host_home, argv_setenv_keys, argv_setenv_nonempty = parse_bwrap_head(
        head, provider, account_id
    )
    if host_home is None or not host_home.is_absolute() or profile_home is None or not profile_home.is_absolute():
        for number, name in PROBE_NAMES.items():
            report.record(number, name, "FAIL", "argv bwrap thiếu bind HOME riêng hợp lệ")
        return

    cache_flags = {label: "1" if (host_home / rel).is_dir() else "0" for label, rel in CACHE_REL_DIRS}
    tag = uuid.uuid4().hex
    with tempfile.TemporaryDirectory(prefix="cli-parity-proj-") as tmp_proj:
        probe_head = safe_head + ["--bind", tmp_proj, tmp_proj]
        probe_args = [
            uploads,
            tag,
            tmp_proj,
            cache_flags["pub_cache"],
            cache_flags["cargo_registry"],
            cache_flags["flutter_cache"],
        ]
        try:
            result = subprocess.run(
                probe_head + ["--", "/bin/sh", "-c", PROBE, "probe", *probe_args],
                env={key: value for key, value in env.items() if key in PROBE_PASS_ENV},
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                errors="replace",
            )
        except OSError:
            result = None
    if result is None or result.returncode != 0:
        reason = "không chạy được bwrap probe" if result is None else f"bwrap probe thoát mã {result.returncode}"
        for number, name in PROBE_NAMES.items():
            report.record(number, name, "FAIL", reason)
        return

    parsed = parse_probe_output(result.stdout)
    daemon_env, daemon_src = find_daemon_env(bwrap_pid, server_port)
    daemon_path = daemon_env.get("PATH", "")
    extra_bins = host_toolchain_bins(host_home)
    search_parts = [p for p in [daemon_path, *extra_bins] if p]
    host_search_path = os.pathsep.join(search_parts) if search_parts else os.defpath

    # 5a (a): command -v + --version (go dùng `version`)
    host_present = [tool for tool in TOOLS if shutil.which(tool, path=host_search_path)]
    host_missing = [tool for tool in TOOLS if tool not in host_present]
    sb_missing = [tool for tool in host_present if parsed["tools"].get(tool, "missing") == "missing"]
    sb_ver_fail = [tool for tool in host_present if parsed["tools"].get(tool) == "ver_fail"]
    if sb_missing or sb_ver_fail:
        parts = []
        if sb_missing:
            parts.append("thiếu: " + ", ".join(sb_missing))
        if sb_ver_fail:
            parts.append("lỗi version: " + ", ".join(sb_ver_fail))
        report.record("5a", PROBE_NAMES["5a"], "FAIL", "; ".join(parts) + f" (so với {daemon_src})")
    elif not host_present:
        report.record("5a", PROBE_NAMES["5a"], "SKIP", f"host ({daemon_src}) và toolchain chuẩn không có công cụ nào trong danh sách")
    else:
        note = f"đạt command -v + version: {', '.join(host_present)}"
        if host_missing:
            note += f"; vắng trên host: {', '.join(host_missing)}"
        report.record("5a", PROBE_NAMES["5a"], "PASS", note)

    # 5b (f): chia sẻ SSH và Git
    if any(type(account.get(key)) is not bool for key in ("shareSsh", "shareGit")):
        report.record("5b", PROBE_NAMES["5b"], "SKIP", "chưa có cờ chia sẻ hợp lệ từ API")
    else:
        wrong = []
        for name, key in ((".ssh", "shareSsh"), (".git-credentials", "shareGit")):
            expected = account[key] and os.path.lexists(host_home / name)
            if (name in parsed["shares"]) != expected:
                wrong.append(name)
        report.record("5b", PROBE_NAMES["5b"], "FAIL" if wrong else "PASS", "không khớp cờ: " + ", ".join(wrong) if wrong else "khớp cờ")

    # 5c: uploads
    if not uploads:
        report.record("5c", PROBE_NAMES["5c"], "FAIL", "thiếu ro-bind cho uploads")
    elif not Path(uploads).is_dir():
        report.record("5c", PROBE_NAMES["5c"], "SKIP", "máy chủ chưa có thư mục uploads")
    else:
        readable = parsed["uploads"]
        report.record("5c", PROBE_NAMES["5c"], "PASS" if readable else "FAIL", "đọc được" if readable else "không đọc được")

    # 5d: HOME riêng và dữ liệu Main
    problems = []
    for name in (".", ".claude", ".codex"):
        private = identity(profile_home / name)
        main = identity(host_home / name)
        if parsed["ids"].get(name) != private or (private != "absent" and private == main):
            problems.append("HOME" if name == "." else name)
    report.record("5d", PROBE_NAMES["5d"], "FAIL" if problems else "PASS",
                  "không xác nhận được cô lập: " + ", ".join(problems) if problems else "HOME là profile riêng, không trùng thư mục Claude/Codex của Main")

    # 5e (b): ghi/xoá file tạm trong cache/toolchain (nếu có trên host) và project tạm
    checked_write = [label for label, _ in CACHE_REL_DIRS if cache_flags[label] == "1"] + ["project_tmp"]
    skipped_caches = [label for label, _ in CACHE_REL_DIRS if cache_flags[label] == "0"]
    write_fails = []
    write_ok = []
    for label in checked_write:
        ok, code = parsed["writes"].get(label, (False, "no_output"))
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
    cargo_state = parsed["cargo_test"]
    if cargo_state == "ok":
        report.record("5f", PROBE_NAMES["5f"], "PASS", "cargo new --vcs none và cargo test --offline đạt")
    elif cargo_state == "skip":
        report.record("5f", PROBE_NAMES["5f"], "SKIP", "cargo không có trong sandbox")
    else:
        report.record("5f", PROBE_NAMES["5f"], "FAIL", "cargo new hoặc cargo test thất bại trong /tmp")

    # 5g (d): KHÔNG ghi được /usr
    usr_state = parsed["usr_ro"]
    if usr_state == "blocked":
        report.record("5g", PROBE_NAMES["5g"], "PASS", "bị chặn ghi vào /usr đúng kỳ vọng")
    elif usr_state == "skip_root":
        report.record("5g", PROBE_NAMES["5g"], "SKIP", "đang chạy với uid 0 nên không kiểm chặn ghi /usr")
    else:
        report.record("5g", PROBE_NAMES["5g"], "FAIL", "sandbox ghi được vào /usr hoặc không xác nhận được")

    # 5h (e): biến toolchain từ daemon/host có trong env sandbox và KHÔNG có TOKEN/KEY/SECRET
    all_sb_keys = proc_all_keys | argv_setenv_keys | parsed["env_all"]
    nonempty_sb_keys = proc_nonempty_keys | argv_setenv_nonempty | parsed["env_nonempty"]
    leaked_secrets = sorted(k for k in all_sb_keys if SECRET_CHECK_RE.search(k))
    expected_tc = sorted(k for k in TOOLCHAIN_ENV_VARS if daemon_env.get(k))
    missing_tc = [k for k in expected_tc if k not in nonempty_sb_keys]
    if leaked_secrets:
        report.record("5h", PROBE_NAMES["5h"], "FAIL", "phát hiện biến nhạy cảm (chỉ tên): " + ", ".join(leaked_secrets))
    elif missing_tc:
        report.record("5h", PROBE_NAMES["5h"], "FAIL", f"thiếu biến toolchain từ {daemon_src}: " + ", ".join(missing_tc))
    elif not expected_tc:
        report.record("5h", PROBE_NAMES["5h"], "SKIP", f"{daemon_src} không đặt biến toolchain; không phát hiện biến TOKEN/KEY/SECRET")
    else:
        report.record("5h", PROBE_NAMES["5h"], "PASS", f"đủ {len(expected_tc)} biến toolchain ({', '.join(expected_tc)}), không có biến TOKEN/KEY/SECRET")


def main_codex_home(process, host_home):
    # CODEX_HOME của app-server trong sandbox khác cấu hình của server chạy Main.
    if process is not None:
        pid = process[1]
        while pid > 1:
            proc = Path("/proc") / str(pid)
            try:
                parent = next(line for line in (proc / "status").read_text().splitlines() if line.startswith("PPid:"))
                pid = int(parent.split()[1])
                if (Path("/proc") / str(pid) / "exe").readlink().name == "muop-agent-server":
                    env = proc_env(Path("/proc") / str(pid), {"CODEX_HOME"})
                    return Path(env.get("CODEX_HOME") or host_home / ".codex")
            except (OSError, StopIteration, ValueError):
                break
    return Path(os.environ.get("CODEX_HOME") or host_home / ".codex")


def history_matches(root, pattern):
    # Không lần theo symlink thư mục. Báo lỗi nếu không đủ quyền để xác minh.
    def raise_error(error):
        raise error

    for dirpath, _, filenames in os.walk(root, onerror=raise_error, followlinks=False):
        for name in filenames:
            if pattern.fullmatch(name):
                yield Path(dirpath) / name


def check_history(report, provider, account_id, cid, host_home, process):
    profile = host_home / ".local/share/muop-agent" / (provider + "-sandboxes") / account_id / "home"
    if provider == "claude":
        sandbox_root = profile / ".claude/projects"
        main_root = host_home / ".claude/projects"
        pattern = re.compile(re.escape(cid) + r"\.jsonl")
    else:
        sandbox_root = profile / ".codex/sessions"
        main_root = main_codex_home(process, host_home) / "sessions"
        pattern = re.compile(r"rollout-.+-" + re.escape(cid) + r"\.jsonl")
    sandbox_files = list(history_matches(sandbox_root, pattern)) if sandbox_root.is_dir() else []
    main_files = list(history_matches(main_root, pattern)) if main_root.is_dir() else []
    inside = (
        sandbox_root.resolve().is_relative_to(profile.absolute())
        and any(not path.is_symlink() and path.is_file() for path in sandbox_files)
    )
    if main_files:
        report.record("6b", "Vị trí tệp conversation", "FAIL", "tìm thấy tệp của conversation trong gốc Main")
    elif not inside:
        report.record("6b", "Vị trí tệp conversation", "FAIL", "không tìm thấy tệp thật của conversation trong gốc sandbox")
    else:
        report.record("6b", "Vị trí tệp conversation", "PASS", "tệp nằm trong gốc tài khoản sandbox")


def check_live(report, args, account, models, process, local):
    label = "Một lượt chat thật"
    if not args.live_chat:
        report.record(6, label, "SKIP", "chưa bật --live-chat")
        return
    if not local:
        report.record(6, label, "SKIP", "cần chạy cùng máy Linux với server để kiểm transcript")
        return
    if account.get("loggedIn") is not True or not models or report.counts["FAIL"]:
        report.record(6, label, "SKIP", "cần tài khoản đã đăng nhập, model hợp lệ và các mục trước không có FAIL")
        return

    host_home = Path(process[3]["HOME"]) if process and process[3].get("HOME") else Path.home()
    model = next((item for item in models if item.endswith("-low")), models[0])
    with tempfile.TemporaryDirectory(prefix="cli-parity-") as project:
        # Codex app-server đã chạy trước lượt, HOME là cwd luôn có trong bwrap.
        # Claude bind thư mục dự án khi bắt đầu lượt, nên dùng thư mục tạm.
        body = {
            "prompt": f"Chỉ trả lời đúng chuỗi {ANSWER}. Không dùng công cụ, không đọc hoặc sửa tệp.",
            "projectPath": str(host_home) if args.provider == "codex" else project,
            "conversationId": "",
            "model": model,
            "cliAccountId": args.account,
            "clientMessageId": f"parity-{uuid.uuid4().hex}",
        }
        status, sent = http(args.server, "/api/chat/send", body=body, timeout=60)
        if status != 200 or not isinstance(sent, dict) or sent.get("ok") is not True:
            report.record(6, label, "FAIL", f"gửi lượt không thành công ({response_issue(status)})")
            return
        cid = sent.get("conversationId")
        if not isinstance(cid, str) or re.fullmatch(r"[0-9a-fA-F-]{36}", cid) is None:
            report.record(6, label, "FAIL", "thiếu conversationId dạng UUID")
            return

        deadline = time.monotonic() + LIVE_TIMEOUT
        while (remaining := deadline - time.monotonic()) > 0:
            status, session = http(args.server, "/api/session", {"id": cid}, timeout=min(30, remaining))
            if status == 200 and isinstance(session, dict):
                if session.get("status") == "completed":
                    break
                if session.get("status") in ("interrupted", "error", "failed"):
                    report.record(6, label, "FAIL", "session kết thúc với trạng thái lỗi hoặc gián đoạn")
                    return
            time.sleep(min(LIVE_POLL, max(0, deadline - time.monotonic())))
        else:
            report.record(6, label, "FAIL", f"chưa thấy session completed sau {LIVE_TIMEOUT} giây")
            return

        steps = session.get("steps")
        answer = next(
            (step["content"].strip() for step in reversed(steps)
             if isinstance(step, dict) and step.get("source") == "MODEL"
             and isinstance(step.get("content"), str) and step["content"].strip()), ""
        ) if isinstance(steps, list) else ""
        problems = []
        if answer != ANSWER:
            problems.append("câu trả lời không khớp")
        if session.get("cliAccountId") != args.account or session.get("source") != PROVIDER_KEYS[args.provider]:
            problems.append("cliAccountId hoặc nguồn của session không khớp")
        report.record(6, label, "FAIL" if problems else "PASS",
                      ", ".join(problems) if problems else "completed, câu trả lời và tài khoản khớp")
        check_history(report, args.provider, args.account, cid, host_home, process)


class SafeArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse có thể lặp lại giá trị tham số sai, kể cả URL có credential.
        super().error("tham số không hợp lệ, dùng --help để xem cú pháp")


def main(argv=None):
    parser = SafeArgumentParser(description=__doc__)
    parser.add_argument("--provider", required=True, choices=PROVIDER_KEYS)
    parser.add_argument("--account", required=True, help="sb- và 12 ký tự hex thường")
    parser.add_argument("--server", default=DEFAULT_SERVER, help="URL máy chủ (mặc định %(default)s)")
    parser.add_argument("--live-chat", action="store_true", help="gửi một lượt thật (tốn quota)")
    args = parser.parse_args(argv)
    if not ACCOUNT.fullmatch(args.account):
        parser.error("--account")
    try:
        url = urllib.parse.urlsplit(args.server)
        if (url.scheme not in ("http", "https") or not url.hostname or url.query or url.fragment
                or url.username is not None or url.password is not None or url.port == 0):
            parser.error("--server")
    except ValueError:
        parser.error("--server")
    args.server = args.server.rstrip("/")
    try:
        loopback = ipaddress.ip_address(url.hostname).is_loopback
    except ValueError:
        loopback = url.hostname == "localhost"

    report = Report()
    try:
        account, models = check_api(report, args)
        local = loopback and sys.platform.startswith("linux")
        process = find_bwrap(args.provider, args.account) if local else None
        check_probe(report, process, args.provider, args.account, account, local, url.port or (443 if url.scheme == "https" else 80))
        check_live(report, args, account, models, process, local)
    except (OSError, ValueError, RuntimeError):
        report.record("-", "Kiểm tra cục bộ", "FAIL", "không đọc hoặc xử lý được dữ liệu trên máy kiểm thử")
    return report.finish()


if __name__ == "__main__":
    sys.exit(main())
