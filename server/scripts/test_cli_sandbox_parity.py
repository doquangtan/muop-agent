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
TOOLS = ("git", "cargo", "node", "flutter")
SAFE_ENV = {"HOME", "PATH", "LANG", "LC_ALL", "MUOP_CLI_HOST"}
LIVE_TIMEOUT = 420
LIVE_POLL = 3
ANSWER = "PARITY-42"
PROBE_NAMES = {
    "5a": "Công cụ trong sandbox",
    "5b": "Chia sẻ SSH và Git",
    "5c": "Uploads trong sandbox",
    "5d": "HOME riêng và dữ liệu Main",
}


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
        print(f"[{result}] ({number}) {name}: {reason}", flush=True)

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
            env = proc_env(pid_dir, SAFE_ENV | {"MUOP_CLI_PROVIDER", "MUOP_CLI_ACCOUNT"})
        except OSError:
            continue
        if env.get("MUOP_CLI_PROVIDER") != PROVIDER_KEYS[provider] or env.get("MUOP_CLI_ACCOUNT") != account_id:
            continue
        long_lived = "app-server" in tail if provider == "codex" else "stream-json" in tail
        candidates.append((not long_lived, int(pid_dir.name), head, env))
    return min(candidates, default=None, key=lambda candidate: candidate[:2])


PROBE = r'''
uploads=$1
shift
for tool in "$@"; do
  if command -v "$tool" >/dev/null 2>&1; then printf '%s\n' "$tool"; fi
done
for name in .ssh .git-credentials; do
  if [ -e "$HOME/$name" ] || [ -L "$HOME/$name" ]; then printf '%s\n' "$name"; fi
done
if [ -n "$uploads" ] && [ -d "$uploads" ] && [ -r "$uploads" ] && [ -x "$uploads" ]; then
  printf 'uploads\n'
fi
for name in . .claude .codex; do
  path="$HOME/$name"
  if [ -e "$path" ]; then
    id=$(/usr/bin/stat -Lc '%d:%i' -- "$path") || exit 1
    printf '%s %s\n' "$name" "$id"
  else
    printf '%s absent\n' "$name"
  fi
done
'''


def identity(path):
    try:
        value = path.stat()
    except FileNotFoundError:
        return "absent"
    return f"{value.st_dev}:{value.st_ino}"


def check_probe(report, process, provider, account_id, account, local):
    if process is None:
        reason = "không có bwrap của tài khoản đọc được qua /proc" if local else "cần chạy trên cùng máy Linux với server"
        for number, name in PROBE_NAMES.items():
            report.record(number, name, "SKIP", reason)
        return

    _, _, head, env = process
    safe_head = [head[0]]
    uploads = ""
    host_home = None
    profile_home = None
    index = 1
    while index < len(head):
        flag = head[index]
        if flag in ("--bind", "--ro-bind-try", "--setenv"):
            first, second = head[index + 1:index + 3]
            if flag == "--bind" and Path(first).parts[-3:] == (provider + "-sandboxes", account_id, "home"):
                profile_home, host_home = Path(first), Path(second)
            if flag == "--ro-bind-try" and first == second and Path(first).name == "uploads":
                uploads = first
            if flag != "--setenv" or first in SAFE_ENV:
                safe_head.extend((flag, first, second))
            index += 3
        else:
            safe_head.append(flag)
            index += 1
    if host_home is None or not host_home.is_absolute() or not profile_home.is_absolute():
        for number, name in PROBE_NAMES.items():
            report.record(number, name, "FAIL", "argv bwrap thiếu bind HOME riêng hợp lệ")
        return

    try:
        result = subprocess.run(
            safe_head + ["--", "/bin/sh", "-c", PROBE, "probe", uploads, *TOOLS],
            env={key: value for key, value in env.items() if key in SAFE_ENV},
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

    lines = set(result.stdout.splitlines())
    missing = [tool for tool in TOOLS if tool not in lines]
    host_missing = [tool for tool in missing if not shutil.which(tool, path=env.get("PATH", os.defpath)) and not shutil.which(tool)]
    sandbox_missing = [tool for tool in missing if tool not in host_missing]
    if sandbox_missing:
        report.record("5a", PROBE_NAMES["5a"], "FAIL", "sandbox thiếu " + ", ".join(sandbox_missing))
    elif host_missing:
        report.record("5a", PROBE_NAMES["5a"], "SKIP", "máy chủ và sandbox đều thiếu " + ", ".join(host_missing))
    else:
        report.record("5a", PROBE_NAMES["5a"], "PASS", "thấy git, cargo, node và flutter")

    if any(type(account.get(key)) is not bool for key in ("shareSsh", "shareGit")):
        report.record("5b", PROBE_NAMES["5b"], "SKIP", "chưa có cờ chia sẻ hợp lệ từ API")
    else:
        wrong = []
        for name, key in ((".ssh", "shareSsh"), (".git-credentials", "shareGit")):
            expected = account[key] and os.path.lexists(host_home / name)
            if (name in lines) != expected:
                wrong.append(name)
        report.record("5b", PROBE_NAMES["5b"], "FAIL" if wrong else "PASS", "không khớp cờ: " + ", ".join(wrong) if wrong else "khớp cờ")

    if not uploads:
        report.record("5c", PROBE_NAMES["5c"], "FAIL", "thiếu ro-bind cho uploads")
    elif not Path(uploads).is_dir():
        report.record("5c", PROBE_NAMES["5c"], "SKIP", "máy chủ chưa có thư mục uploads")
    else:
        readable = "uploads" in lines
        report.record("5c", PROBE_NAMES["5c"], "PASS" if readable else "FAIL", "đọc được" if readable else "không đọc được")

    problems = []
    for name in (".", ".claude", ".codex"):
        private = identity(profile_home / name)
        main = identity(host_home / name)
        if f"{name} {private}" not in lines or (private != "absent" and private == main):
            problems.append("HOME" if name == "." else name)
    report.record("5d", PROBE_NAMES["5d"], "FAIL" if problems else "PASS",
                  "không xác nhận được cô lập: " + ", ".join(problems) if problems else "HOME là profile riêng, không trùng thư mục Claude/Codex của Main")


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
        check_probe(report, process, args.provider, args.account, account, local)
        check_live(report, args, account, models, process, local)
    except (OSError, ValueError, RuntimeError):
        report.record("-", "Kiểm tra cục bộ", "FAIL", "không đọc hoặc xử lý được dữ liệu trên máy kiểm thử")
    return report.finish()


if __name__ == "__main__":
    sys.exit(main())
