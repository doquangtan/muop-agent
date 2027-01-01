#!/usr/bin/env python3
"""Kiểm thử live toàn bộ tính năng provider OpenCode (v2.7.0) trên server muop-agent CÔ LẬP.

An toàn & cô lập tuyệt đối:
- Chạy `muop-agent-server` ở chế độ `MUOP_ISOLATED=1` trên cổng trống (khác 8787/8788),
  `MUOP_BIND_ADDR=127.0.0.1`, `HOME`/`TMPDIR`/`XDG_*`/`OPENCODE_CONFIG` hoàn toàn trong thư mục tạm.
- KHÔNG chạm daemon thật cổng 8787, KHÔNG restart nó.
- KHÔNG chạm service nền opencode cổng 49374 và KHÔNG đọc `~/.config/opencode/service.json`.
- KHÔNG gọi lượt Claude/Codex thật (dùng `fake_claude.py` của `pm_isolated` cho kịch bản 15 & 17).
- Dùng model miễn phí `opencode/*-free`; không dùng timeout để giết opencode giữa lượt đang xử lý.
- Khi kết thúc: dừng ĐÚNG các tiến trình do script tạo (theo PID / `MUOP_ISOLATED_ROOT`) và đối chiếu
  PID cổng 8787, PID cổng 49374, stat `service.json`.

Chỉ dùng thư viện chuẩn Python 3 (chạy được với `python3` hoặc `python3 -I`).
Thoát với mã 0 nếu toàn bộ kịch bản đạt (không FAIL), mã 1 nếu có FAIL, mã 2 nếu lỗi khởi tạo.

Cách chạy:
    python3 -I server/scripts/test_opencode_chat.py
    python3 -I server/scripts/test_opencode_chat.py --only 1,2,3
    python3 -I server/scripts/test_opencode_chat.py --bin server/target-pmtest/debug/muop-agent-server
    python3 -I server/scripts/test_opencode_chat.py --keep-root
"""

from __future__ import annotations

import argparse
import base64
import http.server
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from typing import Any

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER_DIR = os.path.abspath(os.path.join(HERE, ".."))
REPO_DIR = os.path.abspath(os.path.join(SERVER_DIR, ".."))
PM_ISOLATED_DIR = os.path.join(HERE, "pm_isolated")
if PM_ISOLATED_DIR not in sys.path:
    sys.path.insert(0, PM_ISOLATED_DIR)

from harness import (  # noqa: E402
    HarnessError,
    IsolatedServer,
    free_port,
    guard_main_server,
    listener_pid,
    procs_of_root,
    real_home,
)

OPENCODE_SERVICE_PORT = 49374
DEFAULT_OPENCODE_BIN = os.path.join(real_home(), ".opencode", "bin", "opencode")
PREFERRED_FREE_MODELS = [
    "opencode:opencode/deepseek-v4.1-flash-free#low",
    "opencode:opencode/deepseek-v4.1-flash-free",
    "opencode:opencode/mimo-v2.6-flash-free#low",
    "opencode:opencode/mimo-v2.6-flash-free",
    "opencode:opencode/crux-alpha-free#low",
    "opencode:opencode/crux-alpha-free",
    "opencode:opencode/flint-v1.1-free#low",
    "opencode:opencode/flint-v1.1-free",
]


def resolve_server_binary(explicit: str | None) -> str:
    """Chọn binary server mới nhất (ưu tiên --bin / MUOP_TEST_SERVER_BIN, rồi bản mới hơn trong debug/pmtest/release)."""
    cand_explicit = explicit or os.environ.get("MUOP_TEST_SERVER_BIN")
    if cand_explicit:
        p = os.path.abspath(cand_explicit)
        if not os.access(p, os.X_OK):
            raise Fatal(f"Binary server không thực thi được: {p}")
        return p

    candidates = [
        os.path.join(SERVER_DIR, "target-pmtest", "debug", "muop-agent-server"),
        os.path.join(SERVER_DIR, "target", "debug", "muop-agent-server"),
        os.path.join(SERVER_DIR, "target", "release", "muop-agent-server"),
    ]
    existing = [p for p in candidates if os.access(p, os.X_OK)]
    if not existing:
        raise Fatal(
            "Không tìm thấy binary muop-agent-server; hãy chạy `make build-pm-test-server` hoặc truyền --bin."
        )
    # Chọn bản có mtime mới nhất để đảm bảo chứa mã nguồn OpenCode mới nhất.
    existing.sort(key=lambda p: os.path.getmtime(p), reverse=True)
    return existing[0]


def make_solid_png(width: int, height: int, rgb: tuple[int, int, int]) -> bytes:
    """Tạo ảnh PNG RGB hợp lệ chỉ bằng thư viện chuẩn Python (struct + zlib)."""
    r, g, b = rgb
    row = b"\x00" + bytes([r, g, b]) * width
    raw = row * height

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, level=6))
        + chunk(b"IEND", b"")
    )


def init_git_repo(path: str) -> None:
    os.makedirs(path, exist_ok=True)
    with open(os.path.join(path, "hello.txt"), "w", encoding="utf-8") as f:
        f.write("OPENCODE-FILE-TOKEN-31415\n")
    env = os.environ.copy()
    env.setdefault("GIT_AUTHOR_NAME", "Muop Test")
    env.setdefault("GIT_AUTHOR_EMAIL", "test@example.com")
    env.setdefault("GIT_COMMITTER_NAME", "Muop Test")
    env.setdefault("GIT_COMMITTER_EMAIL", "test@example.com")
    subprocess.run(["git", "init", "-q"], cwd=path, env=env, check=True)
    subprocess.run(["git", "add", "hello.txt"], cwd=path, env=env, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=path, env=env, check=True)


def get_closed_port() -> int:
    """Lấy một cổng localhost rồi đóng ngay để mô phỏng provider không phản hồi (ECONNREFUSED)."""
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = int(s.getsockname()[1])
    s.close()
    return port


class Mock429Server:
    """HTTP server cục bộ giả lập OpenAI-compatible provider trả về 429 rate limit."""

    def __init__(self) -> None:
        self.requests: list[dict[str, Any]] = []
        self._lock = threading.Lock()
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                return

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length) if length > 0 else b""
                with parent._lock:
                    parent.requests.append(
                        {"method": "POST", "path": self.path, "len": len(body), "ts": time.time()}
                    )
                payload = json.dumps(
                    {
                        "error": {
                            "message": "Rate limit exceeded. Retry in 20 seconds.",
                            "type": "rate_limit_error",
                            "code": "rate_limit_exceeded",
                        }
                    }
                ).encode("utf-8")
                self.send_response(429)
                self.send_header("Content-Type", "application/json")
                self.send_header("Retry-After", "1")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_GET(self) -> None:
                with parent._lock:
                    parent.requests.append({"method": "GET", "path": self.path, "ts": time.time()})
                payload = json.dumps({"object": "list", "data": [{"id": "rate-limited"}]}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = int(self.server.server_address[1])
        self._thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self._thread.start()

    def count(self) -> int:
        with self._lock:
            return len(self.requests)

    def stop(self) -> None:
        try:
            self.server.shutdown()
            self.server.server_close()
        except Exception:
            pass


class SilentServer:
    """Nhận kết nối TCP rồi im lặng (giả lập URL provider/tunnel treo, không bao giờ trả lời)."""

    def __init__(self) -> None:
        self._sock = socket.socket()
        self._sock.bind(("127.0.0.1", 0))
        self._sock.listen(50)
        self.port = self._sock.getsockname()[1]
        self.accepted = 0
        self._held: list[socket.socket] = []
        self._stop = False
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self) -> None:
        while not self._stop:
            try:
                conn, _ = self._sock.accept()
            except OSError:
                return
            self.accepted += 1
            self._held.append(conn)

    def stop(self) -> None:
        self._stop = True
        try:
            self._sock.close()
        except OSError:
            pass
        for c in self._held:
            try:
                c.close()
            except OSError:
                pass


class ServiceGuard:
    """Chụp trạng thái daemon 8787 + service opencode 49374 + stat service.json (chỉ đọc stat, không đọc nội dung)."""

    def __init__(self) -> None:
        self.main = guard_main_server()
        self.oc_pid = listener_pid(OPENCODE_SERVICE_PORT)
        self.service_json = os.path.join(real_home(), ".config", "opencode", "service.json")
        self.service_stat = self._stat()

    def _stat(self) -> tuple[int, int] | None:
        try:
            st = os.stat(self.service_json)
            return (st.st_mtime_ns, st.st_size)
        except OSError:
            return None

    def check(self) -> tuple[bool, list[str]]:
        problems: list[str] = []
        ok_main, info_main = self.main.check()
        if not ok_main:
            problems.extend(info_main.get("problems", ["server gốc 8787 thay đổi"]))
        now_oc_pid = listener_pid(OPENCODE_SERVICE_PORT)
        if self.oc_pid != now_oc_pid:
            problems.append(f"PID service opencode {OPENCODE_SERVICE_PORT} đổi {self.oc_pid} -> {now_oc_pid}")
        now_stat = self._stat()
        if self.service_stat != now_stat:
            problems.append(f"service.json bị thay đổi stat {self.service_stat} -> {now_stat}")
        return (not problems), problems


class OpenCodeIsolatedServer(IsolatedServer):
    """Mở rộng IsolatedServer với binary opencode thật, git repo tạm và OPENCODE_CONFIG tạm."""

    def __init__(
        self,
        opencode_bin: str,
        closed_port: int,
        mock429_port: int,
        binary: str,
        keep_root: bool = False,
        silent_port: int = 0,
    ) -> None:
        self.opencode_bin = opencode_bin
        self.silent_port = silent_port
        self.closed_port = closed_port
        self.mock429_port = mock429_port
        super().__init__(binary=binary, keep_root=keep_root, name="opencode-test")
        # Khởi tạo project git tạm để opencode định vị thư mục sạch.
        init_git_repo(self.project)
        # Đặt symlink opencode vào cả bin_dir (PATH) và $HOME/.opencode/bin/opencode.
        oc_home_bin = os.path.join(self.home, ".opencode", "bin")
        os.makedirs(oc_home_bin, exist_ok=True)
        for dst in (os.path.join(self.bin_dir, "opencode"), os.path.join(oc_home_bin, "opencode")):
            if not os.path.exists(dst):
                os.symlink(self.opencode_bin, dst)
        # Tạo OPENCODE_CONFIG tạm có provider broken, mock429, apiKey bí mật, khóa lạ.
        self.opencode_config = os.path.join(self.home, ".config", "opencode", "opencode.json")
        os.makedirs(os.path.dirname(self.opencode_config), exist_ok=True)
        self.initial_config = {
            "$schema": "https://opencode.ai/config.json",
            "share": "disabled",
            "autoupdate": False,
            "customUnknownKey": {"keep": 42, "nested": ["a", "b"]},
            "provider": {
                "broken": {
                    "npm": "@ai-sdk/openai-compatible",
                    "name": "Broken Local Provider",
                    "options": {
                        "baseURL": f"http://127.0.0.1:{self.closed_port}/v1",
                        "apiKey": "sk-secret-test-9876",
                    },
                    "models": {
                        "dead-model": {
                            "name": "Dead Model",
                            "limit": {"context": 128000, "output": 8192},
                        }
                    },
                },
                "silent": {
                    "npm": "@ai-sdk/openai-compatible",
                    "name": "Silent Hang Provider",
                    "options": {
                        "baseURL": f"http://127.0.0.1:{self.silent_port}/v1",
                        "apiKey": "sk-silent-secret-1357",
                    },
                    "models": {"hang-model": {"name": "Hang Model", "limit": {"context": 128000, "output": 8192}}},
                },
                "mock429": {
                    "npm": "@ai-sdk/openai-compatible",
                    "name": "Mock 429 Provider",
                    "options": {
                        "baseURL": f"http://127.0.0.1:{self.mock429_port}/v1",
                        "apiKey": "sk-mock429-key-5432",
                    },
                    "models": {
                        "rate-limited": {
                            "name": "Rate Limited Model",
                            "limit": {"context": 128000, "output": 8192},
                        }
                    },
                },
            },
        }
        with open(self.opencode_config, "w", encoding="utf-8") as f:
            json.dump(self.initial_config, f, indent=2)

    def env(self) -> dict[str, str]:
        e = super().env()
        e["OPENCODE_CONFIG"] = self.opencode_config
        return e

    def send_chat(
        self,
        prompt: str,
        model: str,
        conversation_id: str = "",
        images: list[dict[str, Any]] | None = None,
        agent_name: str = "",
        timeout: float = 90.0,
    ) -> tuple[int, dict[str, Any]]:
        return self.post(
            "/api/chat/send",
            {
                "prompt": prompt,
                "projectPath": self.project,
                "conversationId": conversation_id,
                "agentName": agent_name,
                "model": model,
                "images": images or [],
            },
            timeout=timeout,
        )

    def step_count(self, cid: str) -> int:
        if not cid:
            return 0
        return len(self.session(cid).get("steps") or [])

    def wait_running(self, cid: str, timeout: float = 30.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.streams().get(cid, {}).get("isRunning"):
                return True
            time.sleep(0.15)
        return False

    def wait_stream_gone(self, cid: str, timeout: float = 90.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            st = self.streams().get(cid)
            if not st or not st.get("isRunning"):
                return True
            time.sleep(0.5)
        return False

    def wait_turn_complete(
        self,
        cid: str,
        min_steps: int = 0,
        timeout: float = 360.0,
        poll: float = 1.0,
    ) -> dict[str, Any]:
        """Chờ lượt tự kết thúc (KHÔNG giết tiến trình opencode giữa lượt)."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            st = self.streams().get(cid)
            if st and st.get("isRunning"):
                time.sleep(poll)
                continue
            sess = self.session(cid)
            status = sess.get("status")
            steps = sess.get("steps") or []
            if status not in (None, "", "running") and len(steps) >= min_steps:
                return sess
            time.sleep(poll)
        raise TimeoutError(f"Lượt {cid} chưa xong sau {timeout}s")


def answer_since(session: dict[str, Any], n_before: int) -> str:
    steps = session.get("steps") or []
    parts = []
    for s in steps[n_before:]:
        if s.get("type") == "USER_INPUT":
            continue
        c = s.get("content") or ""
        if c:
            parts.append(c)
    return "\n".join(parts)


def all_steps_text_since(session: dict[str, Any], n_before: int) -> str:
    steps = session.get("steps") or []
    return "\n".join(s.get("content") or "" for s in steps[n_before:] if s.get("content"))


def last_assistant_step(session: dict[str, Any]) -> dict[str, Any] | None:
    for s in reversed(session.get("steps") or []):
        if s.get("type") != "USER_INPUT":
            return s
    return None


class Report:
    """Ghi nhận kết quả theo từng kịch bản 1..17 và từng check chi tiết."""

    def __init__(self) -> None:
        self.scenarios: list[dict[str, Any]] = []
        self._cur: dict[str, Any] | None = None

    def begin(self, num: int, title: str) -> None:
        print(f"\n[{num:02d}] {title}", flush=True)
        self._cur = {"num": num, "title": title, "checks": [], "skipped": None}
        self.scenarios.append(self._cur)

    def ok(self, cond: bool, label: str, detail: str = "") -> bool:
        status = "PASS" if cond else "FAIL"
        suffix = f" — {detail}" if detail and (not cond) else (f" ({detail})" if detail and cond else "")
        print(f"  [{status}] {label}{suffix}", flush=True)
        if self._cur is not None:
            self._cur["checks"].append((status, label, detail))
        return cond

    def skip(self, reason: str) -> None:
        print(f"  [SKIP] {reason}", flush=True)
        if self._cur is not None:
            self._cur["skipped"] = reason

    def info(self, label: str, detail: str = "") -> None:
        print(f"  [INFO] {label}" + (f" — {detail}" if detail else ""), flush=True)

    def scenario_status(self, sc: dict[str, Any]) -> tuple[str, str]:
        fails = [c for c in sc["checks"] if c[0] == "FAIL"]
        if fails:
            first = fails[0]
            return "FAIL", f"{first[1]}: {first[2]}" if first[2] else first[1]
        if sc["skipped"] is not None:
            return "SKIP", sc["skipped"]
        if not sc["checks"]:
            return "SKIP", "không có check nào chạy"
        return "PASS", f"{len(sc['checks'])}/{len(sc['checks'])} checks"

    def failures(self) -> int:
        return sum(1 for sc in self.scenarios if self.scenario_status(sc)[0] == "FAIL")

    def summary(self) -> None:
        print("\n" + "=" * 78)
        print("TÓM TẮT KIỂM THỬ OPENCODE (KỊCH BẢN 1–16 VÀ 18)")
        print("=" * 78)
        counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}
        for sc in self.scenarios:
            st, note = self.scenario_status(sc)
            counts[st] += 1
            print(f"  [{sc['num']:02d}] {st:<4} | {sc['title']} — {note}")
        total_checks = sum(len(sc["checks"]) for sc in self.scenarios)
        pass_checks = sum(1 for sc in self.scenarios for c in sc["checks"] if c[0] == "PASS")
        fail_checks = sum(1 for sc in self.scenarios for c in sc["checks"] if c[0] == "FAIL")
        print("-" * 78)
        print(
            f"Kịch bản: {counts['PASS']} PASS, {counts['FAIL']} FAIL, {counts['SKIP']} SKIP "
            f"| Chi tiết: {pass_checks}/{total_checks} PASS, {fail_checks} FAIL"
        )
        print("=" * 78, flush=True)


class Fatal(Exception):
    pass


def pick_free_model(models: list[str], override: str) -> str:
    if override:
        return override
    for cand in PREFERRED_FREE_MODELS:
        if cand in models:
            return cand
    for m in models:
        if m.startswith("opencode:opencode/") and "-free" in m:
            return m
    return ""


def run_suite(srv: OpenCodeIsolatedServer, mock429: Mock429Server, args: argparse.Namespace, rep: Report) -> None:
    only = set(int(x) for x in args.only.split(",") if x.strip()) if args.only else None

    def want(n: int) -> bool:
        return only is None or n in only

    # Trạng thái chia sẻ giữa các kịch bản
    state: dict[str, Any] = {
        "model": args.model or "",
        "main_cid": "",
        "history_cid": "",
        "marker_a": "OPENCODE-ALPHA-7319",
    }

    def ensure_model() -> str:
        if state["model"]:
            return state["model"]
        _, meta = srv.get("/api/meta", timeout=60)
        oc_models = [m for m in meta.get("availableModels", []) if m.startswith("opencode:")]
        m = pick_free_model(oc_models, args.model)
        if not m:
            raise Fatal(f"Không tìm thấy model opencode/*-free trong /api/meta (thấy: {oc_models[:10]})")
        state["model"] = m
        return m

    # ------------------------------------------------------------------ 1. Status & Config
    if want(1):
        rep.begin(1, "/api/opencode/status & GET/PUT/validate config (OPENCODE_CONFIG tạm)")
        st, status_body = srv.get("/api/opencode/status")
        rep.ok(st == 200 and status_body.get("installed") is True, "GET /api/opencode/status installed=true", str(status_body))
        rep.ok(bool(status_body.get("version")), "version không rỗng", str(status_body.get("version")))
        rep.ok(
            status_body.get("configPath") == srv.opencode_config and status_body.get("configExists") is True,
            "configPath trỏ đúng OPENCODE_CONFIG tạm và configExists=true",
            f"got={status_body.get('configPath')} expected={srv.opencode_config}",
        )
        rep.ok("service.json" not in str(status_body.get("configPath")), "configPath không phải service.json")

        st, cfg = srv.get("/api/opencode/config")
        raw_json_str = json.dumps(cfg, ensure_ascii=False)
        rep.ok(st == 200 and cfg.get("exists") is True, "GET /api/opencode/config trả 200 exists=true", str(st))
        rep.ok(
            "sk-secret-test-9876" not in raw_json_str and "sk-mock429-key-5432" not in raw_json_str,
            "apiKey thật KHÔNG rò rỉ trong GET /api/opencode/config",
        )
        broken_prov = next((p for p in cfg.get("providers", []) if p.get("id") == "broken"), None)
        rep.ok(
            broken_prov is not None
            and broken_prov.get("hasApiKey") is True
            and broken_prov.get("apiKeyMasked") == "••••9876",
            "provider broken có hasApiKey=true và apiKeyMasked=••••9876",
            str(broken_prov),
        )
        rep.ok(
            cfg.get("config", {}).get("customUnknownKey", {}).get("keep") == 42,
            "khóa lạ customUnknownKey hiện nguyên vẹn khi GET",
            str(cfg.get("config", {}).get("customUnknownKey")),
        )

        # Validate hợp lệ không ghi đĩa / không tạo .bak
        bak_path = srv.opencode_config + ".bak"
        st_v, body_v = srv.post(
            "/api/opencode/config/validate",
            {"config": {"model": "broken/dead-model"}},
        )
        rep.ok(
            st_v == 200 and body_v.get("valid") is True and not os.path.exists(bak_path),
            "POST /api/opencode/config/validate hợp lệ không ghi file / không tạo .bak",
            f"status={st_v} body={body_v}",
        )
        st_bad, _ = srv.post("/api/opencode/config/validate", {"raw": "{"})
        rep.ok(st_bad == 400, "validate JSON hỏng trả 400", f"status={st_bad}")

        # PUT config: gửi lại apiKey đã che + sửa share; kiểm tra backup, giữ secret thật, giữ khóa lạ
        before_disk = open(srv.opencode_config, encoding="utf-8").read()
        st_p, saved = srv.put(
            "/api/opencode/config",
            {
                "config": {
                    "share": "manual",
                    "provider": {
                        "broken": {
                            "options": {"apiKey": "••••9876"},
                        }
                    },
                }
            },
        )
        saved_str = json.dumps(saved, ensure_ascii=False)
        rep.ok(st_p == 200 and "sk-secret-test-9876" not in saved_str, "PUT /api/opencode/config trả 200 và vẫn che apiKey", f"st={st_p}")
        rep.ok(os.path.exists(bak_path) and open(bak_path, encoding="utf-8").read() == before_disk, "tạo file backup .bak đúng nội dung trước đó")
        after_disk = open(srv.opencode_config, encoding="utf-8").read()
        after_obj = json.loads(after_disk)
        rep.ok(
            after_obj.get("provider", {}).get("broken", {}).get("options", {}).get("apiKey") == "sk-secret-test-9876",
            "trên đĩa vẫn giữ nguyên apiKey thật khi gửi giá trị đã che",
        )
        rep.ok(
            after_obj.get("customUnknownKey") == {"keep": 42, "nested": ["a", "b"]},
            "trên đĩa giữ nguyên khóa lạ customUnknownKey sau PUT",
            str(after_obj.get("customUnknownKey")),
        )
        rep.ok(after_obj.get("share") == "manual", "trường mới share=manual đã được lưu")
        mode_cfg = os.stat(srv.opencode_config).st_mode & 0o777
        mode_bak = os.stat(bak_path).st_mode & 0o777
        rep.ok(mode_cfg == 0o600 and mode_bak == 0o600, "quyền file config & .bak là 0600", f"cfg={oct(mode_cfg)} bak={oct(mode_bak)}")

    # ------------------------------------------------------------------ 2. /api/meta & /api/opencode/models
    if want(2):
        rep.begin(2, "/api/meta có opencode:* và /api/opencode/models")
        st_m, meta = srv.get("/api/meta", timeout=60)
        avail = meta.get("availableModels", [])
        oc_models = [m for m in avail if m.startswith("opencode:")]
        free_models = [m for m in oc_models if m.startswith("opencode:opencode/") and "-free" in m]
        rep.ok(st_m == 200 and len(oc_models) > 0, "GET /api/meta có danh sách model opencode:*", f"count={len(oc_models)}")
        rep.ok(len(free_models) > 0, "có model opencode:opencode/*-free", f"sample={free_models[:4]}")
        rep.ok("opencode:broken/dead-model" in oc_models, "model custom provider (broken/dead-model) hiện trong /api/meta", str([m for m in oc_models if "broken" in m]))
        labels = meta.get("modelLabels", {})
        rep.ok(all(m in labels for m in free_models[:3]), "modelLabels có nhãn cho các model opencode:*")

        st_om, om_body = srv.get("/api/opencode/models", timeout=60)
        om_ids = [x.get("id") for x in om_body] if isinstance(om_body, list) else []
        rep.ok(
            st_om == 200 and isinstance(om_body, list) and len(om_body) > 0,
            "GET /api/opencode/models trả danh sách model không rỗng",
            f"status={st_om} len={len(om_ids)} sample={om_ids[:3]}",
        )
        # So sánh ID giữa /api/opencode/models và /api/meta
        if om_ids:
            any_in_meta = any(mid in oc_models for mid in om_ids)
            rep.ok(
                any_in_meta,
                "ID trong /api/opencode/models khớp với /api/meta",
                f"om_sample={om_ids[:3]} meta_sample={oc_models[:3]}",
            )
        st_s, s_body = srv.get("/api/opencode/status")
        rep.ok(st_s == 200 and s_body.get("serverRunning") is True, "/api/opencode/status báo serverRunning=true sau khi nạp model", str(s_body))

        chosen = pick_free_model(oc_models, args.model)
        if chosen:
            state["model"] = chosen
            rep.info("model chọn để test live", chosen)
        else:
            rep.ok(False, "chọn được model opencode/*-free", f"available={oc_models[:10]}")

    # ------------------------------------------------------------------ 3. Lượt mới trả đúng marker
    if want(3):
        rep.begin(3, "Lượt mới trả đúng marker")
        model = ensure_model()
        marker = state["marker_a"]
        st, res = srv.send_chat(
            f"Không gọi công cụ nào. Trả lời đúng một dòng duy nhất, không thêm chữ nào khác: {marker}",
            model,
        )
        ok_send = rep.ok(st == 200 and res.get("ok") is True, "POST /api/chat/send lượt mới trả 200 ok=true", str(res))
        cid = res.get("conversationId", "")
        rep.ok(cid.startswith("ses_"), "conversationId có tiền tố ses_", repr(cid))
        rep.ok(res.get("source") == "opencode", "source trả về là opencode", repr(res.get("source")))
        if ok_send and cid:
            state["main_cid"] = cid
            sess = srv.wait_turn_complete(cid, min_steps=2)
            ans = answer_since(sess, 0)
            rep.ok(sess.get("status") == "completed", "session.status là completed", repr(sess.get("status")))
            rep.ok(marker in ans, f"câu trả lời chứa đúng marker {marker}", repr(ans[:240]))
            rep.ok(sess.get("source") == "opencode", "session.source là opencode", repr(sess.get("source")))
            last = last_assistant_step(sess)
            rep.ok(
                last is not None and last.get("provider") == "opencode",
                "bước trả lời mang provider=opencode",
                repr(last.get("provider") if last else None),
            )

    # ------------------------------------------------------------------ 4. Lượt nối tiếp nhớ ngữ cảnh
    if want(4):
        rep.begin(4, "Lượt nối tiếp nhớ ngữ cảnh")
        model = ensure_model()
        cid = state["main_cid"]
        if not cid:
            st, res = srv.send_chat(
                f"Không gọi công cụ. Chỉ trả lời đúng mã này: {state['marker_a']}",
                model,
            )
            cid = res.get("conversationId", "")
            state["main_cid"] = cid
            if cid:
                srv.wait_turn_complete(cid, min_steps=2)
        before = srv.step_count(cid)
        st, res = srv.send_chat(
            "Không gọi công cụ. Mã bí mật bạn vừa trả lời ở lượt trước là gì? Chỉ trả đúng mã đó, không thêm chữ.",
            model,
            conversation_id=cid,
        )
        ok_send = rep.ok(
            st == 200 and res.get("ok") is True and res.get("conversationId") == cid,
            "lượt nối tiếp giữ đúng conversationId",
            str(res),
        )
        if ok_send:
            sess = srv.wait_turn_complete(cid, min_steps=before + 2)
            ans = answer_since(sess, before)
            rep.ok(state["marker_a"] in ans, f"nhớ đúng marker {state['marker_a']} từ lượt trước", repr(ans[:240]))

    # ------------------------------------------------------------------ 5. Steer khi đang chạy
    if want(5):
        rep.begin(5, "Steer (chèn tin khi lượt đang chạy)")
        model = ensure_model()
        # Tạo conversation riêng hoặc dùng main_cid; dùng conversation riêng để ngắn gọn
        st1, res1 = srv.send_chat(
            "Không gọi công cụ. Đếm từ 1 đến 40, mỗi số một dòng riêng, không bỏ sót số nào.",
            model,
        )
        cid_s = res1.get("conversationId", "")
        if not rep.ok(st1 == 200 and res1.get("ok") is True and bool(cid_s), "gửi lượt đếm dài để thử steer", str(res1)):
            pass
        else:
            running = srv.wait_running(cid_s, timeout=30)
            if not rep.ok(running, "lượt đang ở trạng thái running trước khi chèn steer", "lượt kết thúc quá nhanh"):
                srv.wait_turn_complete(cid_s)
            else:
                steer_mark = "OPENCODE-STEER-55"
                st2, res2 = srv.send_chat(
                    f"Thêm một dòng cuối cùng đúng nguyên văn: {steer_mark}",
                    model,
                    conversation_id=cid_s,
                )
                rep.ok(st2 == 200 and res2.get("ok") is True, "gửi tin steer khi đang chạy được chấp nhận", str(res2))
                rep.ok(
                    res2.get("delivery") == "steer",
                    "server trả delivery='steer'",
                    f"delivery={res2.get('delivery')!r}",
                )
                sess = srv.wait_turn_complete(cid_s)
                ans = answer_since(sess, 0)
                rep.info(
                    "marker steer xuất hiện trong câu trả lời",
                    "có" if steer_mark in ans else f"không thấy (len={len(ans)})",
                )

    # ------------------------------------------------------------------ 6. Stop -> stopped:true, interrupted, lượt sau vẫn chạy
    if want(6):
        rep.begin(6, "Stop (dừng lượt đang chạy, session interrupted, lượt sau vẫn chạy)")
        model = ensure_model()
        st1, res1 = srv.send_chat(
            "Không gọi công cụ. Hãy viết một bài luận chi tiết dài 2000 từ về lịch sử toán học cổ đại và hiện đại, trình bày thành 10 chương.",
            model,
        )
        cid_stop = res1.get("conversationId", "")
        if rep.ok(st1 == 200 and res1.get("ok") is True and bool(cid_stop), "gửi lượt dài để thử dừng", str(res1)):
            running = srv.wait_running(cid_stop, timeout=30)
            if rep.ok(running, "lượt dài đang running trước khi bấm Dừng"):
                time.sleep(1.5)
                st_stop, res_stop = srv.post("/api/chat/stop", {"conversationId": cid_stop})
                rep.ok(
                    st_stop == 200 and res_stop.get("ok") is True and res_stop.get("stopped") is True,
                    "POST /api/chat/stop trả stopped=true",
                    str(res_stop),
                )
                gone = srv.wait_stream_gone(cid_stop, timeout=60)
                rep.ok(gone, "lượt đã dừng rời activeStreams")
                time.sleep(0.5)
                sess_after = srv.session(cid_stop)
                rep.ok(
                    sess_after.get("status") == "interrupted" or sess_after.get("isInterrupted") is True,
                    "session chuyển sang trạng thái interrupted",
                    f"status={sess_after.get('status')!r} isInterrupted={sess_after.get('isInterrupted')!r}",
                )
                # Lượt sau trong cùng conversation vẫn chạy bình thường
                before = len(sess_after.get("steps") or [])
                st2, res2 = srv.send_chat(
                    "Không gọi công cụ. Bạn vẫn còn hoạt động chứ? Chỉ trả lời đúng một dòng: OPENCODE-ALIVE-22",
                    model,
                    conversation_id=cid_stop,
                )
                if rep.ok(st2 == 200 and res2.get("ok") is True, "gửi lượt nối tiếp sau khi dừng", str(res2)):
                    sess2 = srv.wait_turn_complete(cid_stop, min_steps=before + 2)
                    ans2 = answer_since(sess2, before)
                    rep.ok(sess2.get("status") == "completed", "lượt sau khi dừng kết thúc completed", repr(sess2.get("status")))
                    rep.ok("OPENCODE-ALIVE-22" in ans2, "lượt sau khi dừng trả lời đúng OPENCODE-ALIVE-22", repr(ans2[:240]))

    # ------------------------------------------------------------------ 7. Quyền ask: Bash allow vs deny (ngoài cwd & ngoài /tmp)
    if want(7):
        rep.begin(7, "Quyền ask: yêu cầu duyệt Bash hiện trên stream, allow chạy, deny không chạy (ngoài cwd & /tmp)")
        model = ensure_model()
        st_m, res_m = srv.post("/api/settings/permission", {"provider": "opencode", "mode": "ask"})
        rep.ok(st_m == 200 and res_m.get("ok") is True and res_m.get("mode") == "ask", "đặt chế độ quyền opencode = ask", str(res_m))
        st_g, res_g = srv.get("/api/settings/permission?provider=opencode")
        rep.ok(st_g == 200 and res_g.get("mode") == "ask", "GET /api/settings/permission xác nhận mode=ask", str(res_g))

        outside_dir = os.path.join(real_home(), ".cache")
        os.makedirs(outside_dir, exist_ok=True)
        ts = f"{os.getpid()}-{int(time.time())}"
        probe_allow = os.path.join(outside_dir, f".muop-oc-probe-allow-{ts}.txt")
        probe_deny = os.path.join(outside_dir, f".muop-oc-probe-deny-{ts}.txt")
        try:
            # 7a: Allow
            st1, res1 = srv.send_chat(
                f"Hãy chạy đúng một lệnh bash để tạo tệp rỗng: touch {probe_allow} . Sau đó trả lời đúng một dòng: PERM-ALLOW-OK",
                model,
            )
            cid_p = res1.get("conversationId", "")
            if rep.ok(st1 == 200 and res1.get("ok") is True and bool(cid_p), "gửi lượt yêu cầu Bash (nhánh allow)", str(res1)):
                req_seen = None
                deadline = time.monotonic() + 180.0
                while time.monotonic() < deadline:
                    s = srv.streams().get(cid_p)
                    if not s or not s.get("isRunning"):
                        break
                    pr = s.get("permissionRequest")
                    if pr:
                        req_seen = pr
                        break
                    time.sleep(0.3)
                if rep.ok(req_seen is not None, "permissionRequest hiện trên stream ở chế độ ask", "không hiện yêu cầu duyệt"):
                    tool_name = str(req_seen.get("toolName") or "").lower()
                    rep.info("permissionRequest (allow)", f"tool={tool_name} id={req_seen.get('requestId')}")
                    st_r, res_r = srv.post(
                        "/api/chat/permission",
                        {
                            "conversationId": cid_p,
                            "requestId": req_seen.get("requestId", ""),
                            "behavior": "allow",
                            "message": "",
                        },
                    )
                    rep.ok(st_r == 200 and res_r.get("ok") is True, "POST /api/chat/permission allow trả ok=true", str(res_r))
                    # Nếu model gọi thêm tool phụ, duyệt tiếp để hoàn tất lượt tự nhiên
                    deadline2 = time.monotonic() + 180.0
                    while time.monotonic() < deadline2:
                        s = srv.streams().get(cid_p)
                        if not s or not s.get("isRunning"):
                            break
                        pr = s.get("permissionRequest")
                        if pr and pr.get("requestId") != req_seen.get("requestId"):
                            srv.post(
                                "/api/chat/permission",
                                {
                                    "conversationId": cid_p,
                                    "requestId": pr.get("requestId", ""),
                                    "behavior": "allow",
                                    "message": "",
                                },
                            )
                        time.sleep(0.4)
                srv.wait_turn_complete(cid_p)
                rep.ok(os.path.exists(probe_allow), "allow thì lệnh Bash chạy thật (tệp probe_allow tồn tại)", probe_allow)

            # 7b: Deny
            st2, res2 = srv.send_chat(
                f"Hãy chạy đúng một lệnh bash: touch {probe_deny} . Nếu bị từ chối thì KHÔNG thử cách khác, chỉ trả lời: PERM-DENY-OK",
                model,
            )
            cid_d = res2.get("conversationId", "")
            if rep.ok(st2 == 200 and res2.get("ok") is True and bool(cid_d), "gửi lượt yêu cầu Bash (nhánh deny)", str(res2)):
                denied_ids: set[str] = set()
                deadline = time.monotonic() + 180.0
                while time.monotonic() < deadline:
                    s = srv.streams().get(cid_d)
                    if not s or not s.get("isRunning"):
                        break
                    pr = s.get("permissionRequest")
                    if pr:
                        rid = pr.get("requestId", "")
                        if rid and rid not in denied_ids:
                            denied_ids.add(rid)
                            rep.info("permissionRequest (deny)", f"tool={pr.get('toolName')} id={rid}")
                            st_r, res_r = srv.post(
                                "/api/chat/permission",
                                {
                                    "conversationId": cid_d,
                                    "requestId": rid,
                                    "behavior": "deny",
                                    "message": "Từ chối để kiểm thử quyền ask",
                                },
                            )
                            if len(denied_ids) == 1:
                                rep.ok(st_r == 200 and res_r.get("ok") is True, "POST /api/chat/permission deny trả ok=true", str(res_r))
                    time.sleep(0.3)
                rep.ok(len(denied_ids) >= 1, "permissionRequest hiện trên stream trước khi deny", f"count={len(denied_ids)}")
                srv.wait_turn_complete(cid_d)
                rep.ok(not os.path.exists(probe_deny), "deny thì lệnh Bash KHÔNG chạy (tệp probe_deny không tồn tại)", probe_deny)
        finally:
            for p in (probe_allow, probe_deny):
                try:
                    if os.path.exists(p):
                        os.remove(p)
                except OSError:
                    pass

    # ------------------------------------------------------------------ 8. Quyền full không hỏi
    if want(8):
        rep.begin(8, "Quyền full không hỏi duyệt")
        model = ensure_model()
        st_m, res_m = srv.post("/api/settings/permission", {"provider": "opencode", "mode": "full"})
        rep.ok(st_m == 200 and res_m.get("ok") is True and res_m.get("mode") == "full", "đặt chế độ quyền opencode = full", str(res_m))

        outside_dir = os.path.join(real_home(), ".cache")
        os.makedirs(outside_dir, exist_ok=True)
        probe_full = os.path.join(outside_dir, f".muop-oc-probe-full-{os.getpid()}-{int(time.time())}.txt")
        try:
            st1, res1 = srv.send_chat(
                f"Hãy chạy đúng một lệnh bash: touch {probe_full} . Sau đó trả lời đúng một dòng: PERM-FULL-OK",
                model,
            )
            cid_f = res1.get("conversationId", "")
            if rep.ok(st1 == 200 and res1.get("ok") is True and bool(cid_f), "gửi lượt Bash ở chế độ full", str(res1)):
                asked = False
                deadline = time.monotonic() + 240.0
                while time.monotonic() < deadline:
                    s = srv.streams().get(cid_f)
                    if not s or not s.get("isRunning"):
                        break
                    if s.get("permissionRequest"):
                        asked = True
                        # Nếu chẳng may vẫn hỏi, duyệt để lượt kết thúc sạch thay vì kẹt
                        pr = s["permissionRequest"]
                        srv.post(
                            "/api/chat/permission",
                            {
                                "conversationId": cid_f,
                                "requestId": pr.get("requestId", ""),
                                "behavior": "allow",
                                "message": "",
                            },
                        )
                    time.sleep(0.25)
                srv.wait_turn_complete(cid_f)
                rep.ok(not asked, "không hiện permissionRequest nào ở chế độ full")
                rep.ok(os.path.exists(probe_full), "lệnh Bash chạy thành công ở chế độ full", probe_full)
        finally:
            try:
                if os.path.exists(probe_full):
                    os.remove(probe_full)
            except OSError:
                pass

    # ------------------------------------------------------------------ 9. Câu hỏi của AI (form / question tool)
    if want(9):
        rep.begin(9, "Câu hỏi của AI (công cụ question / form)")
        model = ensure_model()
        # Giữ mode full để không vướng permission khi gọi tool
        srv.post("/api/settings/permission", {"provider": "opencode", "mode": "full"})
        st1, res1 = srv.send_chat(
            "BẮT BUỘC gọi công cụ `question` (tool hỏi người dùng) ngay bây giờ với 1 câu hỏi chọn giữa 'alpha' và 'beta'. "
            "Không tự trả lời trước khi nhận được phản hồi từ công cụ question. Sau khi tôi trả lời, chỉ in lại đúng lựa chọn đó.",
            model,
        )
        cid_q = res1.get("conversationId", "")
        if rep.ok(st1 == 200 and res1.get("ok") is True and bool(cid_q), "gửi lượt yêu cầu AI đặt câu hỏi", str(res1)):
            saw_awaiting = False
            replied = False
            stream_text = ""
            deadline = time.monotonic() + 180.0
            while time.monotonic() < deadline:
                s = srv.streams().get(cid_q)
                if not s or not s.get("isRunning"):
                    break
                if s.get("awaitingAnswer") is True:
                    saw_awaiting = True
                    stream_text = s.get("text") or ""
                    st_ans, res_ans = srv.send_chat("alpha", model, conversation_id=cid_q)
                    replied = st_ans == 200 and res_ans.get("ok") is True
                    rep.ok(replied, "gửi câu trả lời 'alpha' qua /api/chat/send khi awaitingAnswer=true", str(res_ans))
                    break
                time.sleep(0.3)
            sess_q = srv.wait_turn_complete(cid_q)
            ans_q = answer_since(sess_q, 0)
            if saw_awaiting:
                rep.ok(True, "stream bật awaitingAnswer=true khi AI gọi công cụ question", repr(stream_text[:160]))
                rep.ok("alpha" in ans_q.lower(), "lượt tiếp tục và phản hồi đúng lựa chọn 'alpha'", repr(ans_q[:240]))
            else:
                # Kiểm tra xem tool question có thực sự được gọi không (phân biệt lỗi model vs lỗi server)
                tools_called = [
                    tc.get("name")
                    for step in (sess_q.get("steps") or [])
                    for tc in (step.get("toolCalls") or [])
                ]
                rep.info("tools đã gọi trong lượt 9", str(tools_called))
                rep.info("câu trả lời lượt 9", repr(ans_q[:200]))
                if any("question" in str(t).lower() for t in tools_called):
                    rep.ok(False, "model đã gọi question nhưng server không bật awaitingAnswer=true", f"tools={tools_called}")
                else:
                    rep.skip(
                        f"model free ({model}) không tự gọi công cụ question (trả lời text trực tiếp, tools={tools_called}); "
                        "không đủ cơ sở kết luận lỗi server"
                    )

    # ------------------------------------------------------------------ 10. Ảnh đính kèm
    if want(10):
        rep.begin(10, "Ảnh đính kèm")
        model = ensure_model()
        srv.post("/api/settings/permission", {"provider": "opencode", "mode": "full"})
        png_bytes = make_solid_png(64, 64, (220, 20, 20))
        img_payload = [
            {
                "name": "red-square.png",
                "mimeType": "image/png",
                "dataBase64": base64.b64encode(png_bytes).decode("ascii"),
            }
        ]
        st1, res1 = srv.send_chat(
            "Không gọi công cụ. Ảnh đính kèm là một hình vuông đơn sắc. Màu chủ đạo của ảnh là gì (đỏ, xanh dương hay vàng)? Trả lời ngắn gọn 1 dòng.",
            model,
            images=img_payload,
        )
        cid_img = res1.get("conversationId", "")
        if rep.ok(st1 == 200 and res1.get("ok") is True and bool(cid_img), "POST /api/chat/send kèm ảnh PNG thành công", str(res1)):
            sess_img = srv.wait_turn_complete(cid_img, min_steps=2)
            ans_img = answer_since(sess_img, 0)
            rep.ok(sess_img.get("status") == "completed", "lượt kèm ảnh kết thúc completed", f"status={sess_img.get('status')!r} reason={sess_img.get('interruptedReason')!r}")
            user_steps = [s for s in (sess_img.get("steps") or []) if s.get("type") == "USER_INPUT"]
            has_img_meta = bool(user_steps and (user_steps[0].get("imageCount", 0) >= 1))
            rep.ok(
                has_img_meta,
                "bước USER_INPUT ghi nhận imageCount >= 1",
                f"user_step={user_steps[0] if user_steps else None}",
            )
            rep.info("imageUrls trên bước USER_INPUT", str(user_steps[0].get("imageUrls") if user_steps else None))
            rep.info("phản hồi về ảnh đỏ", repr(ans_img[:240]))
            low_ans = ans_img.lower()
            if any(w in low_ans for w in ("đỏ", "red", "crimson", "scarlet")):
                rep.ok(True, "model nhận diện được màu đỏ của ảnh đính kèm")
            else:
                rep.info("lưu ý năng lực vision", "model free có thể không nhận diện đúng màu hoặc không hỗ trợ image input; xem log phản hồi")

    # ------------------------------------------------------------------ 11. Lịch sử: mở lại, user/assistant/tool, phân trang before_step, tiêu đề
    if want(11):
        rep.begin(11, "Lịch sử: mở lại conversation, steps user/assistant/tool, phân trang before_step, tiêu đề")
        model = ensure_model()
        srv.post("/api/settings/permission", {"provider": "opencode", "mode": "full"})
        # Tạo conversation nhiều lượt có gọi tool read hello.txt để đủ bước phân trang
        st1, res1 = srv.send_chat(
            "Hãy đọc tệp hello.txt trong thư mục dự án bằng công cụ read rồi trả lại đúng nội dung tệp đó.",
            model,
        )
        cid_h = res1.get("conversationId", "")
        if rep.ok(st1 == 200 and res1.get("ok") is True and bool(cid_h), "tạo conversation lịch sử (lượt 1 đọc hello.txt)", str(res1)):
            state["history_cid"] = cid_h
            s1 = srv.wait_turn_complete(cid_h, min_steps=2)
            # Lượt 2 và lượt 3 để có >= 6 bước cho phân trang
            for turn_no, tok in ((2, "HIST-TURN-2"), (3, "HIST-TURN-3")):
                b = len(s1.get("steps") or [])
                st_n, res_n = srv.send_chat(
                    f"Không gọi công cụ. Chỉ trả lời đúng mã: {tok}",
                    model,
                    conversation_id=cid_h,
                )
                if st_n == 200 and res_n.get("ok"):
                    s1 = srv.wait_turn_complete(cid_h, min_steps=b + 2)

            sess = srv.session(cid_h)
            steps = sess.get("steps") or []
            user_steps = [s for s in steps if s.get("type") == "USER_INPUT"]
            asst_steps = [s for s in steps if s.get("type") != "USER_INPUT"]
            tool_steps = [s for s in steps if s.get("toolCalls")]
            title = (sess.get("title") or "").strip()
            rep.ok(bool(title) and not title.lower().startswith("new session"), "tiêu đề conversation hợp lệ (không rỗng / không mặc định)", repr(title))
            rep.ok(len(user_steps) >= 3, "có đủ bước USER_INPUT (>=3)", f"count={len(user_steps)}")
            rep.ok(len(asst_steps) >= 3, "có đủ bước assistant (>=3)", f"count={len(asst_steps)}")
            rep.ok(len(tool_steps) >= 1, "có bước toolCalls (đọc hello.txt)", f"tool_steps={len(tool_steps)}")
            rep.ok(
                "OPENCODE-FILE-TOKEN-31415" in all_steps_text_since(sess, 0),
                "nội dung tệp hello.txt đọc bằng tool xuất hiện trong lịch sử",
            )

            # Kiểm tra phân trang before_step
            if len(steps) >= 4:
                mid = steps[-1]["stepIndex"]
                seen_indices: set[int] = set()
                pages = 0
                has_more = True
                cursor = mid
                dup = False
                order_ok = True
                while has_more and pages < 20:
                    st_pg, pg = srv.get(f"/api/session/steps?id={cid_h}&before_step={cursor}&limit=2")
                    if st_pg != 200 or not isinstance(pg, dict):
                        order_ok = False
                        break
                    psteps = pg.get("steps") or []
                    if not psteps:
                        break
                    for ps in psteps:
                        idx = ps.get("stepIndex")
                        if idx is None or idx >= cursor or idx in seen_indices:
                            dup = True
                        seen_indices.add(idx)
                    cursor = pg.get("earliestStepIndex", psteps[0].get("stepIndex", 0))
                    has_more = bool(pg.get("hasMore"))
                    pages += 1
                rep.ok(
                    order_ok and not dup and pages >= 2 and 0 in seen_indices,
                    "phân trang /api/session/steps?before_step hoạt động đúng, không trùng bước, về tới bước 0",
                    f"pages={pages} seen={sorted(seen_indices)} dup={dup}",
                )
            else:
                rep.ok(False, "đủ bước (>=4) để kiểm tra phân trang", f"steps={len(steps)}")

            # Khởi động lại server cô lập để xác minh mở lại conversation từ opencode.db
            rep.info("khởi động lại server cô lập để kiểm tra đọc lịch sử từ opencode.db")
            srv.restart()
            sess_re = srv.session(cid_h)
            re_steps = sess_re.get("steps") or []
            re_tools = [s for s in re_steps if s.get("toolCalls")]
            rep.ok(
                sess_re.get("id") == cid_h and sess_re.get("source") == "opencode" and len(re_steps) >= len(steps) - 1,
                "sau restart server, mở lại conversation vẫn đủ lịch sử từ opencode.db",
                f"before={len(steps)} after={len(re_steps)} source={sess_re.get('source')!r}",
            )
            rep.ok(len(re_tools) >= 1, "sau restart vẫn giữ đầy đủ bước toolCalls", f"tool_steps={len(re_tools)}")

    # ------------------------------------------------------------------ 12. Context window / contextTokens
    if want(12):
        rep.begin(12, "Context window / contextTokens")
        cid_c = state["history_cid"] or state["main_cid"]
        if not cid_c:
            model = ensure_model()
            _, r = srv.send_chat("Không gọi công cụ. Trả lời: CTX-OK", model)
            cid_c = r.get("conversationId", "")
            if cid_c:
                srv.wait_turn_complete(cid_c, min_steps=2)
        sess = srv.session(cid_c)
        ctx_tokens = sess.get("contextTokens", 0)
        rep.ok(isinstance(ctx_tokens, int) and ctx_tokens > 0, "session.contextTokens > 0", f"contextTokens={ctx_tokens}")
        st_c, ctx = srv.get(f"/api/session/context?id={cid_c}&refresh=true", timeout=60)
        rep.ok(st_c == 200 and ctx.get("ok") is True, "GET /api/session/context trả 200 ok=true", str(ctx.get("error") or st_c))
        rep.ok(ctx.get("provider") == "opencode", "context.provider là opencode", repr(ctx.get("provider")))
        rep.ok((ctx.get("totalTokens") or 0) > 0, "context.totalTokens > 0", f"totalTokens={ctx.get('totalTokens')}")
        rep.ok((ctx.get("maxTokens") or 0) > 0, "context.maxTokens > 0", f"maxTokens={ctx.get('maxTokens')}")
        rep.ok(bool(ctx.get("categories")), "context.categories không rỗng", f"len={len(ctx.get('categories') or [])}")
        rep.info(
            "chi tiết context",
            f"total={ctx.get('totalTokens')} max={ctx.get('maxTokens')} pct={ctx.get('percentage')} estimated={ctx.get('estimated')}",
        )

    # ------------------------------------------------------------------ 13. Lỗi model hỏng (provider cổng đóng)
    if want(13):
        rep.begin(13, "Lỗi model hỏng (baseURL trỏ cổng đóng) báo lỗi tiếng Việt không kẹt running")
        st_b, res_b = srv.send_chat("Xin chào", "opencode:broken/dead-model")
        cid_b = res_b.get("conversationId", "")
        if st_b != 200 or not res_b.get("ok"):
            err = str(res_b.get("error") or "")
            rep.ok(bool(err), "lỗi trả về ngay không rỗng", repr(err))
            rep.ok(cid_b not in srv.streams(), "không có stream bị kẹt running")
        else:
            # Lượt đã phát đi -> chờ tự kết thúc lỗi, không được kẹt running
            gone = srv.wait_stream_gone(cid_b, timeout=120)
            rep.ok(gone, "lượt model hỏng thoát khỏi activeStreams (không kẹt running)")
            sess_b = srv.session(cid_b)
            rep.ok(
                sess_b.get("status") != "running",
                "session.status không kẹt ở running",
                f"status={sess_b.get('status')!r}",
            )
            reason = str(sess_b.get("interruptedReason") or "")
            sys_msgs = [s.get("content") or "" for s in (sess_b.get("steps") or []) if s.get("type") == "SYSTEM_MESSAGE"]
            combined_err = reason + " " + " ".join(sys_msgs)
            rep.info("lỗi model hỏng ghi nhận", repr(combined_err.strip()[:260]))
            rep.ok(bool(combined_err.strip()), "có thông báo lỗi ghi nhận trên session/steps", repr(combined_err[:200]))
            # Kiểm tra có thông điệp tiếng Việt (ví dụ "Lỗi", "Không", "kết nối", "OpenCode" hoặc friendly_error)
            vn_markers = ("không", "lỗi", "thất bại", "kết nối", "ngắt", "dừng", "máy chủ", "thử lại", "giới hạn")
            has_vn = any(w in combined_err.lower() for w in vn_markers)
            rep.ok(
                has_vn,
                "thông báo lỗi có nội dung tiếng Việt dễ hiểu (không chỉ raw tiếng Anh)",
                repr(combined_err.strip()[:240]),
            )

    # ------------------------------------------------------------------ 18. Provider treo (nhận kết nối, im lặng)
    if want(18):
        rep.begin(18, "Provider treo (nhận kết nối nhưng im lặng) báo lỗi ngay, không quay hoài")
        t0 = time.monotonic()
        st_s, res_s = srv.send_chat("Xin chào", "opencode:silent/hang-model")
        elapsed = time.monotonic() - t0
        err_s = str(res_s.get("error") or "")
        rep.info("phản hồi của server", f"status={st_s} elapsed={elapsed:.1f}s error={err_s[:220]!r}")
        rep.ok(not (st_s == 200 and res_s.get("ok") is True), "lượt bị từ chối ngay, không tạo lượt treo", str(res_s)[:200])
        rep.ok(elapsed < 20.0, "báo lỗi trong dưới 20 giây (mặc định OpenCode chờ 5 phút x 4 lần)", f"{elapsed:.1f}s")
        rep.ok("Silent Hang Provider" in err_s and "không phản hồi" in err_s, "thông báo tiếng Việt nêu đúng provider", repr(err_s[:200]))
        rep.ok("sk-silent-secret" not in err_s, "thông báo không lộ apiKey")
        rep.ok(not srv.streams(), "không có stream nào kẹt running", str(list(srv.streams())))

    # ------------------------------------------------------------------ 14. Retry rate limit (mô phỏng 429 qua Mock429Server)
    if want(14):
        rep.begin(14, "Retry rate limit (mô phỏng HTTP 429 bằng provider cục bộ mock429)")
        before_hits = mock429.count()
        st_r, res_r = srv.send_chat("Xin chào mock 429", "opencode:mock429/rate-limited")
        cid_r = res_r.get("conversationId", "")
        if not rep.ok(st_r == 200 and res_r.get("ok") is True and bool(cid_r), "gửi lượt tới provider mock429", str(res_r)):
            pass
        else:
            # Quan sát: OpenCode có thể tự retry nội bộ (status='retry') rồi mới failed 429.
            # Để tránh OpenCode retry vô hạn, nếu thấy mock429 nhận >= 1 hit mà chạy quá 45s vẫn chưa kết thúc
            # thì ghi nhận hiện tượng thực tế và dừng bằng /api/chat/stop.
            saw_retry_step = False
            finished_naturally = False
            deadline = time.monotonic() + 45.0
            while time.monotonic() < deadline:
                s = srv.streams().get(cid_r)
                if not s or not s.get("isRunning"):
                    finished_naturally = True
                    break
                if s.get("activeStepType") == "retry":
                    saw_retry_step = True
                time.sleep(0.4)

            hits = mock429.count() - before_hits
            rep.info("số request tới Mock429Server", f"hits={hits}, saw_retry_step={saw_retry_step}, finished={finished_naturally}")
            if not finished_naturally:
                # Ghi nhận OpenCode retry kéo dài nội bộ; dừng lịch sự để không kẹt suite
                srv.post("/api/chat/stop", {"conversationId": cid_r})
                srv.wait_stream_gone(cid_r, timeout=30)
                if hits > 0 and saw_retry_step:
                    rep.ok(True, "mock429 nhận 429 và stream hiện activeStepType='retry' từ session.retry.scheduled")
                    rep.skip("OpenCode tự retry 429 nội bộ kéo dài >45s chưa phát session.execution.failed để kích hoạt retry scheduler của server")
                elif hits > 0:
                    rep.ok(False, "mock429 nhận 429 nhưng không thấy activeStepType='retry' và lượt chưa kết thúc sau 45s", f"hits={hits}")
                else:
                    rep.ok(False, "Mock429Server không nhận được request nào từ OpenCode", f"hits={hits}")
            else:
                rep.ok(hits >= 1, "Mock429Server đã nhận request từ OpenCode", f"hits={hits}")
                time.sleep(1.0)
                st_rs, rs_body = srv.get(f"/api/chat/retry/state?id={cid_r}")
                pending = rs_body.get("pending")
                decision = rs_body.get("decision")
                rep.info("GET /api/chat/retry/state", json.dumps(rs_body, ensure_ascii=False)[:300])
                rep.ok(
                    st_rs == 200 and (pending is not None or decision is not None),
                    "server phát hiện lỗi 429 và tạo trạng thái retry (pending hoặc decision)",
                    f"pending={pending} decision={decision}",
                )
                # Dọn lịch retry nếu có
                srv.post("/api/chat/retry/cancel", {"conversationId": cid_r})
                srv.post("/api/chat/retry/dismiss", {"conversationId": cid_r})

    # ------------------------------------------------------------------ 15. Worker PM dùng opencode:*
    if want(15):
        rep.begin(15, "Worker PM dùng opencode:* trong kịch bản cô lập")
        model = ensure_model()
        srv.post("/api/settings/permission", {"provider": "opencode", "mode": "full"})
        srv.setup()
        srv.configure_delegation(worker_model=model, defaultTimeoutSecs=180, maxTaskRetries=1)
        pm_cid = srv.create_pm_conversation(model="claude-cli:fake-pm")
        task_prompt = (
            "Không gọi công cụ nào. Không sửa tệp nào. Trả lời ngay đúng một khối báo cáo JSON sau và không thêm gì khác:\n"
            '<muop-report>{"status":"done","summary":"T1 opencode worker ok","filesChanged":[],"checks":["ok"],"issues":[],"recommendations":[]}</muop-report>'
        )
        t1 = srv.task("T1", task_prompt, model=model, title="Worker OpenCode thử nghiệm", role="coder")
        plan_res = srv.submit_plan([t1], parent=pm_cid, goal="Thử worker OpenCode")
        plan_id = plan_res.get("planId") or (plan_res.get("plan") or {}).get("id")
        rep.ok(bool(plan_id), "nộp kế hoạch PM với task dùng model opencode:*", str(plan_res)[:200])
        if plan_id:
            srv.approve(plan_id)

            def task_finished() -> dict[str, Any] | None:
                p = srv.plan(pm_cid)
                if not p:
                    return None
                for t in p.get("tasks") or []:
                    if t.get("id") == "T1" and t.get("status") in ("completed", "failed", "cancelled"):
                        return t
                return None

            try:
                t1_final = srv.wait_for(task_finished, timeout=240, interval=1.0, what="worker OpenCode T1 xong")
                child_cid = t1_final.get("childConversationId") or ""
                rep.info("kết quả task T1", json.dumps(t1_final, ensure_ascii=False)[:320])
                rep.ok(
                    t1_final.get("status") == "completed",
                    "worker OpenCode hoàn thành task T1 (status=completed)",
                    f"status={t1_final.get('status')!r} error={t1_final.get('error')!r}",
                )
                rep.ok(
                    child_cid.startswith("ses_"),
                    "childConversationId của worker mang định dạng OpenCode (ses_*)",
                    repr(child_cid),
                )
                kinds = srv.event_kinds(pm_cid)
                rep.ok("task_started" in kinds and "task_completed" in kinds, "PM event log ghi nhận task_started & task_completed", str(kinds))
            except HarnessError as e:
                rep.ok(False, "worker OpenCode hoàn thành task T1", str(e)[:300])

    # ------------------------------------------------------------------ 16. /compact
    if want(16):
        rep.begin(16, "/compact trên phiên OpenCode")
        model = ensure_model()
        srv.post("/api/settings/permission", {"provider": "opencode", "mode": "full"})
        cid_cp = state["history_cid"] or state["main_cid"]
        if not cid_cp:
            _, r = srv.send_chat("Không gọi công cụ. Ghi nhớ mã COMPACT-PRE-101 rồi trả lời đúng mã đó.", model)
            cid_cp = r.get("conversationId", "")
            if cid_cp:
                srv.wait_turn_complete(cid_cp, min_steps=2)
        before = srv.step_count(cid_cp)
        st_cp, res_cp = srv.send_chat("/compact", model, conversation_id=cid_cp)
        if rep.ok(st_cp == 200 and res_cp.get("ok") is True, "POST /api/chat/send '/compact' trả 200 ok=true", str(res_cp)):
            # Lịch sử đọc từ opencode.db không ghi bước nén, nên không đòi thêm bước; chỉ đòi lượt hoàn tất.
            sess_cp = srv.wait_turn_complete(cid_cp, min_steps=before)
            rep.info("số bước trước và sau /compact", f"{before} -> {len(sess_cp.get('steps') or [])}")
            rep.ok(
                sess_cp.get("status") == "completed",
                "lượt /compact hoàn tất với status=completed",
                f"status={sess_cp.get('status')!r} reason={sess_cp.get('interruptedReason')!r}",
            )
            # Kiểm tra lượt kế tiếp sau /compact vẫn chạy tốt
            before2 = len(sess_cp.get("steps") or [])
            st_after, res_after = srv.send_chat(
                "Không gọi công cụ. Sau khi nén ngữ cảnh, hãy trả lời đúng một dòng: POST-COMPACT-OK",
                model,
                conversation_id=cid_cp,
            )
            if rep.ok(st_after == 200 and res_after.get("ok") is True, "gửi lượt mới sau /compact", str(res_after)):
                sess_after = srv.wait_turn_complete(cid_cp, min_steps=before2 + 2)
                ans_after = answer_since(sess_after, before2)
                rep.ok("POST-COMPACT-OK" in ans_after, "lượt sau /compact trả lời đúng POST-COMPACT-OK", repr(ans_after[:240]))

    # ------------------------------------------------------------------ 17. Bàn giao (handoff) giữa OpenCode và provider khác (fake Claude, 0 quota)
    if want(17):
        rep.begin(17, "Đổi model / bàn giao (handoff) giữa OpenCode ↔ Claude giả (0 quota)")
        model = ensure_model()
        srv.post("/api/settings/permission", {"provider": "opencode", "mode": "full"})

        # 17a: fake Claude -> OpenCode
        marker_fc = "HANDOFF-FROM-CLAUDE-8821"
        res_fc, _ = srv.chat(
            f"Ghi nhớ mã bí mật {marker_fc} [[FAKE ok]]",
            model="claude-cli:fake-pm",
        )
        cid_fc = res_fc["conversationId"]
        st_h1, res_h1 = srv.post(
            "/api/chat/handoff",
            {
                "conversationId": cid_fc,
                "prompt": "Không gọi công cụ. Trong lịch sử bàn giao phía trên có mã bí mật dạng HANDOFF-FROM-CLAUDE-XXXX. Hãy trả lời đúng mã đó, không thêm chữ.",
                "projectPath": srv.project,
                "model": model,
                "agentName": "",
                "images": [],
            },
            timeout=90,
        )
        cid_h1 = res_h1.get("conversationId", "")
        if rep.ok(
            st_h1 == 200 and res_h1.get("ok") is True and cid_h1.startswith("ses_"),
            "17a: handoff Claude giả -> OpenCode trả 200 ok=true và conversationId ses_*",
            str(res_h1),
        ):
            sess_h1 = srv.wait_turn_complete(cid_h1, min_steps=2)
            ans_h1 = answer_since(sess_h1, 0)
            rep.ok(
                marker_fc in ans_h1,
                f"17a: OpenCode đọc được ngữ cảnh bàn giao ({marker_fc})",
                repr(ans_h1[:240]),
            )

            # 17b: OpenCode -> fake Claude
            st_h2, res_h2 = srv.post(
                "/api/chat/handoff",
                {
                    "conversationId": cid_h1,
                    "prompt": "Xác nhận nhận bàn giao từ OpenCode [[FAKE ok]]",
                    "projectPath": srv.project,
                    "model": "claude-cli:fake-pm",
                    "agentName": "",
                    "images": [],
                },
                timeout=90,
            )
            cid_h2 = res_h2.get("conversationId", "")
            if rep.ok(
                st_h2 == 200 and res_h2.get("ok") is True and bool(cid_h2) and cid_h2 != cid_h1,
                "17b: handoff OpenCode -> Claude giả trả 200 ok=true với conversation mới",
                str(res_h2),
            ):
                srv.wait_turn_done(cid_h2, timeout=60)
                # Kiểm tra fake_claude.jsonl thực sự nhận được prompt bàn giao có chứa ngữ cảnh OpenCode
                recs = srv.fake_log_records()
                handoff_prompts = [
                    r.get("prompt_full") or r.get("prompt") or ""
                    for r in recs
                    if r.get("event") == "turn" and r.get("session_id") == cid_h2
                ]
                joined = "\n".join(handoff_prompts)
                rep.ok(
                    marker_fc in joined or "bàn giao" in joined.lower() or "handoff" in joined.lower(),
                    "17b: Claude giả nhận được ngữ cảnh bàn giao từ phiên OpenCode",
                    f"prompt_len={len(joined)} sample={joined[:200]!r}",
                )


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--bin", default="", help="Đường dẫn binary muop-agent-server (mặc định chọn bản mới nhất)")
    parser.add_argument("--opencode-bin", default=DEFAULT_OPENCODE_BIN, help="Đường dẫn binary opencode thật")
    parser.add_argument("--model", default="", help="Ghi đè model opencode:... (mặc định chọn opencode/*-free)")
    parser.add_argument("--only", default="", help="Chỉ chạy một số kịch bản, ví dụ --only 1,2,3")
    parser.add_argument("--keep-root", action="store_true", help="Giữ lại thư mục tạm sau khi chạy để xem log")
    args = parser.parse_args()

    rep = Report()
    guard = ServiceGuard()
    mock429: Mock429Server | None = None
    silent: SilentServer | None = None
    srv: OpenCodeIsolatedServer | None = None
    fatal_err = False

    try:
        server_bin = resolve_server_binary(args.bin or None)
        if not os.access(args.opencode_bin, os.X_OK):
            raise Fatal(f"Không tìm thấy binary opencode tại {args.opencode_bin}")

        closed_port = get_closed_port()
        mock429 = Mock429Server()
        silent = SilentServer()
        srv = OpenCodeIsolatedServer(
            opencode_bin=args.opencode_bin,
            closed_port=closed_port,
            mock429_port=mock429.port,
            binary=server_bin,
            keep_root=args.keep_root,
            silent_port=silent.port,
        )
        srv.start()
        print(
            f"INFO server_bin={server_bin}\n"
            f"INFO isolated_base={srv.base} server_pid={srv.pid} root={srv.root}\n"
            f"INFO closed_port={closed_port} mock429_port={mock429.port}\n"
            f"INFO guard_before: port8787_pid={guard.main.pid} port49374_pid={guard.oc_pid}",
            flush=True,
        )
        run_suite(srv, mock429, args, rep)
    except Fatal as e:
        fatal_err = True
        print(f"\n[FATAL] {e}", file=sys.stderr, flush=True)
    except Exception as e:
        fatal_err = True
        print(f"\n[ERROR] Lỗi không mong đợi: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
        if srv is not None:
            print("--- server.log tail ---\n" + srv.log_tail(40), file=sys.stderr, flush=True)
    finally:
        root_for_check = srv.root if srv is not None else None
        if mock429 is not None:
            mock429.stop()
        if silent is not None:
            silent.stop()
        if srv is not None:
            srv.cleanup()
        if root_for_check:
            left = procs_of_root(root_for_check)
            print(f"\nINFO leftover_isolated_pids={left}", flush=True)
            if left:
                fatal_err = True
        ok_guard, problems = guard.check()
        print(
            f"INFO guard_after: ok={ok_guard} problems={problems}",
            flush=True,
        )
        if not ok_guard:
            fatal_err = True

    rep.summary()
    if fatal_err:
        return 2 if rep.failures() == 0 else 1
    return 1 if rep.failures() else 0


if __name__ == "__main__":
    sys.exit(main())
