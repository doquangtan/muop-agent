#!/usr/bin/env python3
"""Harness chạy server muop-agent CÔ LẬP (cổng khác, HOME/TMPDIR tạm, CLI claude giả).

Chỉ dùng thư viện chuẩn Python 3. Chạy được bằng `python3 -I`:

    python3 -I -c "
    import sys; sys.path.insert(0, 'server/scripts/pm_isolated')
    from harness import IsolatedServer
    with IsolatedServer() as srv:
        print(srv.chat('[[FAKE ok]]'))
    "

An toàn (xem README.md): không bao giờ `pkill`/`killall` theo tên; chỉ kill PID do harness tự spawn
và các tiến trình mà /proc/<pid>/environ chứa đúng `MUOP_ISOLATED_ROOT=<thư mục gốc tạm của lần chạy này>`
(hoặc cwd nằm trong thư mục đó). Không đụng server gốc ở cổng 8787/8788.
"""

import atexit
import json
import os
import pwd
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER_DIR = os.path.abspath(os.path.join(HERE, "..", ".."))
FAKE_CLAUDE = os.path.join(HERE, "fake_claude.py")
RESERVED_PORTS = (8787, 8788)
MAIN_PORT = 8787
# Công cụ hệ thống tối thiểu được chép (symlink) vào PATH của server thử. KHÔNG có agy, codex, claude,
# systemd-run, ssh, curl, docker.
SAFE_TOOLS = (
    "which", "sh", "bash", "env", "git", "ps", "cat", "ls", "sleep", "uname", "hostname", "id", "tr",
    "grep", "sed", "awk", "head", "tail", "kill", "mkdir", "rm", "cp", "mv", "touch", "date", "dirname",
    "basename", "readlink", "stat", "wc", "sort", "find", "xargs", "printf", "true", "false", "python3",
)
FORBIDDEN_TOOLS = ("agy", "codex", "claude", "systemd-run", "ssh", "curl", "docker")
# Núm thời gian cho test (xem server/src/delegation/knobs.rs). Ghi đè bằng tham số pm_env.
DEFAULT_PM_ENV = {
    "MUOP_PM_WAKE_DEBOUNCE_MS": "200",
    "MUOP_PM_WAKE_RETRY_SECS": "1",
    "MUOP_PM_WAITER_GRACE_SECS": "0",
}


class HarnessError(RuntimeError):
    pass


def real_home():
    return pwd.getpwuid(os.getuid()).pw_dir


def free_port():
    for _ in range(50):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        if port not in RESERVED_PORTS:
            return port
    raise HarnessError("không chọn được cổng trống")


# ---------------------------------------------------------------- tiến trình (chỉ qua /proc)


def _read(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return b""


def pids():
    return [int(n) for n in os.listdir("/proc") if n.isdigit()]


def ppid_of(pid):
    stat = _read(f"/proc/{pid}/stat").decode("utf-8", "replace")
    try:
        return int(stat.rsplit(")", 1)[1].split()[1])
    except (IndexError, ValueError):
        return 0


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # zombie coi như đã chết
    stat = _read(f"/proc/{pid}/stat").decode("utf-8", "replace")
    try:
        return stat.rsplit(")", 1)[1].split()[0] != "Z"
    except IndexError:
        return False


def procs_of_root(root):
    """PID (trừ chính harness) có env MUOP_ISOLATED_ROOT=<root> chính xác hoặc cwd nằm trong root."""
    needle = b"MUOP_ISOLATED_ROOT=" + os.fsencode(root) + b"\0"
    found = []
    for pid in pids():
        if pid == os.getpid():
            continue
        matched = needle in _read(f"/proc/{pid}/environ") + b"\0"
        if not matched:
            try:
                cwd = os.readlink(f"/proc/{pid}/cwd")
                matched = cwd == root or cwd.startswith(root + os.sep)
            except OSError:
                pass
        if matched and alive(pid):
            found.append(pid)
    return found


def descendants(pid):
    children = {}
    for p in pids():
        children.setdefault(ppid_of(p), []).append(p)
    out, stack = [], [pid]
    while stack:
        for c in children.get(stack.pop(), []):
            out.append(c)
            stack.append(c)
    return out


def wait_gone(pid_list, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not any(alive(p) for p in pid_list):
            return True
        time.sleep(0.05)
    return not any(alive(p) for p in pid_list)


def terminate(pid_list, grace=5.0):
    """SIGTERM rồi SIGKILL đúng các PID đã cho (không theo tên)."""
    for sig, wait in ((signal.SIGTERM, grace), (signal.SIGKILL, 5.0)):
        live = [p for p in pid_list if alive(p)]
        if not live:
            return
        for p in live:
            try:
                os.kill(p, sig)
            except (ProcessLookupError, PermissionError):
                pass
        wait_gone(live, wait)


# ---------------------------------------------------------------- bảo vệ server gốc


def listener_pid(port):
    """PID đang LISTEN cổng `port` (đọc /proc/net/tcp{,6}; chỉ thấy tiến trình cùng user)."""
    inodes = set()
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        try:
            lines = open(table).read().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            cols = line.split()
            if len(cols) > 9 and cols[3] == "0A" and int(cols[1].rsplit(":", 1)[1], 16) == port:
                inodes.add(cols[9])
    if not inodes:
        return None
    for pid in pids():
        try:
            for fd in os.listdir(f"/proc/{pid}/fd"):
                try:
                    target = os.readlink(f"/proc/{pid}/fd/{fd}")
                except OSError:
                    continue
                if target.startswith("socket:[") and target[8:-1] in inodes:
                    return pid
        except OSError:
            continue
    return None


def http_status(url, timeout=3):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception:  # noqa: BLE001
        return None


def main_db_counts():
    """Số dòng từng bảng của DB server gốc, mở CHỈ ĐỌC. Lỗi thì trả {} (không bắt buộc)."""
    path = os.path.join(real_home(), ".local", "share", "muop-agent", "muop-agent.db")
    if not os.path.exists(path):
        return {}
    for query in ("mode=ro", "mode=ro&immutable=1"):
        try:
            con = sqlite3.connect(f"file:{path}?{query}", uri=True, timeout=2)
            try:
                con.execute("PRAGMA query_only=ON")
                tables = [r[0] for r in con.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]
                return {t: con.execute(f'SELECT COUNT(*) FROM "{t}"').fetchone()[0] for t in tables}
            finally:
                con.close()
        except sqlite3.Error:
            continue
    return {}


def guard_main_server():
    """Chụp trạng thái server gốc (chỉ đọc). Dùng `.check()` ở cuối để đối chiếu."""
    return MainGuard()


class MainGuard:
    def __init__(self):
        self.pid = listener_pid(MAIN_PORT)
        self.status = http_status(f"http://127.0.0.1:{MAIN_PORT}/api/ping")
        self.db = main_db_counts()

    def check(self):
        """Trả (ok, báo cáo). ok=False nếu PID đổi hoặc server gốc không còn trả 200 khi trước đó có."""
        now = guard_main_server()
        problems, notes = [], []
        if self.pid is None or self.pid != now.pid:
            problems.append(f"PID server gốc đổi {self.pid} -> {now.pid}")
        if self.status != 200 or now.status != 200:
            problems.append(f"ping 8787 phải trả 200 ({self.status} -> {now.status})")
        changed = {t: (self.db.get(t), n) for t, n in now.db.items() if self.db.get(t) != n}
        if changed:
            # Server gốc có thể tự đổi dữ liệu do người dùng đang dùng: chỉ ghi chú, không coi là lỗi
            notes.append(f"dòng DB gốc đổi (có thể do hoạt động bình thường): {changed}")
        return (not problems), {"before": {"pid": self.pid, "status": self.status},
                                "after": {"pid": now.pid, "status": now.status},
                                "problems": problems, "notes": notes}


# ---------------------------------------------------------------- build binary

_BUILT = {}


def server_binary():
    explicit = os.environ.get("MUOP_TEST_SERVER_BIN")
    if explicit:
        if not os.access(explicit, os.X_OK):
            raise HarnessError(f"MUOP_TEST_SERVER_BIN không chạy được: {explicit}")
        return os.path.abspath(explicit)
    if "bin" in _BUILT:
        return _BUILT["bin"]
    target = os.path.join(SERVER_DIR, "target-pmtest")
    env = dict(os.environ)
    env["CARGO_TARGET_DIR"] = target  # KHÔNG ghi đè server/target/release
    print(f"[harness] cargo build (debug) -> {target}", file=sys.stderr)
    cargo = shutil.which("cargo") or os.path.join(real_home(), ".cargo", "bin", "cargo")
    if not os.access(cargo, os.X_OK):
        raise HarnessError("không tìm thấy cargo (đặt MUOP_TEST_SERVER_BIN trỏ tới binary đã build)")
    r = subprocess.run([cargo, "build"], cwd=SERVER_DIR, env=env)
    if r.returncode != 0:
        raise HarnessError("cargo build thất bại")
    binary = os.path.join(target, "debug", "muop-agent-server")
    if not os.access(binary, os.X_OK):
        raise HarnessError(f"không thấy binary sau khi build: {binary}")
    _BUILT["bin"] = binary
    return binary


# ---------------------------------------------------------------- server cô lập


class IsolatedServer:
    def __init__(self, pm_env=None, extra_env=None, keep_root=False, binary=None, name="pmtest"):
        self.keep_root = keep_root or bool(os.environ.get("MUOP_TEST_KEEP_ROOT"))
        self.binary = binary
        self.pm_env = dict(DEFAULT_PM_ENV)
        self.pm_env.update(pm_env or {})
        self.extra_env = dict(extra_env or {})
        self.root = os.path.realpath(tempfile.mkdtemp(prefix=f"muop-{name}-"))
        self.home = os.path.join(self.root, "home")
        self.tmp = os.path.join(self.root, "tmp")
        self.project = os.path.join(self.root, "project")
        self.bin_dir = os.path.join(self.root, "bin")
        self.logs = os.path.join(self.root, "logs")
        for d in (self.home, self.tmp, self.project, self.bin_dir, self.logs):
            os.makedirs(d)
        self.port = free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.fake_log = os.path.join(self.logs, "fake_claude.jsonl")
        self.pm_inbox = os.path.join(self.logs, "pm_inbox.jsonl")
        self.server_log = os.path.join(self.logs, "server.log")
        self.proc = None
        self.pid = None
        self.starts = 0
        self.guard = None
        self.pm_conversation = None
        self._closed = False
        self._make_bin_dir()
        atexit.register(self.cleanup)

    # ------------------------------------------------------------ chuẩn bị
    def _make_bin_dir(self):
        for name in SAFE_TOOLS:
            src = shutil.which(name)
            if src and name not in FORBIDDEN_TOOLS:
                try:
                    os.symlink(src, os.path.join(self.bin_dir, name))
                except OSError:
                    pass
        wrapper = os.path.join(self.bin_dir, "fake-claude")
        with open(wrapper, "w") as f:
            f.write(f'#!/bin/sh\nexec "{sys.executable}" -I "{FAKE_CLAUDE}" "$@"\n')
        os.chmod(wrapper, 0o755)
        self.claude_bin = wrapper

    def env(self):
        e = {
            "HOME": self.home,
            "TMPDIR": self.tmp,
            "PATH": self.bin_dir,
            "SHELL": "/bin/sh",
            "USER": "pmtest",
            "LOGNAME": "pmtest",
            "LANG": "C.UTF-8",
            "XDG_CONFIG_HOME": os.path.join(self.home, ".config"),
            "XDG_DATA_HOME": os.path.join(self.home, ".local", "share"),
            "XDG_CACHE_HOME": os.path.join(self.home, ".cache"),
            "PORT": str(self.port),
            "MUOP_BIND_ADDR": "127.0.0.1",
            "MUOP_ISOLATED": "1",
            "MUOP_ISOLATED_ROOT": self.root,
            "MUOP_CLAUDE_BIN": self.claude_bin,
            "PM_INBOX": self.pm_inbox,
            "FAKE_LOG": self.fake_log,
            "FAKE_STATE_DIR": os.path.join(self.home, ".fake_claude"),
            "MUOP_API_BASE": self.base,
            "RUST_BACKTRACE": "1",
        }
        e.update(self.pm_env)
        e.update(self.extra_env)
        return e

    # ------------------------------------------------------------ vòng đời
    def start(self, wait=True):
        if self.proc is not None and self.proc.poll() is None:
            raise HarnessError("server đã chạy")
        if self.guard is None:
            self.guard = guard_main_server()
        binary = self.binary or server_binary()
        log = open(self.server_log, "ab")
        log.write(f"\n===== start #{self.starts + 1} {time.strftime('%H:%M:%S')} =====\n".encode())
        log.flush()
        self.proc = subprocess.Popen(
            [binary], cwd=self.root, env=self.env(), stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            start_new_session=True,
        )
        log.close()
        self.pid = self.proc.pid
        self.starts += 1
        if wait:
            self.wait_ready()
        return self

    def wait_ready(self, timeout=90):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise HarnessError(f"server thoát sớm (mã {self.proc.returncode}). Log: {self.server_log}\n"
                                   + self.log_tail())
            if http_status(self.base + "/api/ping", timeout=1) == 200:
                return
            time.sleep(0.2)
        raise HarnessError(f"server không sẵn sàng sau {timeout}s. Log: {self.server_log}\n" + self.log_tail())

    def log_tail(self, lines=40):
        try:
            return "".join(open(self.server_log, errors="replace").readlines()[-lines:])
        except OSError:
            return ""

    def running(self):
        return self.proc is not None and self.proc.poll() is None

    def children(self):
        """Tiến trình mang đánh dấu của lần chạy này, trừ server (fake_claude, tiến trình con khác)."""
        return [p for p in procs_of_root(self.root) if p != self.pid]

    def stop(self, timeout=20):
        """SIGTERM server (tắt êm) rồi dọn tiến trình con của nó."""
        kids = self.children()
        if self.running():
            try:
                os.kill(self.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                self.proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                os.kill(self.pid, signal.SIGKILL)
                self.proc.wait(timeout=10)
        terminate([p for p in set(kids) | set(self.children()) if p != self.pid], grace=3.0)

    def kill9(self, kill_children=True):
        """SIGKILL đúng PID server. kill_children=False để fake_claude sống tiếp (mô phỏng server bị kill)."""
        if not self.running():
            raise HarnessError("server không chạy")
        kids = self.children()
        os.kill(self.pid, signal.SIGKILL)
        self.proc.wait(timeout=10)
        if kill_children:
            terminate(kids, grace=0.0)
        return kids

    def restart(self, hard=False, kill_children=True):
        """Dừng (SIGTERM, hoặc SIGKILL nếu hard) rồi chạy lại cùng thư mục, DB, cổng."""
        if self.running():
            if hard:
                self.kill9(kill_children=kill_children)
            else:
                self.stop()
        elif kill_children:
            terminate(self.children(), grace=1.0)
        self.start()
        return self

    def cleanup(self):
        """Dừng mọi thứ do lần chạy này tạo ra, kiểm tra không còn sót rồi xóa thư mục tạm."""
        if self._closed:
            return
        self._closed = True
        try:
            if self.proc is not None and self.proc.poll() is None:
                self.stop()
            terminate(procs_of_root(self.root), grace=2.0)
            left = procs_of_root(self.root)
            if left:
                print(f"[harness] CẢNH BÁO: còn tiến trình sót {left}, giữ lại {self.root}", file=sys.stderr)
                return
        finally:
            if not self.keep_root and not procs_of_root(self.root):
                shutil.rmtree(self.root, ignore_errors=True)

    def __enter__(self):
        return self.start()

    def __exit__(self, *_exc):
        self.cleanup()

    # ------------------------------------------------------------ REST
    def request(self, method, path, payload=None, timeout=30):
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method,
                                     headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                body = r.read()
                status = r.status
        except urllib.error.HTTPError as e:
            body, status = e.read(), e.code
        try:
            return status, json.loads(body or b"{}")
        except ValueError:
            return status, {"raw": body.decode("utf-8", "replace")}

    def get(self, path, timeout=30):
        return self.request("GET", path, timeout=timeout)

    def post(self, path, payload=None, timeout=30):
        return self.request("POST", path, payload or {}, timeout=timeout)

    def put(self, path, payload=None, timeout=30):
        return self.request("PUT", path, payload or {}, timeout=timeout)

    # ------------------------------------------------------------ cấu hình
    def setup(self):
        """Hoàn tất khởi tạo: thư mục project + setup_completed (không cài tool, không đăng nhập)."""
        st, res = self.post("/api/setup/workspace", {"path": self.project})
        if st != 200 or res.get("ok") is False:
            raise HarnessError(f"setup/workspace lỗi {st}: {res}")
        st, res = self.post("/api/setup/complete")
        if st != 200 or res.get("ok") is False:
            raise HarnessError(f"setup/complete lỗi {st}: {res}")
        return res

    def configure_delegation(self, worker_model="claude-cli:fake-worker", **overrides):
        settings = {
            "enabled": True,
            "models": [{"model": worker_model, "enabled": True, "roleHint": "general", "maxConcurrent": 4}],
            "maxDepth": 1,
            "maxSubagents": 8,
            "maxConcurrentTotal": 4,
            "autoFallbackOnError": False,
            "autoApprovePlan": False,
            "defaultTimeoutSecs": 120,
            "maxTaskRetries": 2,
            "decisionTimeoutMins": 15,
            "maxVerifyRounds": 3,
        }
        settings.update(overrides)
        st, res = self.put("/api/delegation/settings", settings)
        if st != 200 or not res.get("ok"):
            raise HarnessError(f"delegation/settings lỗi {st}: {res}")
        return res.get("settings", settings)

    def chat(self, prompt, model="claude-cli:fake-pm", conversation_id="", wait=True, timeout=60, **extra):
        """Gửi một lượt chat giả. wait=True: chờ lượt xong, trả (response, session)."""
        body = {"prompt": prompt, "projectPath": self.project, "conversationId": conversation_id,
                "agentName": "", "model": model, "images": []}
        body.update(extra)
        st, res = self.post("/api/chat/send", body, timeout=timeout)
        if st != 200 or not res.get("ok"):
            raise HarnessError(f"chat/send lỗi {st}: {res}")
        cid = res.get("conversationId", "")
        if not wait:
            return res, None
        return res, self.wait_turn_done(cid, timeout=timeout)

    def streams(self):
        _, body = self.get("/api/streams")
        return body.get("activeStreams", {})

    def session(self, cid):
        return self.get("/api/session?id=" + cid)[1]

    def wait_turn_done(self, cid, timeout=60):
        def done():
            if self.streams().get(cid, {}).get("isRunning"):
                return None
            s = self.session(cid)
            return s if s.get("steps") and s.get("status") not in (None, "", "running") else None
        return self.wait_for(done, timeout, what=f"lượt của {cid} xong")

    def create_pm_conversation(self, model="claude-cli:fake-pm", noack=False, pm_flag=""):
        """Tạo conversation PM bằng lượt chat giả [[FAKE pm]] rồi bật PM mode."""
        flag = "noack" if noack else pm_flag
        mark = f"[[FAKE pm {flag}]]" if flag else "[[FAKE pm]]"
        res, _ = self.chat(f"Bắt đầu PM {mark}", model=model)
        cid = res["conversationId"]
        st, out = self.put("/api/delegation/pm-mode", {"conversationId": cid, "enabled": True})
        if st != 200 or not out.get("ok"):
            raise HarnessError(f"không bật được PM mode: {st} {out}")
        self.pm_conversation = cid
        return cid

    def bootstrap(self, **delegation):
        """setup + delegation + conversation PM. Trả conversation id của PM."""
        self.setup()
        self.configure_delegation(**delegation)
        return self.create_pm_conversation()

    # ------------------------------------------------------------ kế hoạch và sự kiện
    @staticmethod
    def task(task_id, prompt, depends_on=(), model="claude-cli:fake-worker", title=None, **extra):
        t = {"id": task_id, "title": title or task_id, "role": "worker", "model": model,
             "dependsOn": list(depends_on), "prompt": prompt, "acceptanceCriteria": ["fake"],
             "estimatedComplexity": "small"}
        t.update(extra)
        return t

    def submit_plan(self, tasks, parent=None, goal="Kế hoạch thử", verification_steps=("kiểm tra giả",)):
        parent = parent or self.pm_conversation
        st, res = self.post("/api/delegation/plan", {
            "parentConversationId": parent, "projectPath": self.project, "goal": goal,
            "assumptions": [], "verificationSteps": list(verification_steps), "tasks": tasks})
        if st != 200 or not res.get("ok"):
            raise HarnessError(f"nộp kế hoạch lỗi {st}: {res}")
        return res

    def approve(self, plan_id, enable_auto_approve=False):
        st, res = self.post("/api/delegation/plan/approve",
                            {"planId": plan_id, "enableAutoApprove": enable_auto_approve})
        if st != 200 or not res.get("ok"):
            raise HarnessError(f"duyệt kế hoạch lỗi {st}: {res}")
        return res

    def plan(self, parent=None):
        parent = parent or self.pm_conversation
        _, body = self.get(f"/api/delegation/plan?parentId={parent}")
        return body.get("plan") if body.get("ok") else None

    def events(self, parent=None):
        """Nhật ký sự kiện, peek=true: KHÔNG ack, thấy cả sự kiện đã ack."""
        parent = parent or self.pm_conversation
        st, body = self.get(f"/api/delegation/events?parentId={parent}&afterSeq=0&timeoutSecs=0&peek=true")
        if st != 200 or not body.get("ok"):
            raise HarnessError(f"events lỗi {st}: {body}")
        return body["events"]

    def event_kinds(self, parent=None):
        return [e.get("kind") for e in self.events(parent)]

    def pm_inbox_records(self):
        return read_jsonl(self.pm_inbox)

    def fake_log_records(self):
        return read_jsonl(self.fake_log)

    def wait_for(self, cond, timeout=30, interval=0.3, what="điều kiện"):
        """Gọi cond() tới khi trả giá trị khác rỗng/False. Hết giờ thì ném HarnessError kèm log cuối."""
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            last = cond()
            if last:
                return last
            if self.proc is not None and self.proc.poll() is not None and self.proc.returncode not in (None,):
                # server đã chết (ví dụ sau kill9): vẫn cho cond() thử, nhưng không treo vô hạn
                pass
            time.sleep(interval)
        raise HarnessError(f"hết {timeout}s chờ {what}. Sự kiện: {self.safe_kinds()}. Log server:\n"
                           + self.log_tail(15))

    def safe_kinds(self):
        try:
            return self.event_kinds() if self.pm_conversation else []
        except Exception:  # noqa: BLE001
            return []

    def check_main_server(self):
        return self.guard.check() if self.guard else (True, {"note": "chưa chụp trạng thái server gốc"})


def read_jsonl(path):
    out = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        out.append(json.loads(line))
                    except ValueError:
                        pass
    except OSError:
        pass
    return out


def _install_signal_cleanup():
    """Ctrl+C hay SIGTERM tới harness vẫn dọn server thử (atexit chạy khi thoát bằng sys.exit)."""
    def handler(signum, _frame):
        sys.exit(128 + signum)
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, handler)
        except ValueError:
            pass


_install_signal_cleanup()
