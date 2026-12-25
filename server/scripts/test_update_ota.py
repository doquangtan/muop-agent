#!/usr/bin/env python3
"""Kiểm thử cập nhật OTA đầu cuối trên server CÔ LẬP (AGENTS.md mục 8.30, docs/OTA_UPDATE_PLAN.md).

Chạy trên server `MUOP_ISOLATED=1` (mục 8.23): cổng ngẫu nhiên khác 8787/8788, HOME/TMPDIR tạm,
VPS giả bằng `http.server` phục vụ `/assets/downloads/`, khóa Ed25519 tạm tạo bằng
`muop-agent-server release-keygen`, ký bằng `release-sign`, truyền khóa công khai qua
`MUOP_UPDATE_PUBKEY`, script cài đặt qua `MUOP_UPDATE_APPLY_SCRIPT` (cả `packaging/update/apply-linux.sh`
với lệnh `sudo`/`apt-get`/`dpkg-query` giả đầu `PATH` lẫn script giả). Không đụng daemon cổng 8787.

    python3 -I server/scripts/test_update_ota.py            # chạy toàn bộ ca (a-k)
    python3 -I server/scripts/test_update_ota.py --list
    python3 -I server/scripts/test_update_ota.py --only a,b,g
"""

import argparse
import hashlib
import http.server
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
APPLY_LINUX_SH = os.path.join(REPO_ROOT, "packaging", "update", "apply-linux.sh")
sys.path.insert(0, os.path.join(HERE, "pm_isolated"))

from harness import (  # noqa: E402
    HarnessError,
    IsolatedServer,
    guard_main_server,
    procs_of_root,
    server_binary,
    terminate,
)
from websockets.sync.client import connect as ws_connect  # noqa: E402

EXTRA_SAFE_TOOLS = ("curl", "mktemp", "chmod", "sha256sum")
RANGE_RE = re.compile(r"^bytes=(\d+)-(\d*)$")


def check(cond, message):
    if not cond:
        raise AssertionError(message)


def has_vietnamese(text):
    if not text:
        return False
    return any(ord(ch) > 127 for ch in text)


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------- client Socket.IO tối giản


class Sio:
    """Client Socket.IO v4 tối giản qua WebSocket (engine.io v4), thu mọi sự kiện vào `events`."""

    def __init__(self, base):
        url = base.replace("http://", "ws://") + "/socket.io/?EIO=4&transport=websocket"
        self.ws = ws_connect(url, open_timeout=10, max_size=16 * 1024 * 1024)
        self.events = []  # (monotonic, name, data)
        self.cond = threading.Condition()
        self.closed = False
        first = str(self.ws.recv(timeout=10))
        if not first.startswith("0"):
            raise HarnessError(f"engine.io open lạ: {first!r}")
        self.ws.send("40")
        got = str(self.ws.recv(timeout=10))
        while not got.startswith("40"):
            if got == "2":
                self.ws.send("3")
            got = str(self.ws.recv(timeout=10))
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _read(self):
        try:
            while not self.closed:
                raw = self.ws.recv()
                raw = raw if isinstance(raw, str) else raw.decode("utf-8", "replace")
                if raw == "2":
                    self.ws.send("3")
                elif raw.startswith("42"):
                    i = 2
                    while i < len(raw) and raw[i].isdigit():
                        i += 1
                    item = json.loads(raw[i:])
                    with self.cond:
                        self.events.append(
                            (time.monotonic(), item[0], item[1] if len(item) > 1 else None)
                        )
                        self.cond.notify_all()
        except Exception:  # noqa: BLE001
            pass
        finally:
            with self.cond:
                self.closed = True
                self.cond.notify_all()

    def find(self, name, pred=lambda d: True, since=0.0):
        with self.cond:
            return [d for t, n, d in self.events if n == name and t >= since and pred(d)]

    def wait_event(self, name, pred=lambda d: True, timeout=15.0, since=0.0):
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                hits = [d for t, n, d in self.events if n == name and t >= since and pred(d)]
                if hits:
                    return hits[-1]
                left = deadline - time.monotonic()
                if left <= 0:
                    return None
                self.cond.wait(left)

    def close(self):
        self.closed = True
        try:
            self.ws.close()
        except Exception:  # noqa: BLE001
            pass


# ---------------------------------------------------------------- VPS giả bằng http.server


class _OtaHttpServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class FakeVps:
    """Máy chủ HTTP giả lập VPS phục vụ `<root>/assets/downloads/` có hỗ trợ HTTP Range (206),
    throttle từng khối, ngắt kết nối giữa chừng và bật/tắt hoàn toàn.
    """

    def __init__(self, root_dir):
        self.root_dir = os.path.realpath(root_dir)
        self.downloads_dir = os.path.join(self.root_dir, "assets", "downloads")
        os.makedirs(self.downloads_dir, exist_ok=True)
        self.lock = threading.Lock()
        self.requests = []
        self.offline = False
        self.throttle = None  # (chunk_bytes, sleep_secs)
        self.drop_after_bytes = None  # int: cắt kết nối sau N byte cho gói .deb/.pkg
        self.pause_after_bytes = None  # (nbytes, hold_secs)
        self.closing = False

        vps = self

        class Handler(http.server.SimpleHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def __init__(self, *args, **kwargs):
                super().__init__(*args, directory=vps.root_dir, **kwargs)

            def log_message(self, _fmt, *_args):
                return

            def do_GET(self):  # noqa: N802
                parsed_path = urllib.parse.urlsplit(self.path).path
                range_hdr = self.headers.get("Range")
                with vps.lock:
                    vps.requests.append(
                        {"method": "GET", "path": parsed_path, "range": range_hdr}
                    )
                    offline = vps.offline
                    throttle = vps.throttle
                    drop_after = vps.drop_after_bytes
                    pause_after = vps.pause_after_bytes

                if offline:
                    self.close_connection = True
                    return

                fs_path = os.path.realpath(self.translate_path(self.path))
                if not (
                    fs_path == vps.root_dir
                    or fs_path.startswith(vps.root_dir + os.sep)
                ) or not os.path.isfile(fs_path):
                    body = b"Not Found"
                    self.send_response(404)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(body)
                    self.close_connection = True
                    return

                with open(fs_path, "rb") as f:
                    data = f.read()
                total = len(data)
                start, end = 0, total - 1
                is_partial = False

                if range_hdr:
                    m = RANGE_RE.match(range_hdr.strip())
                    if m:
                        start = int(m.group(1))
                        if m.group(2):
                            end = min(int(m.group(2)), total - 1)
                        if start >= total:
                            self.send_response(416)
                            self.send_header("Content-Range", f"bytes */{total}")
                            self.send_header("Content-Length", "0")
                            self.send_header("Connection", "close")
                            self.end_headers()
                            self.close_connection = True
                            return
                        is_partial = True

                slice_data = data[start : end + 1]
                is_pkg = parsed_path.endswith((".deb", ".pkg", ".apk"))

                if is_partial:
                    self.send_response(206)
                    self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
                else:
                    self.send_response(200)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(slice_data)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True

                try:
                    if is_pkg and drop_after is not None:
                        cut = min(drop_after, len(slice_data))
                        if cut > 0:
                            self.wfile.write(slice_data[:cut])
                            self.wfile.flush()
                        # Đóng kết nối đột ngột trước khi gửi đủ Content-Length (mô phỏng VPS tắt giữa chừng)
                        return

                    if is_pkg and pause_after is not None:
                        cut, hold_secs = pause_after
                        cut = min(cut, len(slice_data))
                        if cut > 0:
                            self.wfile.write(slice_data[:cut])
                            self.wfile.flush()
                        deadline = time.monotonic() + hold_secs
                        while time.monotonic() < deadline and not vps.closing:
                            time.sleep(0.05)
                        if not vps.closing and cut < len(slice_data):
                            self.wfile.write(slice_data[cut:])
                            self.wfile.flush()
                        return

                    if is_pkg and throttle is not None:
                        chunk_size, delay = throttle
                        offset = 0
                        while offset < len(slice_data) and not vps.closing:
                            nxt = min(offset + chunk_size, len(slice_data))
                            self.wfile.write(slice_data[offset:nxt])
                            self.wfile.flush()
                            offset = nxt
                            if offset < len(slice_data) and delay > 0:
                                time.sleep(delay)
                        return

                    self.wfile.write(slice_data)
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    return

        self.httpd = _OtaHttpServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def clear_requests(self):
        with self.lock:
            self.requests.clear()

    def snapshot_requests(self):
        with self.lock:
            return list(self.requests)

    def close(self):
        self.closing = True
        try:
            self.httpd.shutdown()
        except Exception:  # noqa: BLE001
            pass
        try:
            self.httpd.server_close()
        except Exception:  # noqa: BLE001
            pass


# ---------------------------------------------------------------- Môi trường OTA cô lập mỗi ca


def _write_executable(path, content):
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)
    os.chmod(path, 0o755)


class OtaRig:
    """Quản lý trọn bộ tài nguyên cô lập của 1 ca test OTA: VPS giả, khóa tạm, lệnh giả, IsolatedServer."""

    def __init__(
        self,
        case_name,
        binary,
        fake_version="1.1.20-20",
        fake_components="server",
        apply_script=None,
        check_secs=None,
        sudo_nopass=False,
        sudo_password="S3cr3t*OTA_Pass!77",
    ):
        self.case_name = case_name
        self.binary = binary
        self.keep_root = bool(os.environ.get("MUOP_TEST_KEEP_ROOT"))
        self.work_dir = os.path.realpath(
            tempfile.mkdtemp(prefix=f"muop-ota-vps-{case_name}-")
        )
        self.vps_dir = os.path.join(self.work_dir, "vps")
        self.keys_dir = os.path.join(self.work_dir, "keys")
        self.scripts_dir = os.path.join(self.work_dir, "scripts")
        os.makedirs(self.scripts_dir, exist_ok=True)
        self.sios = []
        self._closed = False

        self.priv_key, self.pub_key, self.pubkey_b64 = self.keygen(self.keys_dir)
        self.vps = FakeVps(self.vps_dir)

        extra_env = {
            "MUOP_UPDATE_PUBKEY": self.pubkey_b64,
            "MUOP_UPDATE_FAKE_VERSION": fake_version,
            "MUOP_UPDATE_FAKE_COMPONENTS": fake_components,
            "MUOP_HEALTH_TIMEOUT": "15",
            "MUOP_HEALTH_INTERVAL": "1",
        }
        if apply_script:
            extra_env["MUOP_UPDATE_APPLY_SCRIPT"] = apply_script
        if check_secs is not None:
            extra_env["MUOP_UPDATE_CHECK_SECS"] = str(check_secs)

        self.srv = IsolatedServer(
            name=f"ota-{case_name}",
            binary=self.binary,
            extra_env=extra_env,
        )
        self.mock_state = os.path.join(self.srv.root, "mock_ota")
        os.makedirs(self.mock_state, exist_ok=True)
        self.srv.extra_env["MOCK_OTA_STATE"] = self.mock_state
        self._install_tools_and_mocks(sudo_nopass=sudo_nopass, sudo_password=sudo_password)

    def keygen(self, out_dir):
        r = subprocess.run(
            [self.binary, "release-keygen", "--out", out_dir],
            capture_output=True,
            text=True,
        )
        check(r.returncode == 0, f"release-keygen lỗi ({r.returncode}): {r.stderr or r.stdout}")
        priv = os.path.join(out_dir, "muop-update-ed25519.key")
        pub = os.path.join(out_dir, "muop-update-ed25519.pub")
        check(os.path.isfile(priv) and os.path.isfile(pub), "thiếu file khóa sau release-keygen")
        mode = stat.S_IMODE(os.stat(priv).st_mode)
        check(mode == 0o600, f"khóa riêng phải có quyền 0600, nhận {oct(mode)}")
        with open(pub, encoding="utf-8") as f:
            pub_b64 = f.read().strip()
        check(len(pub_b64) >= 40, f"pubkey base64 bất thường: {pub_b64!r}")
        return priv, pub, pub_b64

    def sign_manifest(self, manifest_path, sig_path, key_path=None, verify_pub=None):
        key_path = key_path or self.priv_key
        r = subprocess.run(
            [
                self.binary,
                "release-sign",
                "--key",
                key_path,
                "--manifest",
                manifest_path,
                "--out",
                sig_path,
            ],
            capture_output=True,
            text=True,
        )
        check(r.returncode == 0, f"release-sign lỗi ({r.returncode}): {r.stderr or r.stdout}")
        pub_for_verify = self.pub_key if (verify_pub is None and key_path is None) else verify_pub
        if pub_for_verify:
            rv = subprocess.run(
                [
                    self.binary,
                    "release-verify",
                    "--pub",
                    pub_for_verify,
                    "--manifest",
                    manifest_path,
                    "--sig",
                    sig_path,
                ],
                capture_output=True,
                text=True,
            )
            check(
                rv.returncode == 0,
                f"release-verify lỗi ({rv.returncode}): {rv.stderr or rv.stdout}",
            )

    def publish_release(
        self,
        version="1.2.0-1",
        deb_bytes=None,
        notes="Bản cập nhật OTA thử nghiệm",
        mandatory=False,
        min_supported="1.1.0-1",
        ui_bytes=None,
        key_path=None,
        verify_pub=None,
    ):
        if deb_bytes is None:
            deb_bytes = (f"FAKE-DEB-{version}-" * 128).encode("utf-8")
        dl = self.vps.downloads_dir
        deb_name = f"muop-agent-server_{version}_amd64.deb"
        deb_path = os.path.join(dl, deb_name)
        with open(deb_path, "wb") as f:
            f.write(deb_bytes)

        assets = {
            "linux-amd64-server": {
                "file": deb_name,
                "size": len(deb_bytes),
                "sha256": sha256_bytes(deb_bytes),
            }
        }
        if ui_bytes is not None:
            ui_name = f"muop-agent-ui_{version}_amd64.deb"
            with open(os.path.join(dl, ui_name), "wb") as f:
                f.write(ui_bytes)
            assets["linux-amd64-ui"] = {
                "file": ui_name,
                "size": len(ui_bytes),
                "sha256": sha256_bytes(ui_bytes),
            }

        manifest = {
            "schema": 1,
            "version": version,
            "publishedAt": "2026-12-25T10:00:00Z",
            "notes": notes,
            "mandatory": mandatory,
            "minSupportedVersion": min_supported,
            "assets": assets,
        }
        manifest_path = os.path.join(dl, "latest.json")
        sig_path = os.path.join(dl, "latest.json.sig")
        with open(manifest_path, "w", encoding="utf-8", newline="\n") as f:
            json.dump(manifest, f, ensure_ascii=False, indent=2)
            f.write("\n")

        self.sign_manifest(
            manifest_path,
            sig_path,
            key_path=key_path,
            verify_pub=verify_pub if key_path is None else None,
        )
        return {
            "version": version,
            "deb_name": deb_name,
            "deb_path": deb_path,
            "deb_bytes": deb_bytes,
            "deb_sha256": sha256_bytes(deb_bytes),
            "manifest_path": manifest_path,
            "sig_path": sig_path,
        }

    def _install_tools_and_mocks(self, sudo_nopass, sudo_password):
        for name in EXTRA_SAFE_TOOLS:
            src = shutil.which(name)
            check(src is not None, f"thiếu công cụ hệ thống bắt buộc cho test OTA: {name}")
            dst = os.path.join(self.srv.bin_dir, name)
            if not os.path.exists(dst):
                os.symlink(src, dst)

        self.set_sudo_mode(nopass=sudo_nopass, expected_pw=sudo_password)
        with open(os.path.join(self.mock_state, "prev_server_ver"), "w", encoding="utf-8") as f:
            f.write(self.srv.extra_env.get("MUOP_UPDATE_FAKE_VERSION", "1.1.20-20"))

        _write_executable(
            os.path.join(self.srv.bin_dir, "sudo"),
            """#!/bin/sh
set -eu
STATE="${MOCK_OTA_STATE:?}"
printf '%s\\n' "$*" >> "$STATE/sudo_argv.log"
env >> "$STATE/sudo_env.log"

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
  if [ -f "$STATE/nopass" ]; then
    [ "$#" -gt 0 ] && exec "$@"
    exit 0
  fi
  echo "sudo: a password is required" >&2
  exit 1
fi

if [ "$mode" = "stdin" ]; then
  IFS= read -r got_pw || got_pw=""
  exp_pw=""
  if [ -f "$STATE/expected_pw" ]; then
    IFS= read -r exp_pw < "$STATE/expected_pw" || true
  fi
  if [ "$got_pw" != "$exp_pw" ]; then
    echo "sudo: Sorry, try again." >&2
    exit 1
  fi
  printf '%s' "$got_pw" > "$STATE/sudo_authenticated_ok"
  chmod 600 "$STATE/sudo_authenticated_ok" 2>/dev/null || true
fi

if [ "$#" -gt 0 ]; then
  exec "$@"
fi
exit 0
""",
        )

        _write_executable(
            os.path.join(self.srv.bin_dir, "apt-get"),
            """#!/bin/sh
set -eu
STATE="${MOCK_OTA_STATE:?}"
printf '%s\\n' "$*" >> "$STATE/apt.log"
deb=""
for a in "$@"; do
  deb="$a"
done
printf '%s\\n' "$deb" >> "$STATE/apt_debs.log"
touch "$STATE/apt_called"

if [ -f "$STATE/apt_fail_pattern" ]; then
  pat="$(cat "$STATE/apt_fail_pattern")"
  base="$(basename "$deb")"
  case "$base" in
    *"$pat"*)
      echo "E: giả lập lỗi cài gói $base" >&2
      exit 100
      ;;
  esac
fi

while [ -f "$STATE/apt_hold" ]; do
  sleep 0.05
done
exit 0
""",
        )

        _write_executable(
            os.path.join(self.srv.bin_dir, "dpkg"),
            """#!/bin/sh
set -eu
if [ "${1:-}" = "--print-architecture" ]; then
  echo "amd64"
  exit 0
fi
exit 0
""",
        )

        _write_executable(
            os.path.join(self.srv.bin_dir, "dpkg-query"),
            """#!/bin/sh
set -eu
STATE="${MOCK_OTA_STATE:?}"
pkg=""
for a in "$@"; do
  pkg="$a"
done
if [ "$pkg" = "muop-agent-server" ] && [ -f "$STATE/prev_server_ver" ]; then
  cat "$STATE/prev_server_ver"
  exit 0
fi
exit 1
""",
        )

    def set_sudo_mode(self, nopass=False, expected_pw="S3cr3t*OTA_Pass!77"):
        nopass_file = os.path.join(self.mock_state, "nopass")
        if nopass:
            with open(nopass_file, "w", encoding="utf-8") as f:
                f.write("1\n")
        elif os.path.exists(nopass_file):
            os.remove(nopass_file)
        pw_file = os.path.join(self.mock_state, "expected_pw")
        with open(pw_file, "w", encoding="utf-8") as f:
            f.write(expected_pw + "\n")
        os.chmod(pw_file, 0o600)

    def updates_dir(self):
        return os.path.join(self.srv.home, ".local", "share", "muop-agent", "updates")

    def connect_sio(self):
        s = Sio(self.srv.base)
        self.sios.append(s)
        return s

    def configure_url(self, url=None, auto_check=False):
        target = self.vps.base_url if url is None else url
        st, res = self.srv.post(
            "/api/update/config", {"url": target, "autoCheck": auto_check}
        )
        check(st == 200 and res.get("ok") is True, f"cấu hình URL lỗi {st}: {res}")
        return res

    def wait_state(self, expected, timeout=20.0):
        def probe():
            st, body = self.srv.get("/api/update/status")
            if st == 200 and body.get("state") == expected:
                return body
            return None

        return self.srv.wait_for(probe, timeout=timeout, interval=0.15, what=f"state={expected}")

    def start(self):
        self.srv.start()
        return self

    def cleanup(self):
        if self._closed:
            return
        self._closed = True
        for s in self.sios:
            s.close()
        self.vps.close()
        # Mở khóa apt_hold nếu còn để tiến trình apply.sh thoát gọn
        hold_file = os.path.join(self.mock_state, "apt_hold")
        if os.path.exists(hold_file):
            try:
                os.remove(hold_file)
            except OSError:
                pass
        self.srv.cleanup()
        leftover = procs_of_root(self.srv.root)
        if leftover:
            terminate(leftover, grace=2.0)
        if not self.keep_root:
            shutil.rmtree(self.work_dir, ignore_errors=True)
            if os.path.exists(self.srv.root) and not procs_of_root(self.srv.root):
                shutil.rmtree(self.srv.root, ignore_errors=True)

    def __enter__(self):
        return self.start()

    def __exit__(self, *_exc):
        self.cleanup()


def make_fake_apply_script(path, status="success", error="", inspect_out=None):
    """Tạo script `apply.sh` giả nhận đủ cờ theo hợp đồng, kiểm tra `--password-file` và ghi `--result-file`."""
    inspect_line = ""
    if inspect_out:
        inspect_line = f'printf "%s\\n" "$*" > "{inspect_out}.argv"\n'
    script = f"""#!/bin/sh
set -eu
{inspect_line}RESULT_FILE=""
PASSWORD_FILE=""
TARGET_VERSION=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --result-file) RESULT_FILE="$2"; shift 2 ;;
    --password-file) PASSWORD_FILE="$2"; shift 2 ;;
    --target-version) TARGET_VERSION="$2"; shift 2 ;;
    --log-file|--prev-dir|--base-url|--health-url|--server|--ui|--pkg|--components) shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$PASSWORD_FILE" ] && [ -f "$PASSWORD_FILE" ]; then
  rm -f "$PASSWORD_FILE"
fi
tmp="${{RESULT_FILE}}.tmp.$$"
printf '{{"status":"{status}","version":"%s","error":"{error}","finishedAt":"2026-12-25T12:00:00Z"}}\\n' "$TARGET_VERSION" > "$tmp"
mv -f "$tmp" "$RESULT_FILE"
exit 0
"""
    _write_executable(path, script)
    return path


# ---------------------------------------------------------------- Các ca kiểm thử (a - k)


def case_a_check_available(binary):
    """a: cấu hình URL, check -> available, currentVersion giả qua MUOP_UPDATE_FAKE_VERSION."""
    with OtaRig("a", binary, fake_version="1.1.20-20") as rig:
        rel = rig.publish_release(version="1.2.0-1", notes="Ghi chú bản 1.2.0-1")

        st, init_status = rig.srv.get("/api/update/status")
        check(st == 200, f"status HTTP {st}")
        check(
            init_status.get("currentVersion") == "1.1.20-20",
            f"currentVersion sai: {init_status}",
        )
        check(init_status.get("state") == "idle", f"state đầu phải idle: {init_status}")
        check(
            has_vietnamese(init_status.get("error") or ""),
            f"chưa cấu hình URL phải có thông báo tiếng Việt: {init_status}",
        )

        # Từ chối URL không hợp lệ
        st_bad, bad_res = rig.srv.post("/api/update/config", {"url": "ftp://invalid.example"})
        check(st_bad == 400 and bad_res.get("ok") is False, f"URL ftp phải bị từ chối: {st_bad} {bad_res}")

        cfg = rig.configure_url(rig.vps.base_url + "///", auto_check=False)
        check(cfg.get("url") == rig.vps.base_url, f"URL không được chuẩn hóa bỏ '/': {cfg}")
        check(cfg.get("autoCheck") is False, f"autoCheck sai: {cfg}")

        st_get, cfg_get = rig.srv.get("/api/update/config")
        check(
            st_get == 200 and cfg_get.get("url") == rig.vps.base_url and cfg_get.get("autoCheck") is False,
            f"GET config không khớp: {cfg_get}",
        )

        st_chk, chk = rig.srv.post("/api/update/check")
        check(st_chk == 200 and chk.get("ok") is True, f"check thất bại: {st_chk} {chk}")
        check(chk.get("state") == "available", f"state phải là available: {chk}")
        check(chk.get("currentVersion") == "1.1.20-20", f"currentVersion đổi: {chk}")
        check(chk.get("latestVersion") == rel["version"], f"latestVersion sai: {chk}")
        check(chk.get("notes") == "Ghi chú bản 1.2.0-1", f"notes sai: {chk}")
        check(chk.get("error") is None, f"không được có error: {chk}")
        check(
            chk.get("installCommand") == f"curl -fsSL {rig.vps.base_url}/install.sh | sh",
            f"installCommand sai: {chk.get('installCommand')}",
        )


def case_b_download_ready_socket(binary):
    """b: tải tới ready, sha256 file khớp, socket update:status đổi dần."""
    with OtaRig("b", binary, fake_version="1.1.20-20") as rig:
        payload = os.urandom(512 * 1024)
        rel = rig.publish_release(version="1.2.0-1", deb_bytes=payload)
        rig.vps.throttle = (64 * 1024, 0.12)

        sio = rig.connect_sio()
        init_ev = sio.wait_event("update:status", timeout=5.0)
        check(init_ev is not None, "kết nối socket mới không nhận update:status ban đầu")

        rig.configure_url(auto_check=False)
        sio.wait_event(
            "update:status",
            lambda d: d.get("config", {}).get("url") == rig.vps.base_url,
            timeout=5.0,
        )
        time.sleep(0.05)
        t0 = time.monotonic()

        st_chk, chk = rig.srv.post("/api/update/check")
        check(st_chk == 200 and chk.get("state") == "available", f"check lỗi: {chk}")

        st_dl, dl = rig.srv.post("/api/update/download")
        check(st_dl == 200 and dl.get("state") == "downloading", f"download không trả downloading: {st_dl} {dl}")

        ready_ev = sio.wait_event(
            "update:status", lambda d: d.get("state") == "ready", timeout=20.0, since=t0
        )
        check(ready_ev is not None, "socket không nhận update:status state=ready")

        final = rig.wait_state("ready", timeout=5.0)
        check(final.get("ok") is True and final.get("error") is None, f"status ready lỗi: {final}")

        # Kiểm tra tệp tải về trên đĩa khớp kích thước và SHA-256
        dl_file = os.path.join(rig.updates_dir(), rel["version"], rel["deb_name"])
        check(os.path.isfile(dl_file), f"không thấy gói đã tải: {dl_file}")
        check(os.path.getsize(dl_file) == len(payload), "kích thước file tải không khớp")
        check(sha256_file(dl_file) == rel["deb_sha256"], "SHA-256 file tải không khớp")

        # Kiểm tra chuỗi sự kiện socket update:status đổi dần
        events = sio.find("update:status", since=t0)
        phases = []
        for ev in events:
            ph = ev.get("state")
            if not phases or phases[-1] != ph:
                phases.append(ph)
        check(
            phases == ["checking", "available", "downloading", "ready"],
            f"chuỗi pha socket không đúng thứ tự: {phases}",
        )
        dl_progress = [
            ev["progress"]["downloadedBytes"]
            for ev in events
            if ev.get("state") == "downloading" and isinstance(ev.get("progress"), dict)
        ]
        check(len(dl_progress) >= 2, f"cần >=2 gói tiến độ downloading, nhận: {dl_progress}")
        check(
            dl_progress == sorted(dl_progress) and dl_progress[-1] > dl_progress[0],
            f"downloadedBytes phải tăng dần: {dl_progress}",
        )
        totals = {
            ev["progress"]["totalBytes"]
            for ev in events
            if ev.get("state") == "downloading" and isinstance(ev.get("progress"), dict)
        }
        check(totals == {len(payload)}, f"totalBytes sai: {totals}")


def case_c_tamper_manifest_sig(binary):
    """c: manifest bị sửa 1 byte hoặc chữ ký sai -> trạng thái không đổi, có error tiếng Việt."""
    with OtaRig("c", binary, fake_version="1.1.20-20") as rig:
        rel = rig.publish_release(version="1.2.0-1", notes="Bản hợp lệ 1.2.0")
        rig.configure_url(auto_check=False)

        # 1) Đang ở idle: sửa 1 byte trong latest.json sau khi đã ký -> giữ nguyên state=idle + error tiếng Việt
        with open(rel["manifest_path"], "rb") as f:
            orig_bytes = f.read()
        idx = orig_bytes.index(b"1.2.0")
        tampered = bytearray(orig_bytes)
        tampered[idx + 4] = ord("9")  # 1.2.0 -> 1.2.9 (1 byte bị sửa)
        with open(rel["manifest_path"], "wb") as f:
            f.write(tampered)

        st1, res1 = rig.srv.post("/api/update/check")
        check(st1 == 200 and res1.get("ok") is False, f"manifest bị sửa phải trả ok=false: {res1}")
        check(res1.get("state") == "idle", f"state phải giữ nguyên idle: {res1}")
        err1 = res1.get("error") or ""
        check(err1 and has_vietnamese(err1), f"lỗi phải là tiếng Việt: {err1!r}")

        # Khôi phục manifest hợp lệ -> available (1.2.0-1)
        with open(rel["manifest_path"], "wb") as f:
            f.write(orig_bytes)
        _, ok_res = rig.srv.post("/api/update/check")
        check(ok_res.get("state") == "available" and ok_res.get("latestVersion") == "1.2.0-1", f"{ok_res}")

        # 2) Đang ở available: ký manifest 1.3.0-1 bằng KHÓA KHÁC -> giữ nguyên available (1.2.0-1) + error tiếng Việt
        other_keys = os.path.join(rig.work_dir, "other-keys")
        other_priv, other_pub, _ = rig.keygen(other_keys)
        rig.publish_release(version="1.3.0-1", key_path=other_priv, verify_pub=other_pub)

        st2, res2 = rig.srv.post("/api/update/check")
        check(st2 == 200 and res2.get("ok") is False, f"chữ ký khóa khác phải bị từ chối: {res2}")
        check(res2.get("state") == "available", f"state phải giữ nguyên available: {res2}")
        check(
            res2.get("latestVersion") == "1.2.0-1",
            f"latestVersion không được đổi sang manifest chữ ký sai: {res2}",
        )
        err2 = res2.get("error") or ""
        check("Chữ ký" in err2 and has_vietnamese(err2), f"lỗi chữ ký sai không rõ: {err2!r}")


def case_d_reject_downgrade_equal(binary):
    """d: manifest cũ hơn hoặc bằng -> không available (từ chối hạ cấp)."""
    with OtaRig("d", binary, fake_version="1.2.0-5") as rig:
        rig.configure_url(auto_check=False)

        # 1) Phiên bản bằng nhau -> idle (không available)
        rig.publish_release(version="1.2.0-5")
        st1, eq_res = rig.srv.post("/api/update/check")
        check(st1 == 200 and eq_res.get("ok") is True, f"check bản bằng nhau lỗi: {eq_res}")
        check(eq_res.get("state") == "idle", f"bản bằng nhau không được available: {eq_res}")
        check(eq_res.get("latestVersion") == "1.2.0-5", f"latestVersion sai: {eq_res}")
        check(eq_res.get("error") is None, f"bản bằng nhau không được báo lỗi: {eq_res}")

        # Gọi download khi phiên bản bằng nhau -> 400 từ chối
        st_dl, dl_res = rig.srv.post("/api/update/download")
        check(st_dl == 400 and dl_res.get("ok") is False, f"download bản bằng nhau phải 400: {st_dl} {dl_res}")

        # 2) Phiên bản cũ hơn (kể cả mandatory=true) -> từ chối hạ cấp, giữ idle
        rig.publish_release(version="1.1.99-99", mandatory=True)
        st2, old_res = rig.srv.post("/api/update/check")
        check(st2 == 200 and old_res.get("ok") is True, f"check bản cũ lỗi: {old_res}")
        check(old_res.get("state") == "idle", f"hạ cấp phải bị từ chối (idle): {old_res}")
        check(old_res.get("mandatory") is False, f"bản cũ không được đánh dấu mandatory: {old_res}")
        check(
            old_res.get("latestVersion") == "1.2.0-5",
            f"latestVersion khi từ chối hạ cấp phải bằng currentVersion: {old_res}",
        )


def case_e_tamper_deb_sha256(binary):
    """e: file deb bị đổi sau khi manifest ký -> sha256 sai, file bị xóa, failed."""
    with OtaRig("e", binary, fake_version="1.1.20-20") as rig:
        good_deb = b"ORIGINAL-SIGNED-DEB-PAYLOAD-" * 200
        rel = rig.publish_release(version="1.2.0-1", deb_bytes=good_deb)
        rig.configure_url(auto_check=False)

        _, chk = rig.srv.post("/api/update/check")
        check(chk.get("state") == "available", f"check lỗi: {chk}")

        # Đổi nội dung file .deb trên VPS sau khi manifest đã ký (giữ cùng kích thước để kiểm đúng nhánh SHA-256)
        corrupted = bytearray(good_deb)
        corrupted[0] ^= 0xFF
        with open(rel["deb_path"], "wb") as f:
            f.write(corrupted)

        st_dl, _ = rig.srv.post("/api/update/download")
        check(st_dl == 200, f"khởi chạy download HTTP {st_dl}")

        failed = rig.wait_state("failed", timeout=15.0)
        check(failed.get("ok") is False, f"failed phải có ok=false: {failed}")
        err = failed.get("error") or ""
        check("SHA-256" in err and has_vietnamese(err), f"thông báo lỗi phải nêu SHA-256 tiếng Việt: {err!r}")

        ver_dir = os.path.join(rig.updates_dir(), rel["version"])
        deb_dst = os.path.join(ver_dir, rel["deb_name"])
        part_dst = deb_dst + ".part"
        check(not os.path.exists(deb_dst), f"file .deb sai SHA-256 phải bị xóa: {deb_dst}")
        check(not os.path.exists(part_dst), f"file .part sai SHA-256 phải bị xóa: {part_dst}")


def case_f_apply_blocked_and_force(binary):
    """f: apply khi có lượt chat đang chạy (fake claude sleep=) -> 409 blockedReason, force=true thì chạy."""
    fake_script = None
    with OtaRig("f", binary, fake_version="1.1.20-20", sudo_nopass=True) as rig:
        fake_script = make_fake_apply_script(
            os.path.join(rig.scripts_dir, "fake-apply-ok.sh"),
            status="success",
            inspect_out=os.path.join(rig.scripts_dir, "apply_run"),
        )
        # Đặt script giả và khởi động lại để server nạp knob MUOP_UPDATE_APPLY_SCRIPT
        rig.srv.extra_env["MUOP_UPDATE_APPLY_SCRIPT"] = fake_script
        rig.srv.restart()
        rig.srv.setup()

        rig.publish_release(version="1.2.0-1")
        rig.configure_url(auto_check=False)
        rig.srv.post("/api/update/check")
        rig.srv.post("/api/update/download")
        rig.wait_state("ready", timeout=15.0)

        # Gửi lượt chat giả giữ bận 20 giây
        send_res, _ = rig.srv.chat("[[FAKE sleep=20]] [[FAKE ok]] giữ lượt bận", wait=False)
        cid = send_res["conversationId"]
        rig.srv.wait_for(
            lambda: rig.srv.streams().get(cid, {}).get("isRunning") is True,
            timeout=10.0,
            interval=0.1,
            what="lượt chat giả bắt đầu chạy",
        )

        _, st_busy = rig.srv.get("/api/update/status")
        check(
            "lượt chat" in (st_busy.get("blockedReason") or ""),
            f"GET status phải báo blockedReason có lượt chat: {st_busy}",
        )

        # Apply không force -> HTTP 409 + blockedReason, script chưa chạy
        st_409, res_409 = rig.srv.post("/api/update/apply", {})
        check(st_409 == 409 and res_409.get("ok") is False, f"mong đợi 409 khi có lượt chạy: {st_409} {res_409}")
        check(
            "lượt chat" in (res_409.get("blockedReason") or ""),
            f"thiếu blockedReason trong 409: {res_409}",
        )
        check(
            not os.path.exists(os.path.join(rig.scripts_dir, "apply_run.argv")),
            "bị chặn 409 nhưng vẫn chạy apply.sh!",
        )

        # Apply với force=true khi lượt chat VẪN đang chạy -> HTTP 200, chạy cài đặt và về idle
        check(rig.srv.streams().get(cid, {}).get("isRunning") is True, "lượt chat đã kết thúc quá sớm")
        st_force, res_force = rig.srv.post("/api/update/apply", {"force": True})
        check(st_force == 200 and res_force.get("ok") is True, f"force=true phải được chạy: {st_force} {res_force}")
        rig.wait_state("idle", timeout=15.0)
        check(
            os.path.isfile(os.path.join(rig.scripts_dir, "apply_run.argv")),
            "force=true không thực thi script cài đặt",
        )


def case_g_apply_password_and_restart(binary):
    """g: apply cần mật khẩu -> needsPassword, rồi apply kèm password (qua file, không lộ argv/log), kill -9/restart đọc result-file -> idle với bản mới."""
    secret_pw = 'S3cr3t*OTA_Pass!77"muop"'
    with OtaRig(
        "g",
        binary,
        fake_version="1.0.0-1",
        apply_script=APPLY_LINUX_SH,
        sudo_nopass=False,
        sudo_password=secret_pw,
    ) as rig:
        # `/api/ping` trả `app_version()` lúc biên dịch, nên nâng từ 1.0.0-1 -> ping_ver để
        # `apply-linux.sh` kiểm tra sức khỏe thật qua `/api/ping` khớp đúng serverVersion.
        _, ping_body = rig.srv.get("/api/ping")
        target_ver = ping_body.get("serverVersion") or "1.1.22-22"
        rel = rig.publish_release(version=target_ver)
        rig.configure_url(auto_check=False)
        rig.srv.post("/api/update/check")
        rig.srv.post("/api/update/download")
        rig.wait_state("ready", timeout=15.0)

        # 1) Chưa truyền mật khẩu -> HTTP 200, needsPassword=true, passwordKind="sudo"
        st_np, np = rig.srv.post("/api/update/apply", {})
        check(st_np == 200 and np.get("ok") is False, f"mong đợi 200 ok=false needsPassword: {st_np} {np}")
        check(
            np.get("needsPassword") is True and np.get("passwordKind") == "sudo",
            f"thiếu needsPassword/passwordKind: {np}",
        )
        check(has_vietnamese(np.get("error") or ""), f"error phải tiếng Việt: {np}")

        # 2) Giữ apt-get lại để mô phỏng đúng thời điểm server cũ bị kill -9 giữa lúc apply-linux.sh đang cài gói
        hold_file = os.path.join(rig.mock_state, "apt_hold")
        called_file = os.path.join(rig.mock_state, "apt_called")
        with open(hold_file, "w", encoding="utf-8") as f:
            f.write("1")

        st_ap, ap = rig.srv.post("/api/update/apply", {"password": secret_pw})
        check(st_ap == 200 and ap.get("ok") is True, f"apply kèm mật khẩu lỗi: {st_ap} {ap}")
        check(
            ap.get("status", {}).get("state") == "installing",
            f"state ngay sau apply phải là installing: {ap}",
        )

        rig.srv.wait_for(
            lambda: os.path.isfile(called_file),
            timeout=10.0,
            interval=0.05,
            what="apply-linux.sh xác thực sudo và gọi apt-get",
        )
        # Xác nhận sudo giả đã nhận đúng mật khẩu qua stdin và file .pw-* đã bị xóa ngay
        with open(os.path.join(rig.mock_state, "sudo_authenticated_ok"), encoding="utf-8") as f:
            check(f.read() == secret_pw, "sudo không nhận đúng mật khẩu từ --password-file")
        os.remove(os.path.join(rig.mock_state, "sudo_authenticated_ok"))
        pw_left = [n for n in os.listdir(rig.updates_dir()) if n.startswith(".pw-")]
        check(not pw_left, f"tệp mật khẩu tạm chưa bị xóa: {pw_left}")

        # Kill -9 server cũ giữa chừng (giữ tiến trình apply-linux.sh tách rời sống tiếp),
        # nâng phiên bản server lên target_ver rồi start lại để apply-linux.sh qua healthcheck /api/ping
        rig.srv.kill9(kill_children=False)
        rig.srv.extra_env["MUOP_UPDATE_FAKE_VERSION"] = target_ver
        os.remove(hold_file)
        rig.srv.start()

        done_st = rig.wait_state("idle", timeout=15.0)
        check(done_st.get("currentVersion") == target_ver, f"currentVersion sau restart sai: {done_st}")
        check(done_st.get("latestVersion") == target_ver, f"latestVersion sau apply sai: {done_st}")
        check(done_st.get("error") is None, f"sau apply thành công không được có error: {done_st}")
        check(
            os.path.isfile(os.path.join(rig.updates_dir(), "current", rel["deb_name"])),
            "gói vừa cài không được chuyển sang updates/current/ để dự phòng rollback",
        )

        # Kiểm tra mật khẩu TUYỆT ĐỐI không xuất hiện trong argv, env của sudo hay bất kỳ file log nào
        for log_path in (
            os.path.join(rig.mock_state, "sudo_argv.log"),
            os.path.join(rig.mock_state, "sudo_env.log"),
            os.path.join(rig.updates_dir(), "apply.log"),
            rig.srv.server_log,
        ):
            if os.path.isfile(log_path):
                with open(log_path, encoding="utf-8", errors="replace") as f:
                    content = f.read()
                check(secret_pw not in content, f"LỘ MẬT KHẨU trong {log_path}!")

        # 3) Kiểm tra thêm nhánh result-file đã ghi XONG trong lúc server đang chết (đối soát ngay lúc boot)
        rel2 = rig.publish_release(version="9.9.0-1")
        rig.srv.post("/api/update/check")
        rig.srv.post("/api/update/download")
        rig.wait_state("ready", timeout=15.0)
        with open(hold_file, "w", encoding="utf-8") as f:
            f.write("1")
        os.remove(called_file)
        st_ap2, _ = rig.srv.post("/api/update/apply", {"password": secret_pw})
        check(st_ap2 == 200, f"apply lần 2 HTTP {st_ap2}")
        rig.srv.wait_for(lambda: os.path.isfile(called_file), timeout=10.0, interval=0.05)
        if os.path.exists(os.path.join(rig.mock_state, "sudo_authenticated_ok")):
            os.remove(os.path.join(rig.mock_state, "sudo_authenticated_ok"))

        # Kill -9 tất cả (kể cả apply.sh đang giữ), tự ghi apply-result.json khi server chết rồi mới start với bản 9.9.0-1
        rig.srv.kill9(kill_children=True)
        os.remove(hold_file)
        result_file = os.path.join(rig.updates_dir(), "apply-result.json")
        with open(result_file, "w", encoding="utf-8") as f:
            json.dump(
                {
                    "status": "success",
                    "version": rel2["version"],
                    "error": "",
                    "finishedAt": "2026-12-25T12:30:00Z",
                },
                f,
            )
        rig.srv.extra_env["MUOP_UPDATE_FAKE_VERSION"] = "9.9.0-1"
        rig.srv.start()

        boot_st = rig.wait_state("idle", timeout=5.0)
        check(boot_st.get("currentVersion") == "9.9.0-1", f"boot reconcile currentVersion: {boot_st}")
        check(not os.path.exists(result_file), "apply-result.json phải được xóa sau khi đối soát lúc khởi động")


def case_h_apply_failed_rolledback(binary):
    """h: script cài báo rolledback và failed -> state failed có lỗi tiếng Việt rõ ràng."""
    secret_pw = "CorrectSudoPass_88!"
    with OtaRig(
        "h",
        binary,
        fake_version="1.1.20-20",
        apply_script=APPLY_LINUX_SH,
        sudo_nopass=False,
        sudo_password=secret_pw,
    ) as rig:
        # Đồng bộ phiên bản hiện tại với `/api/ping` để rollback healthcheck xác nhận đúng bản cũ
        _, ping_body = rig.srv.get("/api/ping")
        prev_ver = ping_body.get("serverVersion") or "1.1.22"
        rig.srv.extra_env["MUOP_UPDATE_FAKE_VERSION"] = prev_ver
        with open(os.path.join(rig.mock_state, "prev_server_ver"), "w", encoding="utf-8") as f:
            f.write(prev_ver)
        rig.srv.restart()

        # Đặt sẵn gói bản cũ trong updates/current/ để apply-linux.sh rollback thật
        cur_dir = os.path.join(rig.updates_dir(), "current")
        os.makedirs(cur_dir, exist_ok=True)
        with open(os.path.join(cur_dir, f"muop-agent-server_{prev_ver}_amd64.deb"), "wb") as f:
            f.write(f"PREV-DEB-{prev_ver}".encode("utf-8"))

        # Cấu hình apt-get giả làm lỗi gói 9.9.9-1 nhưng cho phép cài lại gói rollback prev_ver
        with open(os.path.join(rig.mock_state, "apt_fail_pattern"), "w", encoding="utf-8") as f:
            f.write("9.9.9-1")

        rig.publish_release(version="9.9.9-1")
        rig.configure_url(auto_check=False)
        rig.srv.post("/api/update/check")
        rig.srv.post("/api/update/download")
        rig.wait_state("ready", timeout=15.0)

        # 1) Rollback -> apply-linux.sh ghi status="rolledback" -> server chuyển sang state="failed" kèm thông báo khôi phục
        st1, res1 = rig.srv.post("/api/update/apply", {"password": secret_pw})
        check(st1 == 200 and res1.get("ok") is True, f"apply khởi chạy lỗi: {st1} {res1}")
        rb_state = rig.wait_state("failed", timeout=20.0)
        check(rb_state.get("ok") is False, f"rolledback phải cho ok=false: {rb_state}")
        rb_err = rb_state.get("error") or ""
        check(
            "khôi phục thành công" in rb_err and prev_ver in rb_err,
            f"error sau rolledback phải nêu đã khôi phục thành công về {prev_ver}: {rb_err!r}",
        )

        # 2) Báo failed (sai mật khẩu + savePassword=true): gói đã tải vẫn còn để thử lại ngay,
        #    state="failed" với "Mật khẩu không đúng" và mật khẩu sai đã lưu tự bị xóa
        st2, res2 = rig.srv.post(
            "/api/update/apply", {"password": "WrongPassword_000", "savePassword": True}
        )
        check(st2 == 200 and res2.get("ok") is True, f"apply thử lại từ failed lỗi: {st2} {res2}")
        rig.srv.wait_for(
            lambda: (lambda b: b if b.get("state") == "failed" and "Mật khẩu không đúng" in (b.get("error") or "") else None)(
                rig.srv.get("/api/update/status")[1]
            ),
            timeout=15.0,
            interval=0.15,
            what="state=failed với lỗi Mật khẩu không đúng",
        )
        st3, res3 = rig.srv.post("/api/update/apply", {})
        check(
            st3 == 200 and res3.get("needsPassword") is True,
            f"mật khẩu lưu sai phải bị xóa để hỏi lại: {st3} {res3}",
        )


def case_i_cancel_downloading(binary):
    """i: hủy khi đang tải -> dừng curl, xóa .part, quay về available."""
    with OtaRig("i", binary, fake_version="1.1.20-20") as rig:
        payload = os.urandom(512 * 1024)
        rel = rig.publish_release(version="1.2.0-1", deb_bytes=payload)
        rig.vps.throttle = (32 * 1024, 0.30)  # ~4.8s tổng thời gian tải

        sio = rig.connect_sio()
        rig.configure_url(auto_check=False)
        rig.srv.post("/api/update/check")

        t0 = time.monotonic()
        st_dl, dl = rig.srv.post("/api/update/download")
        check(st_dl == 200 and dl.get("state") == "downloading", f"download không chạy: {st_dl} {dl}")

        part_path = os.path.join(rig.updates_dir(), rel["version"], rel["deb_name"] + ".part")
        final_path = os.path.join(rig.updates_dir(), rel["version"], rel["deb_name"])
        rig.srv.wait_for(
            lambda: os.path.isfile(part_path) and os.path.getsize(part_path) > 0,
            timeout=10.0,
            interval=0.05,
            what="file .part bắt đầu nhận dữ liệu",
        )

        st_can, can = rig.srv.post("/api/update/cancel")
        check(st_can == 200 and can.get("ok") is True, f"cancel lỗi: {st_can} {can}")
        check(can.get("state") == "available", f"sau cancel phải về available: {can}")
        check(can.get("progress") is None and can.get("error") is None, f"cancel còn progress/error: {can}")

        check(
            sio.wait_event("update:status", lambda d: d.get("state") == "available", timeout=5.0, since=t0)
            is not None,
            "socket không nhận update:status=available sau khi hủy",
        )
        time.sleep(0.5)
        _, after = rig.srv.get("/api/update/status")
        check(after.get("state") == "available" and after.get("error") is None, f"trạng thái bị lệch sau cancel: {after}")
        check(not os.path.exists(part_path), f"file .part phải bị xóa khi cancel: {part_path}")
        check(not os.path.exists(final_path), f"file đích không được tồn tại khi đã cancel: {final_path}")


def case_j_vps_drop_and_resume(binary):
    """j: VPS tắt giữa chừng -> failed, tải lại thành ready; kiểm chứng resume HTTP Range (curl -C -)."""
    with OtaRig("j", binary, fake_version="1.1.20-20") as rig:
        payload = os.urandom(512 * 1024)
        rel = rig.publish_release(version="1.2.0-1", deb_bytes=payload)
        rig.configure_url(auto_check=False)
        rig.srv.post("/api/update/check")

        # 1) VPS ngắt kết nối sau 200 KB rồi tắt hẳn -> state=failed
        rig.vps.drop_after_bytes = 200 * 1024
        st_dl1, _ = rig.srv.post("/api/update/download")
        check(st_dl1 == 200, f"download lần 1 HTTP {st_dl1}")
        failed_st = rig.wait_state("failed", timeout=15.0)
        check(failed_st.get("ok") is False, f"VPS ngắt giữa chừng phải failed: {failed_st}")
        check(
            has_vietnamese(failed_st.get("error") or ""),
            f"error khi VPS ngắt phải tiếng Việt: {failed_st}",
        )

        # VPS sống lại: gọi download lại từ failed -> thành công tới ready, SHA-256 khớp
        rig.vps.drop_after_bytes = None
        rig.vps.clear_requests()
        st_dl2, _ = rig.srv.post("/api/update/download")
        check(st_dl2 == 200, f"download lại sau failed HTTP {st_dl2}")
        rig.wait_state("ready", timeout=15.0)
        dl_file1 = os.path.join(rig.updates_dir(), rel["version"], rel["deb_name"])
        check(sha256_file(dl_file1) == rel["deb_sha256"], "SHA-256 sau khi tải lại không khớp")

        # 2) Kiểm chứng `curl -C -` gửi HTTP Range (206 Partial Content) nối tiếp file .part có sẵn trên đĩa
        payload2 = os.urandom(512 * 1024)
        rel2 = rig.publish_release(version="1.3.0-1", deb_bytes=payload2)
        _, chk2 = rig.srv.post("/api/update/check")
        check(chk2.get("state") == "available", f"check 1.3.0-1 lỗi: {chk2}")

        part2 = os.path.join(rig.updates_dir(), rel2["version"], rel2["deb_name"] + ".part")
        rig.vps.pause_after_bytes = (256 * 1024, 15.0)
        rig.srv.post("/api/update/download")
        rig.srv.wait_for(
            lambda: os.path.isfile(part2) and os.path.getsize(part2) >= 128 * 1024,
            timeout=10.0,
            interval=0.05,
            what="tải dở >= 128 KB vào .part",
        )
        # Dừng đột ngột server khi đang tải dở để giữ nguyên file .part trên đĩa, rồi nối lại
        rig.srv.kill9()
        rig.vps.pause_after_bytes = None
        rig.vps.clear_requests()
        check(os.path.isfile(part2), "file .part phải còn trên đĩa trước khi resume")
        resumed_from = os.path.getsize(part2)
        check(
            0 < resumed_from < len(payload2),
            f"kích thước .part trước khi resume bất thường: {resumed_from}",
        )
        rig.srv.start()

        st_res, _ = rig.srv.post("/api/update/download")
        check(st_res == 200, f"download resume HTTP {st_res}")
        rig.wait_state("ready", timeout=15.0)

        dl_file2 = os.path.join(rig.updates_dir(), rel2["version"], rel2["deb_name"])
        check(os.path.getsize(dl_file2) == len(payload2), "kích thước file sau resume không khớp")
        check(sha256_file(dl_file2) == rel2["deb_sha256"], "SHA-256 sau resume HTTP Range không khớp")

        deb_reqs = [
            r for r in rig.vps.snapshot_requests() if r["path"].endswith(rel2["deb_name"])
        ]
        check(
            any(r.get("range") == f"bytes={resumed_from}-" for r in deb_reqs),
            f"curl -C - không gửi Range header nối tiếp từ {resumed_from}: {deb_reqs}",
        )


def case_k_auto_check_periodic(binary):
    """k: autoCheck định kỳ qua MUOP_UPDATE_CHECK_SECS tự phát hiện bản mới mà không cần gọi /check."""
    with OtaRig("k", binary, fake_version="1.1.20-20", check_secs=2) as rig:
        rig.publish_release(version="1.2.0-1", notes="Tự động kiểm tra vòng 1")
        sio = rig.connect_sio()
        t0 = time.monotonic()

        # Chỉ bật autoCheck + URL, KHÔNG gọi POST /api/update/check
        rig.configure_url(auto_check=True)

        st1 = rig.wait_state("available", timeout=10.0)
        check(st1.get("latestVersion") == "1.2.0-1", f"autoCheck vòng 1 sai version: {st1}")
        check(
            sio.wait_event(
                "update:status",
                lambda d: d.get("state") == "available" and d.get("latestVersion") == "1.2.0-1",
                timeout=5.0,
                since=t0,
            )
            is not None,
            "autoCheck không phát update:status qua socket",
        )

        # Đăng tiếp bản mới hơn 1.2.5-1 trên VPS -> vòng lặp định kỳ tự cập nhật latestVersion
        rig.publish_release(version="1.2.5-1", notes="Tự động kiểm tra vòng 2")
        rig.srv.wait_for(
            lambda: rig.srv.get("/api/update/status")[1].get("latestVersion") == "1.2.5-1",
            timeout=10.0,
            interval=0.2,
            what="autoCheck định kỳ nâng latestVersion lên 1.2.5-1",
        )

        # Tắt autoCheck -> đăng 1.3.0-1 thì sau hơn 1 chu kỳ vẫn giữ 1.2.5-1
        rig.configure_url(auto_check=False)
        rig.publish_release(version="1.3.0-1", notes="Không được tự lấy khi autoCheck=false")
        time.sleep(3.2)
        _, after_off = rig.srv.get("/api/update/status")
        check(
            after_off.get("latestVersion") == "1.2.5-1",
            f"autoCheck=false nhưng vẫn tự kiểm tra: {after_off}",
        )


CASES = [
    ("a", "check_available", case_a_check_available),
    ("b", "download_ready_socket", case_b_download_ready_socket),
    ("c", "tamper_manifest_sig", case_c_tamper_manifest_sig),
    ("d", "reject_downgrade_equal", case_d_reject_downgrade_equal),
    ("e", "tamper_deb_sha256", case_e_tamper_deb_sha256),
    ("f", "apply_blocked_and_force", case_f_apply_blocked_and_force),
    ("g", "apply_password_and_restart", case_g_apply_password_and_restart),
    ("h", "apply_failed_rolledback", case_h_apply_failed_rolledback),
    ("i", "cancel_downloading", case_i_cancel_downloading),
    ("j", "vps_drop_and_resume", case_j_vps_drop_and_resume),
    ("k", "auto_check_periodic", case_k_auto_check_periodic),
]


def main():
    ap = argparse.ArgumentParser(description="Kiểm thử OTA trên server cô lập (a-k).")
    ap.add_argument("--list", action="store_true", help="Liệt kê các ca kiểm thử (a-k)")
    ap.add_argument("--only", default="", help="Chỉ chạy các ca được chọn (vd: a,b,apply_blocked_and_force)")
    args = ap.parse_args()

    if args.list:
        for letter, slug, fn in CASES:
            doc = (fn.__doc__ or "").strip().splitlines()[0]
            print(f"{letter} ({slug}): {doc}")
        return 0

    want = {x.strip() for x in args.only.split(",") if x.strip()}
    selected = [
        (letter, slug, fn)
        for letter, slug, fn in CASES
        if not want or letter in want or slug in want
    ]
    if not selected:
        print(f"Không tìm thấy ca nào khớp --only={args.only!r}", file=sys.stderr)
        return 2

    guard = guard_main_server()
    binary = server_binary()
    results = []
    keep_root = bool(os.environ.get("MUOP_TEST_KEEP_ROOT"))

    for letter, slug, fn in selected:
        t0 = time.monotonic()
        before_tmp = set(os.listdir(tempfile.gettempdir()))
        try:
            fn(binary)
            status, detail = "PASS", ""
        except AssertionError as e:
            status, detail = "FAIL", str(e)
        except Exception as e:  # noqa: BLE001
            status, detail = "FAIL", f"{type(e).__name__}: {e}\n{traceback.format_exc(limit=3)}"

        # Kiểm tra không còn thư mục tạm của ca vừa chạy bị sót lại
        if not keep_root:
            after_tmp = set(os.listdir(tempfile.gettempdir()))
            leaked = sorted(
                n
                for n in (after_tmp - before_tmp)
                if n.startswith((f"muop-ota-{letter}-", f"muop-ota-vps-{letter}-"))
            )
            if leaked and status == "PASS":
                status = "FAIL"
                detail = f"rò rỉ thư mục tạm chưa dọn: {leaked}"

        elapsed = time.monotonic() - t0
        results.append((letter, slug, status, detail))
        suffix = f" - {detail}" if detail else ""
        print(f"[{status}] {letter} ({slug}) ({elapsed:.1f}s){suffix}", flush=True)

    ok, report = guard.check()
    before_pid = report["before"]["pid"]
    after_pid = report["after"]["pid"]
    print(
        f"server gốc 8787: {'không đổi' if ok else 'BỊ ẢNH HƯỞNG'} "
        f"(PID {before_pid} -> {after_pid}, HTTP {report['before']['status']} -> {report['after']['status']})"
    )
    if not ok:
        print(f"  vấn đề: {report['problems']}", file=sys.stderr)

    passed = sum(1 for r in results if r[2] == "PASS")
    failed = [r for r in results if r[2] != "PASS"]
    print(f"PASS={passed} FAIL={len(failed)}")
    return 1 if failed or not ok else 0


if __name__ == "__main__":
    sys.exit(main())
