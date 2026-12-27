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
SECRET_ENV_RE = re.compile(r"TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL", re.IGNORECASE)
TOOLS = ["git", "cargo", "node", "npm", "flutter"]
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


def find_bwrap_for_account(account_id):
    """Trả (pid, argv, environ) của tiến trình bwrap của tài khoản, ưu tiên hub (`--hub`).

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
    env = {}
    for part in env_parts:
        if b"=" not in part:
            continue
        k, _, v = part.partition(b"=")
        key = k.decode("utf-8", "replace")
        if SECRET_ENV_RE.search(key):
            # Không cần biến bí mật để kiểm công cụ; không đưa qua tiến trình con.
            continue
        env[key] = v.decode("utf-8", "replace")
    return (pid, argv, env, is_hub(argv)), None


def uploads_bind_from_argv(argv):
    """Lấy đường dẫn uploads từ cặp `--ro-bind-try <p> <p>` trong argv của bwrap."""
    sep = argv.index("--")
    head = argv[:sep]
    for i in range(len(head) - 2):
        if head[i] == "--ro-bind-try" and head[i + 1] == head[i + 2] and head[i + 1].endswith("/uploads"):
            return head[i + 1]
    return None


SANDBOX_PROBE = r'''
for t in "$@"; do
  if command -v "$t" >/dev/null 2>&1; then echo "TOOL $t 1"; else echo "TOOL $t 0"; fi
done
if [ -e "$HOME/.ssh" ]; then echo "SSH 1"; else echo "SSH 0"; fi
if [ -e "$HOME/.git-credentials" ] || [ -e "$HOME/.config/git" ]; then echo "GIT 1"; else echo "GIT 0"; fi
if [ -n "$UPLOADS_DIR" ] && [ -d "$UPLOADS_DIR" ] && [ -r "$UPLOADS_DIR" ]; then echo "UPLOADS 1"; else echo "UPLOADS 0"; fi
'''


def run_sandbox_probe(argv, env, uploads):
    sep = argv.index("--")
    head = argv[:sep]
    probe_env = dict(env)
    probe_env["UPLOADS_DIR"] = uploads or ""
    cmd = head + ["--", "/bin/sh", "-c", SANDBOX_PROBE, "probe"] + TOOLS
    # Không đặt timeout và không kill: lệnh `command -v` và `-e` kết thúc ngay.
    proc = subprocess.run(cmd, env=probe_env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    if proc.returncode != 0:
        return None, f"bwrap probe thoát mã {proc.returncode}: {redact(proc.stderr.strip()[-200:])}"
    result = {}
    for line in proc.stdout.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[0] == "TOOL":
            result.setdefault("tools", {})[parts[1]] = parts[2] == "1"
        elif len(parts) == 2 and parts[0] in ("SSH", "GIT", "UPLOADS"):
            result[parts[0].lower()] = parts[1] == "1"
    return result, ""


def host_has(rel):
    return os.path.lexists(os.path.join(os.path.expanduser("~"), rel))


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


def check_sandbox_tools(report, account_id, state):
    found = find_bwrap_for_account(account_id)
    if found[0] is None:
        reason = found[1]
        for num, name in (
            ("5a", "công cụ trong sandbox khớp máy chủ"),
            ("5b", "~/.ssh và ~/.git-credentials khớp cờ chia sẻ"),
            ("5c", "thư mục uploads hiển thị trong sandbox"),
        ):
            report.record(num, name, "SKIP", reason)
        return
    pid, argv, env, is_hub = found[0]
    uploads = uploads_bind_from_argv(argv)
    if uploads is None:
        report.record("5c", "thư mục uploads hiển thị trong sandbox", "FAIL", "argv bwrap không có --ro-bind-try cho uploads")
    probe, err = run_sandbox_probe(argv, env, uploads)
    if probe is None:
        for num in ("5a", "5b", "5c"):
            report.record(num, "kiểm tra bên trong sandbox", "FAIL", err)
        return
    kind = "hub" if is_hub else "lượt chat"
    tools = probe.get("tools", {})

    # 5a: công cụ phải có trong sandbox khi máy chủ có
    missing_in_sb = [t for t in TOOLS if shutil.which(t) and not tools.get(t)]
    host_missing = [t for t in TOOLS if not shutil.which(t)]
    found_sb = [t for t in TOOLS if tools.get(t)]
    if missing_in_sb:
        report.record(
            "5a",
            "công cụ trong sandbox khớp máy chủ",
            "FAIL",
            f"có trên máy nhưng không thấy trong sandbox ({kind} pid {pid}): {', '.join(missing_in_sb)}",
        )
    elif not found_sb:
        report.record("5a", "công cụ trong sandbox khớp máy chủ", "SKIP", "máy chủ cũng không có công cụ nào trong danh sách")
    else:
        note = f"thấy trong sandbox: {', '.join(found_sb)}"
        if host_missing:
            note += f"; không có trên máy chủ nên không kiểm: {', '.join(host_missing)}"
        report.record("5a", "công cụ trong sandbox khớp máy chủ", "PASS", note)

    # 5b: ~/.ssh và ~/.git-credentials chỉ hiện khi bật cờ (chỉ kiểm tồn tại, không đọc nội dung)
    if state.get("share_ssh") is None or state.get("share_git") is None:
        # Không suy ra cờ mặc định: nếu API không trả cờ thì PASS sẽ là PASS giả.
        report.record(
            "5b",
            "~/.ssh và ~/.git-credentials khớp cờ chia sẻ",
            "SKIP",
            "API chưa trả shareGit/shareSsh nên không biết cờ kỳ vọng (daemon đang chạy có thể là bản cũ)",
        )
    else:
        check_share_flags(report, probe, bool(state["share_ssh"]), bool(state["share_git"]))

    # 5c: uploads
    _check_uploads(report, uploads, probe)


def check_share_flags(report, probe, share_ssh, share_git):
    ssh_expected = host_has(".ssh") if share_ssh else False
    git_expected = (host_has(".git-credentials") or host_has(os.path.join(".config", "git"))) if share_git else False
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


def main(argv=None):
    ap = argparse.ArgumentParser(description="Kiểm chứng tương đương agy sandbox với agy ngoài")
    ap.add_argument("--account", required=True, help="id tài khoản sandbox, ví dụ sb-0123456789ab")
    ap.add_argument("--server", default=DEFAULT_SERVER, help="địa chỉ server (mặc định %(default)s)")
    ap.add_argument("--live-chat", action="store_true", help="gửi một lượt agy thật (tốn quota)")
    args = ap.parse_args(argv)

    if not ACCOUNT_RE.match(args.account):
        ap.error("--account phải có dạng sb- + 12 ký tự hex")
    if not re.match(r"^https?://", args.server):
        ap.error("--server phải bắt đầu bằng http:// hoặc https://")

    report = Report()
    state = {}
    print(f"Kiểm chứng agy sandbox {args.account} trên {args.server}")
    print()

    try:
        check_sandbox_and_account(report, args.server, args.account, state)
        model_ids = check_meta_models(report, args.server, args.account, state)
        check_quota(report, args.server, args.account, state)
        check_permission_mode(report, args.server, args.account, state)
        check_sandbox_tools(report, args.account, state)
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
