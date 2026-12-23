#!/usr/bin/env python3
"""Test live Linux. Build riêng bằng make build-pm-test-server, rồi make test-desktop."""

import json
import mmap
import os
import signal
import subprocess
import sys
import tempfile
import time
from collections import Counter
from contextlib import contextmanager
from http.client import HTTPConnection
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
BINARY = SCRIPTS.parent / "target-pmtest/debug/muop-agent-server"
# -I bỏ thư mục script khỏi sys.path. Chỉ dùng hai hàm đọc/chọn cổng của harness.
sys.dont_write_bytecode = True
sys.path.insert(0, str(SCRIPTS / "pm_isolated"))
from harness import free_port, listener_pid

TITLE = "MuopDeskTest"
TEXT = "xin chào Mướp"
TOOLS = set("status apps tree find act text launch open notify dialog media".split())
results = Counter()


class KnownGap(Exception):
    pass


class NeedBuild(Exception):
    pass


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def report(kind, label, detail=""):
    results[kind] += 1
    print(f"{kind:9} {label}  {detail}".rstrip(), flush=True)


@contextmanager
def step(label):
    try:
        yield
    except KnownGap as exc:
        report("KNOWN_GAP", label, exc)
    except Exception as exc:
        report("FAIL", label, f"{type(exc).__name__} {exc}")
    else:
        report("PASS", label)


def request(port, path, body=None, timeout=15):
    conn = HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        if body is None:
            conn.request("GET", path)
        else:
            conn.request("POST", path, json.dumps(body), {"Content-Type": "application/json"})
        response = conn.getresponse()
        data = response.read()
        if path == "/api/desktop/status" and response.status == 404:
            raise NeedBuild("Binary thiếu /api/desktop/status")
        require(response.status == 200, f"{path} HTTP {response.status} {data[:200]!r}")
        if path != "/api/ping":
            return json.loads(data)
    finally:
        conn.close()


def check_main(expected=None):
    pid = listener_pid(8787)
    require(pid and (expected is None or expected == pid), f"PID 8787 {expected} → {pid}")
    request(8787, "/api/ping", timeout=3)
    print(f"  8787 PID={pid} ping=200", flush=True)
    return pid


def check_binary():
    if not os.access(BINARY, os.X_OK) or not BINARY.is_file() or not BINARY.stat().st_size:
        raise NeedBuild(f"Thiếu binary chạy được tại {BINARY}")
    # Không khởi chạy nhầm bản cũ chưa biết chế độ cô lập. Vẫn kiểm tra route thật qua HTTP.
    with BINARY.open("rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as image:
        for marker in (b"MUOP_ISOLATED_ROOT", b"/api/desktop"):
            if image.find(marker) < 0:
                raise NeedBuild(f"Binary thử thiếu {marker.decode()}")


def environment(root, port):
    keys = ("DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR",
            "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "DBUS_SESSION_BUS_ADDRESS")
    env = {key: os.environ[key] for key in keys if key in os.environ}
    for name in ("home", "tmp"):
        (root / name).mkdir()
    env.update(HOME=str(root / "home"), TMPDIR=str(root / "tmp"), PATH="/usr/bin:/bin",
               LANG="C.UTF-8", PORT=str(port), MUOP_BIND_ADDR="127.0.0.1",
               MUOP_ISOLATED="1", MUOP_ISOLATED_ROOT=str(root))
    return env


@contextmanager
def child(argv, env, **kwargs):
    with subprocess.Popen(argv, env=env, cwd=env["MUOP_ISOLATED_ROOT"],
                          stdin=subprocess.DEVNULL, **kwargs) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


def wait_server(proc, port, log):
    deadline = time.monotonic() + 30
    while proc.poll() is None and time.monotonic() < deadline:
        try:
            request(port, "/api/ping", timeout=1)
        except OSError:
            time.sleep(0.15)
            continue
        require(listener_pid(port) == proc.pid, "PID cổng thử khác PID vừa sinh")
        print(f"  Server cô lập PORT={port} PID={proc.pid}", flush=True)
        return
    raise RuntimeError(f"Server chưa sẵn sàng, mã {proc.poll()} {log.read_text(errors='replace')[-600:]}")


def ok(data):
    require(data.get("ok") is True, data.get("error", "Thiếu ok=true"))
    return data


def wait_zenity(desk, proc, wayland):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"zenity thoát sớm ({proc.returncode}) {proc.stderr.read()[-300:]}")
        apps = desk("apps")["apps"]
        for app in apps:
            if app["pid"] == proc.pid and "zenity" in app["name"].lower():
                return app["ref"]
        time.sleep(0.25)
    msg = f"zenity PID={proc.pid} vẫn chạy nhưng /apps không thấy trong {len(apps)} ứng dụng"
    if wayland:
        raise KnownGap("Wayland · " + msg)
    raise AssertionError(msg)


def find_entry(desk, app):
    # Registry có thể thấy tiến trình trước khi GTK dựng xong các widget.
    deadline = time.monotonic() + 5
    while True:
        nodes = desk("find", {"app": app, "role": "entry"})["nodes"]
        if not nodes:
            # Zenity GTK4 công bố GtkText bên trong GtkEntry trên AT-SPI.
            nodes = desk("find", {"app": app, "role": "text", "name": "Nhap"})["nodes"]
            nodes = [node for node in nodes if "editable" in node["states"]]
            if nodes:
                report("KNOWN_GAP", "4. /find role=entry",
                       "Zenity chỉ công bố role=text, name=Nhap, state=editable")
        if nodes or time.monotonic() >= deadline:
            require(len(nodes) == 1, f"Tìm được {len(nodes)} ô nhập")
            return nodes[0]["ref"]
        time.sleep(0.2)


def zenity_flow(desk, env, wayland):
    app = entry = None
    # Giới hạn tìm kiếm bằng ref của chính PID này, kể cả khi có nhiều zenity.
    with child(["zenity", "--entry", f"--title={TITLE}", "--text=Nhap"], env,
               stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8") as proc:
        with step(f"3. /apps zenity PID={proc.pid}"):
            app = wait_zenity(desk, proc, wayland)
        with step("4. /find ô nhập và /text set/get"):
            if not app:
                raise KnownGap("Không có ref ứng dụng ở bước 3")
            entry = find_entry(desk, app)
            desk("text", {"ref": entry, "op": "set", "text": TEXT})
            got = desk("text", {"ref": entry, "op": "get"})["text"]
            require(got == TEXT, f"Đọc được {got!r}")
        with step("5. /find push button OK, /act press và stdout zenity"):
            if not app:
                raise KnownGap("Không có ref ứng dụng ở bước 3")
            nodes = desk("find", {"app": app, "role": "push button", "name": "OK"})["nodes"]
            require(len(nodes) == 1, f"Tìm được {len(nodes)} nút OK")
            act = desk("act", {"ref": nodes[0]["ref"], "action": "press"})
            require(act["performed"] is True, "Chưa nhấn được OK")
            out, err = proc.communicate(timeout=6)
            require(proc.returncode == 0 and out == TEXT + "\n",
                    f"exit={proc.returncode}, stdout={out!r}, stderr={err[-200:]}")
            print(f"  zenity exit={proc.returncode} stdout={out!r}")
    return entry


def pointer_tests(port, desk):
    def policy(mode):
        require(desk("policy", {"policy": mode})["policy"] == mode, mode)
        require(desk("policy")["policy"] == mode, f"Không lưu được {mode}")

    try:
        for mode, allowed in (("deny", False), ("allow", True)):
            with step(f"7. Move {mode}"):
                policy(mode)
                before = desk("status")["pointerEventsLast10Min"]
                require(before == 0, f"Sổ trước Move {mode} có {before} lượt")
                reason = f"Kiểm thử con trỏ {mode} {port}"
                # Chỉ thử chính sách và sổ. Không bật portal hay giành chuột thật.
                response = request(port, "/api/screen/input", {
                    "autoEnableControl": False, "reason": reason,
                    "events": [{"type": "move", "x": 0.5, "y": 0.5}],
                })
                status = desk("status")
                after = status["pointerEventsLast10Min"]
                error = response.get("error", "")
                print(f"  {mode} ok={response.get('ok')} {error} · sổ {before} → {after}")
                require(response["pointer"] is True, "Move không được nhận là con trỏ")
                if mode == "deny":
                    require(response["ok"] is False and "chặn dùng chuột" in error, response)
                else:
                    # Sau khi qua policy, backend input của server cô lập vẫn tắt.
                    require(response["ok"] is True or (
                        response["ok"] is False and error == "Điều khiển từ xa chưa sẵn sàng trên máy chủ"
                    ), response)
                expected = 1 if allowed else 0
                require(after == expected, f"Sổ {before} → {after}, cần {expected}")
                if mode == "allow":
                    with step("7. reason của Move trong sổ"):
                        if "reason" not in status:
                            raise KnownGap("API /status chỉ trả bộ đếm, không công khai reason của sổ")
                        require(status["reason"] == reason, "reason không khớp")
            # Cấp quyền từ xa cũng ghi sổ khi được phép, nên đo Move trước.
            with step(f"7. /authorize-pointer {mode}"):
                status = desk("status")
                require(status["pointerPolicy"] == mode, f"Chưa đặt policy {mode}")
                before = status["pointerEventsLast10Min"]
                response = request(port, "/api/screen/authorize-pointer", {})
                require(response.get("ok") is allowed and response.get("policy") == mode, response)
                after = desk("status")["pointerEventsLast10Min"]
                print(f"  policy={mode} ok={allowed} · sổ {before} → {after}")
                expected = before + 1 if allowed else 0
                require(after == expected, f"Sổ {before} → {after}, cần {expected}")
    finally:
        with step("7. Khôi phục policy allow"):
            policy("allow")


def negative_tests(port, stale):
    for name, path, payload, fragment in (
        ("ref giả", "text", {"ref": "!invalid!", "op": "get"}, "không hợp lệ"),
        ("ref sau khi đóng zenity", "text", {"ref": stale, "op": "get"}, "không còn tồn tại"),
        ("app không tồn tại", "launch", {"app": "invalid.muop.NoSuchApp"}, "Không tìm thấy ứng dụng"),
        ("target lạ", "open", {"target": "muop-invalid://test"}, "Chỉ mở URL"),
    ):
        with step(f"8. /{path} {name}"):
            if path == "text" and not payload["ref"]:
                raise KnownGap("Không lấy được ref thật ở bước 4")
            data = request(port, "/api/desktop/" + path, payload)
            request(port, "/api/ping", timeout=3)
            require(data.get("ok") is False and fragment in data.get("error", ""), data)


def mcp_tests(env):
    messages = [
        {"id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-03-26", "capabilities": {},
            "clientInfo": {"name": "muop-desk-test", "version": "1"}}},
        {"method": "notifications/initialized"},
        {"id": 2, "method": "tools/list"},
        {"id": 3, "method": "tools/call", "params": {"name": "desk_apps", "arguments": {}}},
    ]
    stdin = "".join(json.dumps({"jsonrpc": "2.0", **m}) + "\n" for m in messages)
    run = subprocess.run([BINARY, "mcp"], env=env, cwd=env["MUOP_ISOLATED_ROOT"],
                         input=stdin, capture_output=True, encoding="utf-8", timeout=40)
    require(run.returncode == 0, run.stderr[-500:])
    responses = [json.loads(line) for line in run.stdout.splitlines()]
    require([r["id"] for r in responses] == [1, 2, 3] and
            all(r["jsonrpc"] == "2.0" for r in responses), "Sai phản hồi JSON-RPC")
    init, listing, call = responses
    require("tools" in init["result"]["capabilities"], "Thiếu capability tools")
    with step("9. tools/list đủ 11 desk_*"):
        names = [t["name"] for t in listing["result"]["tools"] if t["name"].startswith("desk_")]
        require(len(names) == 11 and set(names) == {"desk_" + t for t in TOOLS}, names)
    with step("9. tools/call desk_apps"):
        result = call["result"]
        require(result["isError"] is False, result["content"][0]["text"][:200])
        data = ok(json.loads(result["content"][0]["text"]))
        require(isinstance(data["apps"], list), "Thiếu danh sách apps")


def run(env, port):
    def desk(path, body=None):
        return ok(request(port, "/api/desktop/" + path, body))

    status = request(port, "/api/desktop/status")
    with step("1. /status supported, atspi và pointerPolicy mặc định allow"):
        require(ok(status)["supported"] is True and "atspi" in status["capabilities"], status)
        require(status["pointerPolicy"] == "allow", status)
        require(status["pointerEventsLast10Min"] == 0, "Sổ ban đầu không rỗng")
    with step("2. /a11y/enable"):
        require(desk("a11y/enable", {})["a11yEnabled"] is True, "Chưa bật được AT-SPI")
    stale = zenity_flow(desk, env, status.get("session") == "wayland")
    with step("6. pointerEventsLast10Min = 0"):
        count = desk("status")["pointerEventsLast10Min"]
        require(count == 0, f"Sổ có {count} lượt")
    pointer_tests(port, desk)
    negative_tests(port, stale)
    mcp_tests(env)


def main():
    original = None
    try:
        check_binary()
        original = check_main()
        with tempfile.TemporaryDirectory(prefix="muop-desk-") as directory:
            root, port = Path(directory).resolve(), free_port()
            env = environment(root, port)
            log = root / "server.log"
            with log.open("wb") as output, child([BINARY], env, stdout=output,
                                                 stderr=subprocess.STDOUT) as proc:
                wait_server(proc, port, log)
                run(env, port)
                require(proc.poll() is None, "Server thử đã thoát")
    except NeedBuild as exc:
        print(f"{exc}. Chạy make build-pm-test-server rồi thử lại.")
        return 2
    except Exception as exc:
        report("FAIL", "Kịch bản live", f"{type(exc).__name__} {exc}")
    finally:
        if original:
            with step("Daemon 8787 còn sống, cùng PID"):
                check_main(original)
        print("Tổng kết", *(f"{key}={results[key]}" for key in ("PASS", "FAIL", "KNOWN_GAP")))
    return int(bool(results["FAIL"]))


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    sys.exit(main())
