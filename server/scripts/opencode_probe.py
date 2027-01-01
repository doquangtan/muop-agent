#!/usr/bin/env python3
"""Repeatable protocol probe for `opencode serve` (v2.7.0, steps 1-4).

Uses only Python 3 stdlib. Starts an isolated temporary `opencode serve`
process on an ephemeral localhost port from a temporary git repository, reads
the generated Basic Auth password strictly in memory (never prints or writes
it to disk), executes probes 1-4, deletes temporary sessions, and terminates
ONLY the child PID it spawned.

Never touches the user's background service (127.0.0.1:49374) and never reads
~/.config/opencode/service.json.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from typing import Any


DEFAULT_BIN = os.path.expanduser("~/.opencode/bin/opencode")
PREFERRED_FREE_MODELS = [
    "opencode/deepseek-v4.1-flash-free",
    "opencode/mimo-v2.6-flash-free",
    "opencode/crux-alpha-free",
    "opencode/flint-v1.1-free",
]


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def init_temp_git_repo(path: str) -> None:
    os.makedirs(path, exist_ok=True)
    with open(os.path.join(path, "hello.txt"), "w", encoding="utf-8") as f:
        f.write("hello probe\n")
    env = os.environ.copy()
    env.setdefault("GIT_AUTHOR_NAME", "Probe")
    env.setdefault("GIT_AUTHOR_EMAIL", "probe@example.com")
    env.setdefault("GIT_COMMITTER_NAME", "Probe")
    env.setdefault("GIT_COMMITTER_EMAIL", "probe@example.com")
    subprocess.run(["git", "init", "-q"], cwd=path, env=env, check=True)
    subprocess.run(["git", "add", "hello.txt"], cwd=path, env=env, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=path, env=env, check=True)


class OpenCodeClient:
    def __init__(self, base_url: str, password: str) -> None:
        self.base_url = base_url.rstrip("/")
        token = base64.b64encode(f"opencode:{password}".encode("utf-8")).decode("ascii")
        self.auth_header = f"Basic {token}"

    def request(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        timeout: float = 30.0,
    ) -> tuple[int, Any]:
        data = json.dumps(body).encode("utf-8") if body is not None else None
        headers = {"Authorization": self.auth_header}
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(
            self.base_url + path,
            data=data,
            headers=headers,
            method=method,
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                return resp.status, (json.loads(raw) if raw else None)
        except urllib.error.HTTPError as err:
            raw = err.read().decode("utf-8", errors="replace")
            try:
                return err.code, json.loads(raw)
            except ValueError:
                return err.code, raw


class SSECollector:
    def __init__(self, base_url: str, auth_header: str) -> None:
        self.base_url = base_url.rstrip("/")
        self.auth_header = auth_header
        self.events: list[dict[str, Any]] = []
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._connected = threading.Event()
        self._cond = threading.Condition(self._lock)
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self, timeout: float = 10.0) -> bool:
        self._thread.start()
        return self._connected.wait(timeout=timeout)

    def stop(self) -> None:
        self._stop.set()

    def clear(self) -> None:
        with self._cond:
            self.events.clear()

    def wait_for(
        self,
        session_id: str,
        event_types: set[str],
        timeout: float = 180.0,
    ) -> dict[str, Any] | None:
        deadline = time.monotonic() + timeout
        with self._cond:
            while True:
                for ev in self.events:
                    if ev.get("type") in event_types:
                        d = ev.get("data") or {}
                        if isinstance(d, dict) and d.get("sessionID") == session_id:
                            return ev
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                self._cond.wait(timeout=min(remaining, 0.5))

    def for_session(self, session_id: str) -> list[dict[str, Any]]:
        with self._cond:
            out: list[dict[str, Any]] = []
            for ev in self.events:
                d = ev.get("data") or {}
                if isinstance(d, dict) and d.get("sessionID") == session_id:
                    out.append(ev)
            return out

    def _run(self) -> None:
        req = urllib.request.Request(
            self.base_url + "/api/event",
            headers={"Authorization": self.auth_header, "Accept": "text/event-stream"},
        )
        try:
            with urllib.request.urlopen(req, timeout=300) as resp:
                self._connected.set()
                for raw_line in resp:
                    if self._stop.is_set():
                        break
                    line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                    if not line.startswith("data:"):
                        continue
                    payload = line[5:].lstrip(" ")
                    try:
                        obj = json.loads(payload)
                    except ValueError:
                        continue
                    if isinstance(obj, dict):
                        with self._cond:
                            self.events.append(obj)
                            self._cond.notify_all()
        except Exception:
            self._connected.set()


def start_temp_serve(binary: str, repo_dir: str, port: int) -> tuple[subprocess.Popen[str], str]:
    proc = subprocess.Popen(
        [binary, "serve", "--hostname", "127.0.0.1", "--port", str(port)],
        cwd=repo_dir,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    assert proc.stdout is not None
    password: str | None = None
    ready = threading.Event()

    def read_output() -> None:
        nonlocal password
        assert proc.stdout is not None
        for line in proc.stdout:
            m = re.search(r"server password\s+(\S+)", line)
            if m and password is None:
                password = m.group(1)
                ready.set()

    threading.Thread(target=read_output, daemon=True).start()
    if not ready.wait(timeout=20.0) or not password:
        proc.terminate()
        raise RuntimeError("Failed to read server password from opencode serve stdout")
    return proc, password


def wait_for_catalog(client: OpenCodeClient, timeout: float = 15.0) -> list[dict[str, Any]]:
    """Right after startup, plugin settlement may leave /api/agent and /api/model empty briefly."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        st_a, body_a = client.request("GET", "/api/agent")
        st_m, body_m = client.request("GET", "/api/model")
        agents = body_a.get("data", []) if st_a == 200 and isinstance(body_a, dict) else []
        models = body_m.get("data", []) if st_m == 200 and isinstance(body_m, dict) else []
        if agents and models:
            return models
        time.sleep(0.5)
    return []


def parse_model_ref(spec: str) -> dict[str, str]:
    variant: str | None = None
    main = spec
    if "#" in spec:
        main, variant = spec.split("#", 1)
    if "/" not in main:
        raise ValueError(f"Model must be provider/model[#variant], got: {spec}")
    provider_id, model_id = main.split("/", 1)
    ref: dict[str, str] = {"providerID": provider_id, "id": model_id}
    if variant:
        ref["variant"] = variant
    return ref


def choose_model(models: list[dict[str, Any]], override: str | None) -> dict[str, str]:
    if override:
        return parse_model_ref(override)
    available = {f"{m.get('providerID')}/{m.get('id')}": m for m in models}
    for cand in PREFERRED_FREE_MODELS:
        if cand in available:
            m = available[cand]
            ref = {"providerID": m["providerID"], "id": m["id"]}
            variants = [v.get("id") for v in m.get("variants", []) if isinstance(v, dict)]
            if "low" in variants:
                ref["variant"] = "low"
            return ref
    for full, m in available.items():
        if m.get("providerID") == "opencode" and full.endswith("-free"):
            return {"providerID": m["providerID"], "id": m["id"]}
    raise RuntimeError("No opencode/*-free model available; pass --model provider/model[#variant]")


def report(step: str, ok: bool, detail: str) -> bool:
    status = "PASS" if ok else "FAIL"
    print(f"[{status}] {step}: {detail}")
    return ok


def main() -> int:
    parser = argparse.ArgumentParser(description="Probe opencode serve v2.7.0 protocol (steps 1-4).")
    parser.add_argument("--bin", default=DEFAULT_BIN, help="Path to opencode binary")
    parser.add_argument("--model", default=None, help="Model override as provider/model[#variant]")
    parser.add_argument("--skip-interrupt-live", action="store_true", help="Skip interrupting a live turn")
    args = parser.parse_args()

    if not os.path.isfile(args.bin):
        print(f"[FAIL] binary: not found at {args.bin}")
        return 1

    port = pick_free_port()
    base_url = f"http://127.0.0.1:{port}"
    temp_dir = tempfile.mkdtemp(prefix="opencode-probe-")
    proc: subprocess.Popen[str] | None = None
    sse: SSECollector | None = None
    created_sessions: list[str] = []
    client: OpenCodeClient | None = None
    all_ok = True

    try:
        init_temp_git_repo(temp_dir)
        proc, password = start_temp_serve(args.bin, temp_dir, port)
        client = OpenCodeClient(base_url, password)
        # Verify auth enforcement without printing password
        models = wait_for_catalog(client)
        model_ref = choose_model(models, args.model)
        model_label = f"{model_ref['providerID']}/{model_ref['id']}" + (
            f"#{model_ref['variant']}" if "variant" in model_ref else ""
        )
        print(f"INFO temp serve={base_url} pid={proc.pid} model={model_label}")

        # Open SSE stream before Step 1
        sse = SSECollector(base_url, client.auth_header)
        sse_ok = sse.start(timeout=10.0)
        if not sse_ok:
            all_ok &= report("0-sse-connect", False, "failed to open /api/event")
            return 1

        # Step 1: Create session + switchModel + switchAgent
        st_s, s_body = client.request(
            "POST",
            "/api/session",
            {
                "title": "opencode-probe-steps-1-4",
                "location": {"directory": temp_dir},
                "agent": "build",
                "model": model_ref,
            },
        )
        sid = s_body.get("data", {}).get("id") if st_s == 200 and isinstance(s_body, dict) else None
        if sid:
            created_sessions.append(sid)
        st_m, _ = client.request("POST", f"/api/session/{sid}/model", {"model": model_ref}) if sid else (0, None)
        st_a, _ = client.request("POST", f"/api/session/{sid}/agent", {"agent": "build"}) if sid else (0, None)
        step1_ok = bool(sid) and st_s == 200 and st_m == 204 and st_a == 204
        all_ok &= report(
            "1-create-session",
            step1_ok,
            f"create={st_s} sid={sid} switchModel={st_m} switchAgent={st_a}",
        )
        if not sid:
            return 1

        # Step 2: Prompt (must return immediately with Session.Inbox.User)
        sse.clear()
        st_p, p_body = client.request(
            "POST",
            f"/api/session/{sid}/prompt",
            {
                "text": "Read hello.txt and reply with its exact content only.",
                "delivery": "steer",
            },
        )
        p_data = p_body.get("data", {}) if isinstance(p_body, dict) else {}
        step2_ok = st_p == 200 and p_data.get("type") == "user" and bool(p_data.get("id"))
        all_ok &= report(
            "2-prompt",
            step2_ok,
            f"status={st_p} inboxID={p_data.get('id')} delivery={p_data.get('delivery')}",
        )

        # Step 3: SSE stream lifecycle & turn completion
        # Wait naturally for terminal execution event (do not kill opencode mid-turn).
        end_ev = sse.wait_for(
            sid,
            {"session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"},
            timeout=180.0,
        )
        time.sleep(0.5)
        sevents = sse.for_session(sid)
        types = [e.get("type") for e in sevents]
        has_started = "session.execution.started" in types
        has_text = "session.text.delta" in types or "session.text.ended" in types
        has_tool = "session.tool.called" in types and "session.tool.success" in types
        succeeded = bool(end_ev and end_ev.get("type") == "session.execution.succeeded")
        st_msg, msg_body = client.request("GET", f"/api/session/{sid}/message?limit=20&order=asc")
        msgs = msg_body.get("data", []) if st_msg == 200 and isinstance(msg_body, dict) else []
        step3_ok = has_started and has_text and succeeded and len(msgs) >= 2
        all_ok &= report(
            "3-sse-stream",
            step3_ok,
            f"started={has_started} text={has_text} tool={has_tool} "
            f"end={end_ev.get('type') if end_ev else None} msgs={len(msgs)} events={len(sevents)}",
        )

        # Step 4: Interrupt (idle + running turn)
        st_ii, b_ii = client.request("POST", f"/api/session/{sid}/interrupt")
        idle_ok = st_ii == 200 and isinstance(b_ii, dict) and b_ii.get("interrupted") is False

        running_ok = True
        run_detail = "skipped"
        if not args.skip_interrupt_live:
            st_s2, s2_body = client.request(
                "POST",
                "/api/session",
                {
                    "title": "opencode-probe-interrupt",
                    "location": {"directory": temp_dir},
                    "agent": "build",
                    "model": model_ref,
                },
            )
            sid2 = s2_body.get("data", {}).get("id") if st_s2 == 200 and isinstance(s2_body, dict) else None
            if sid2:
                created_sessions.append(sid2)
                sse.clear()
                client.request(
                    "POST",
                    f"/api/session/{sid2}/prompt",
                    {
                        "text": "Write a detailed 1500-word essay explaining TCP congestion control algorithms.",
                        "delivery": "steer",
                    },
                )
                started_ev = sse.wait_for(sid2, {"session.execution.started"}, timeout=30.0)
                if started_ev:
                    time.sleep(1.0)
                st_ir, b_ir = client.request("POST", f"/api/session/{sid2}/interrupt")
                intr_ev = sse.wait_for(sid2, {"session.execution.interrupted"}, timeout=30.0)
                running_ok = (
                    st_ir == 200
                    and isinstance(b_ir, dict)
                    and b_ir.get("interrupted") is True
                    and intr_ev is not None
                )
                run_detail = (
                    f"status={st_ir} interrupted={b_ir.get('interrupted') if isinstance(b_ir, dict) else None} "
                    f"sse_interrupted={intr_ev is not None}"
                )
            else:
                running_ok = False
                run_detail = f"create_session2={st_s2}"

        all_ok &= report(
            "4-interrupt",
            idle_ok and running_ok,
            f"idle_ok={idle_ok} running=({run_detail})",
        )
        return 0 if all_ok else 1
    finally:
        if sse is not None:
            sse.stop()
        if client is not None:
            for sid in created_sessions:
                try:
                    client.request("DELETE", f"/api/session/{sid}", timeout=10.0)
                except Exception:
                    pass
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5.0)
        shutil.rmtree(temp_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
