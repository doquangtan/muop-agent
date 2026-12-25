#!/usr/bin/env python3
"""CLI `claude` GIẢ cho bộ test PM mode chạy trên server cô lập.

Không gọi model, không cần đăng nhập, không đọc credential. Chỉ dùng thư viện chuẩn Python 3
(chạy được bằng `python3 -I`). Server trỏ tới file này qua `MUOP_CLAUDE_BIN`.

Giao thức giả (đủ để một lượt chat Claude của server chạy hết vòng):
  * `claude auth status --json`  -> JSON đã đăng nhập (giả), để server coi như Claude đã đăng nhập.
  * `claude --help`              -> văn bản trợ giúp tối thiểu (không có mức --effort).
  * `claude --output-format stream-json --input-format stream-json ...` -> tiến trình SỐNG nhiều lượt:
    mỗi dòng `{"type":"user",...}` trên stdin là một lượt; trả `system/init` (một lần), `stream_event`,
    `assistant`, `result` trên stdout; ghi transcript JSONL tối thiểu vào
    `$HOME/.claude/projects/<cwd>/<session>.jsonl` để scanner đọc được.
  * `control_request` (initialize, get_usage, interrupt, stop_task...) được trả lời bằng `control_response`.
  * Đóng stdin: xong lượt đang chạy rồi thoát mã 0. SIGTERM/SIGINT: thoát ngay mã 143.

Điều khiển hành vi bằng đánh dấu `[[FAKE ...]]` trong prompt (có thể đặt nhiều đánh dấu một lượt):
  [[FAKE ok]]                       trả lời kèm <muop-report> status=done
  [[FAKE blocked reason=...]]       báo cáo status=blocked, summary/issues = reason
  [[FAKE failed]]                   báo cáo status=failed (lượt vẫn thành công ở mức CLI)
  [[FAKE testfail issue=... recommend=...]]
                                    báo cáo tester thất bại: status=failed, issues, recommendations, checks
                                    (nhiều mục ngăn bằng `|`; nhận thêm checks=..., summary=...)
  [[FAKE testok]]                   báo cáo tester đạt: status=done với checks (nhận thêm checks=..., summary=...)
  [[FAKE fail]]                     result is_error=true (lượt lỗi ở mức CLI)
  [[FAKE crash code=N]]             thoát đột ngột mã N giữa lượt (không có result)
  [[FAKE ratelimit]]                rate_limit_event rejected + result lỗi 429 "You've hit your limit"
  [[FAKE sleep=SECS]]               giữ lượt đang chạy SECS giây rồi trả lời (vẫn phản hồi SIGTERM/interrupt)
  [[FAKE barrier=2]]                chờ đủ hai worker của server thử rồi cùng trả kết quả
  [[FAKE nomarker]]                 trả lời KHÔNG có khối <muop-report>
  [[FAKE badreport]]                khối <muop-report> có JSON hỏng
  [[FAKE files=a,b]]                ghi file thật vào cwd (đường dẫn tương đối, không thoát khỏi cwd)
  [[FAKE pm]] / [[FAKE pm noack]]   conversation PM: khi nhận phong bì <muop-pm-event ... toSeq="M"> thì ghi
                                    một dòng JSON vào $PM_INBOX rồi GET /api/delegation/events?...&afterSeq=M
                                    để ack như model thật; `noack` = KHÔNG ack (mô phỏng PM chết giữa chừng).
                                    Cờ được nhớ theo session trong $FAKE_STATE_DIR (mặc định $HOME/.fake_claude).
  [[FAKE pm failfirst]]             thoát sau PM-READY để harness chặn lần spawn đánh thức đầu tiên.
  [[FAKE pm ratelimit]]             PM-READY bình thường, ghi phong bì nhưng trả 429 và không tự ack.
  [[FAKE pm slowwake=SECS]]         lượt đánh thức (phong bì) ack xong rồi giữ lượt SECS giây (vẫn phản hồi interrupt):
                                    mô phỏng điều phối viên đang bận khi người dùng đổi điều phối viên.
  [[FAKE pm editplan]]              conversation PM: khi phong bì có sự kiện `plan_revision_requested`, fake đọc body JSON
                                    từ `$FAKE_STATE_DIR/plan_edit.json` (do kịch bản ghi trước), điền `planId` của sự kiện
                                    nếu body chưa có, POST /api/delegation/plan/edit (như tool MCP `pm_edit_plan`), rồi
                                    đổi tên file thành `plan_edit.json.done` (mỗi file chỉ dùng một lần). Kết quả (HTTP,
                                    ok, revision, error) ghi vào bản ghi $PM_INBOX ở khóa `edit`. Sửa xong mới ack.
Lượt chuyển giao điều phối viên (khối <muop-pm-coordinator-takeover>, mã tin `pm-coordinator:`): fake đọc
parentConversationId, planId, afterSeq và danh sách task trong khối, gọi GET /api/delegation/events (giống
pm_next_event: afterSeq ack tới mốc đó), rồi gọi lần nữa với afterSeq=nextSeq để ack sự kiện vừa nhận, ghi một bản
ghi `{"takeover": true, ...}` vào $PM_INBOX rồi trả lời.
Prompt không có đánh dấu nào: trả lời "FAKE-REPLY"; nếu prompt có chỉ dẫn <muop-report> (prompt worker) thì
kèm báo cáo done.

Mỗi bản ghi `turn` trong FAKE_LOG có `prompt` (400 ký tự đầu), `prompt_full` (nguyên văn phần chữ nhận được,
gồm khối `[Tệp đính kèm]` nếu có) và `image_blocks` (số block image của dòng user).
Biến môi trường: FAKE_LOG (nhật ký JSONL mọi lượt), PM_INBOX (JSONL phong bì PM đã nhận), PORT hoặc
MUOP_API_BASE (địa chỉ REST của server để ack), FAKE_STATE_DIR.
"""

import json
import os
import queue
import re
import signal
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timezone

OUT_LOCK = threading.Lock()
LOG_LOCK = threading.Lock()
INTERRUPT = threading.Event()
STDIN_CLOSED = threading.Event()

FAKE_MARK = re.compile(r"\[\[FAKE\s+(.*?)\]\]", re.S)
KV_START = re.compile(r"(?:^|\s)([A-Za-z_][A-Za-z0-9_]*)=")
# Chỉ nhận thẻ mở có toSeq="<số>": khối <muop-pm-context> của server nhắc tới <muop-pm-event ...> làm ví dụ.
ENVELOPE = re.compile(r'<muop-pm-event\b([^>]*\btoSeq="\d+"[^>]*)>(.*?)</muop-pm-event>', re.S)
TAKEOVER = re.compile(r"<muop-pm-coordinator-takeover\b([^>]*)>(.*?)</muop-pm-coordinator-takeover>", re.S)
VERBS = {
    "ok", "blocked", "failed", "fail", "crash", "ratelimit", "sleep", "nomarker",
    "badreport", "files", "pm", "noack", "failfirst", "slowwake", "editplan",
    "testfail", "testok",
}


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (
        datetime.now(timezone.utc).microsecond // 1000
    )


def log(event, **fields):
    path = os.environ.get("FAKE_LOG")
    if not path:
        return
    rec = {"ts": now_iso(), "pid": os.getpid(), "event": event}
    rec.update(fields)
    try:
        with LOG_LOCK, open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except OSError:
        pass


def die(code):
    log("exit", code=code)
    os._exit(code)


def on_signal(signum, _frame):
    die(128 + signum)


def emit(obj):
    """Ghi một dòng JSON ra stdout. Pipe đã đóng (server chết) thì thoát lặng lẽ."""
    line = json.dumps(obj, ensure_ascii=False) + "\n"
    try:
        with OUT_LOCK:
            sys.stdout.write(line)
            sys.stdout.flush()
    except (BrokenPipeError, ValueError, OSError):
        die(0)


# ---------------------------------------------------------------- đánh dấu [[FAKE ...]]


def parse_directives(text):
    """Gộp mọi `[[FAKE ...]]` trong văn bản thành một dict: {verbs:set, kv:{key: value}}."""
    verbs, kv = set(), {}
    for m in FAKE_MARK.finditer(text or ""):
        body = m.group(1).strip()
        marks = list(KV_START.finditer(body))
        head = body[: marks[0].start()] if marks else body
        for word in head.split():
            if word in VERBS:
                verbs.add(word)
        for i, mk in enumerate(marks):
            end = marks[i + 1].start() if i + 1 < len(marks) else len(body)
            key, value = mk.group(1), body[mk.end():end].strip()
            kv[key] = value
            if key in VERBS:
                verbs.add(key)
    return {"verbs": verbs, "kv": kv}


# ---------------------------------------------------------------- phiên và transcript


class Session:
    def __init__(self, args):
        self.args = args
        self.model = args.get("model") or "fake-model"
        self.cwd = os.getcwd()
        self.sid = args.get("resume") or args.get("session-id") or str(uuid.uuid4())
        self.sent_init = False
        self.turns = 0
        self.last_uuid = None
        self.msg_seq = 0
        self.state_dir = os.environ.get("FAKE_STATE_DIR") or os.path.join(
            os.path.expanduser("~"), ".fake_claude"
        )

    # trạng thái bền theo session (PM / noack) để sống qua --resume
    def _state_path(self):
        return os.path.join(self.state_dir, self.sid + ".json")

    def load_state(self):
        try:
            with open(self._state_path(), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def save_state(self, state):
        try:
            os.makedirs(self.state_dir, exist_ok=True)
            with open(self._state_path(), "w", encoding="utf-8") as f:
                json.dump(state, f)
        except OSError:
            pass

    def transcript_path(self):
        enc = re.sub(r"[^A-Za-z0-9]", "-", self.cwd)
        return os.path.join(os.path.expanduser("~"), ".claude", "projects", enc, self.sid + ".jsonl")

    def write_record(self, kind, message, extra=None):
        if self.args.get("no-session-persistence"):
            return
        rec_uuid = str(uuid.uuid4())
        rec = {
            "parentUuid": self.last_uuid,
            "isSidechain": False,
            "userType": "external",
            "cwd": self.cwd,
            "sessionId": self.sid,
            "version": "0.0.0-fake",
            "type": kind,
            "message": message,
            "uuid": rec_uuid,
            "timestamp": now_iso(),
        }
        if extra:
            rec.update(extra)
        path = self.transcript_path()
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        except OSError as e:
            log("transcript_error", error=str(e))
        self.last_uuid = rec_uuid

    def init_event(self):
        if self.sent_init:
            return
        self.sent_init = True
        emit({
            "type": "system", "subtype": "init", "session_id": self.sid, "cwd": self.cwd,
            "model": self.model, "tools": [], "mcp_servers": [], "permissionMode": "default",
            "apiKeySource": "none", "uuid": str(uuid.uuid4()),
        })


# ---------------------------------------------------------------- nội dung trả lời


def user_text(message):
    content = (message or {}).get("content")
    if isinstance(content, str):
        return content
    parts = []
    for block in content or []:
        if isinstance(block, dict) and block.get("type") == "text":
            parts.append(block.get("text", ""))
    return "\n".join(parts)


def image_block_count(message):
    content = (message or {}).get("content")
    if not isinstance(content, list):
        return 0
    return sum(1 for b in content if isinstance(b, dict) and b.get("type") == "image")


def safe_write_files(cwd, names):
    written = []
    root = os.path.realpath(cwd)
    for raw in names:
        name = raw.strip()
        if not name or os.path.isabs(name):
            continue
        target = os.path.realpath(os.path.join(root, name))
        if target != root and not target.startswith(root + os.sep):
            continue
        try:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "w", encoding="utf-8") as f:
                f.write("fake file written by fake_claude\n")
            written.append(name)
        except OSError as e:
            log("write_file_error", file=name, error=str(e))
    return written


def split_items(raw, default):
    items = [s.strip() for s in (raw or "").split("|") if s.strip()]
    return items or list(default)


def build_report(status, summary, files, issues, checks=None, recommendations=None):
    report = {
        "status": status,
        "summary": summary,
        "filesChanged": files,
        "checks": checks if checks is not None else ["fake"],
        "issues": issues,
    }
    if recommendations:
        report["recommendations"] = recommendations
    return report


def wrap_report(text, report):
    return f"{text}\n<muop-report>{json.dumps(report, ensure_ascii=False)}</muop-report>"


def pm_ack(session, to_seq):
    base = os.environ.get("MUOP_API_BASE") or "http://127.0.0.1:%s" % os.environ.get("PORT", "")
    url = f"{base}/api/delegation/events?parentId={session.sid}&afterSeq={to_seq}&timeoutSecs=1"
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            return resp.status
    except Exception as e:  # noqa: BLE001 - ghi nhận mọi lỗi mạng, không làm hỏng lượt
        log("pm_ack_error", error=str(e), url=url)
        return -1


def pm_edit_plan(session, events):
    """Như model gọi `pm_edit_plan`: với sự kiện plan_revision_requested thì POST body trong plan_edit.json."""
    revision = next((e for e in events if e.get("kind") == "plan_revision_requested"), None)
    path = os.path.join(session.state_dir, "plan_edit.json")
    if not revision or not os.path.exists(path):
        return None
    base = os.environ.get("MUOP_API_BASE") or "http://127.0.0.1:%s" % os.environ.get("PORT", "")
    out = {"requestedNotes": (revision.get("payload") or {}).get("notes"),
           "generalNote": (revision.get("payload") or {}).get("generalNote"),
           "revisionAtRequest": (revision.get("payload") or {}).get("revision")}
    try:
        with open(path, encoding="utf-8") as f:
            body = json.load(f)
        body.setdefault("planId", revision.get("planId") or (revision.get("payload") or {}).get("planId"))
        req = urllib.request.Request(f"{base}/api/delegation/plan/edit", data=json.dumps(body).encode("utf-8"),
                                     headers={"Content-Type": "application/json"}, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                out["status"], data = resp.status, json.loads(resp.read() or b"{}")
        except urllib.error.HTTPError as e:
            out["status"], data = e.code, json.loads(e.read() or b"{}")
        out["ok"], out["revision"], out["error"] = data.get("ok"), data.get("revision"), data.get("error")
        os.replace(path, path + ".done")
    except Exception as e:  # noqa: BLE001 - ghi nhận mọi lỗi, không làm hỏng lượt
        out["exception"] = str(e)
        log("pm_edit_error", error=str(e))
    return out


def handle_pm_envelope(session, text, noack):
    """Ghi phong bì vào $PM_INBOX rồi ack như model thật. Trả (số phong bì, toSeq cuối)."""
    count, last_to = 0, None
    state = session.load_state()
    for m in ENVELOPE.finditer(text):
        attrs = dict(re.findall(r'(\w+)="([^"]*)"', m.group(1)))
        events = json.loads(m.group(2))
        to_seq = int(attrs.get("toSeq", "0") or 0)
        rec = {
            "ts": now_iso(), "conversationId": session.sid, "fromSeq": int(attrs.get("fromSeq", "0") or 0),
            "toSeq": to_seq, "kinds": [e["kind"] for e in events],
            "seqs": [e["seq"] for e in events], "acked": False,
        }
        if state.get("edit_plan"):
            edit = pm_edit_plan(session, events)
            if edit is not None:
                rec["edit"] = edit
        if not noack and to_seq:
            rec["acked"] = pm_ack(session, to_seq) == 200
        inbox = os.environ.get("PM_INBOX")
        if inbox:
            try:
                with open(inbox, "a", encoding="utf-8") as f:
                    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            except OSError:
                pass
        count += 1
        last_to = to_seq
    return count, last_to


def handle_pm_takeover(session, open_attrs, body):
    """Điều phối viên mới: đọc khối chuyển giao rồi gọi pm_next_event đúng parentConversationId. Ghi $PM_INBOX."""
    attrs = dict(re.findall(r'(\w+)="([^"]*)"', open_attrs))
    parent = (re.search(r"`parentConversationId` = `([^`]+)`", body) or [None, ""])[1]
    after_m = re.search(r"afterSeq=(\d+)", body)
    after = int(after_m.group(1)) if after_m else 0
    rec = {
        "ts": now_iso(), "takeover": True, "conversationId": session.sid, "model": session.model,
        "parent": parent, "planId": attrs.get("planId", ""), "from": attrs.get("from", ""),
        "to": attrs.get("to", ""), "afterSeq": after,
        "taskIds": re.findall(r"^- `([^`]+)` · ", body, re.M),
        "unackedListed": [int(n) for n in re.findall(r"^- #(\d+) .*\(CHƯA ack\)", body, re.M)],
        "kinds": [], "seqs": [], "status": None,
    }
    base = os.environ.get("MUOP_API_BASE") or "http://127.0.0.1:%s" % os.environ.get("PORT", "")
    url = f"{base}/api/delegation/events?parentId={parent}&afterSeq={after}&timeoutSecs=1"
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            rec["status"] = resp.status
            data = json.loads(resp.read() or b"{}")
        rec["kinds"] = [e.get("kind") for e in data.get("events", [])]
        rec["seqs"] = [e.get("seq") for e in data.get("events", [])]
        rec["nextSeq"] = data.get("nextSeq")
        # Như model thật: xử lý xong thì gọi pm_next_event lần nữa với afterSeq = nextSeq để ack các sự kiện vừa nhận
        if data.get("nextSeq"):
            ack_url = f"{base}/api/delegation/events?parentId={parent}&afterSeq={data['nextSeq']}&timeoutSecs=1"
            with urllib.request.urlopen(ack_url, timeout=10) as resp:
                rec["ackStatus"] = resp.status
    except Exception as e:  # noqa: BLE001 - ghi nhận mọi lỗi mạng
        rec["error"] = str(e)
        log("pm_takeover_error", error=str(e), url=url)
    inbox = os.environ.get("PM_INBOX")
    if inbox:
        try:
            with open(inbox, "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        except OSError:
            pass
    return rec


# ---------------------------------------------------------------- một lượt


def interruptible_sleep(seconds):
    """Ngủ `seconds` giây, thoát sớm khi bị interrupt. Trả True nếu bị ngắt."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if INTERRUPT.is_set():
            return True
        time.sleep(0.05)
    return INTERRUPT.is_set()


def stream_text(text):
    emit({"type": "stream_event", "event": {"type": "message_start", "message": {"role": "assistant"}}})
    emit({"type": "stream_event", "event": {
        "type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}})
    half = max(1, len(text) // 2)
    for chunk in (text[:half], text[half:]):
        if chunk:
            emit({"type": "stream_event", "event": {
                "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": chunk}}})
    emit({"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}})


def finish_ok(session, text, started):
    """Ghi transcript TRƯỚC, rồi mới phát assistant + result (server chết giữa chừng vẫn còn transcript)."""
    session.msg_seq += 1
    msg = {
        "id": f"msg_fake_{session.sid[:8]}_{session.msg_seq}", "type": "message", "role": "assistant",
        "model": session.model, "content": [{"type": "text", "text": text}], "stop_reason": "end_turn",
        "stop_sequence": None,
        "usage": {"input_tokens": 10, "output_tokens": max(1, len(text) // 4),
                  "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0},
    }
    session.write_record("assistant", msg, {"requestId": "req_fake"})
    emit({"type": "assistant", "message": msg, "session_id": session.sid, "parent_tool_use_id": None})
    emit({
        "type": "result", "subtype": "success", "is_error": False, "result": text,
        "session_id": session.sid, "num_turns": 1, "duration_ms": int((time.monotonic() - started) * 1000),
        "total_cost_usd": 0, "usage": msg["usage"],
    })


def finish_error(session, text, started, extra=None):
    res = {
        "type": "result", "subtype": "error_during_execution", "is_error": True, "result": text,
        "session_id": session.sid, "num_turns": 1, "duration_ms": int((time.monotonic() - started) * 1000),
        "total_cost_usd": 0,
    }
    if extra:
        res.update(extra)
    emit(res)


def run_turn(session, message):
    started = time.monotonic()
    INTERRUPT.clear()
    session.turns += 1
    text = user_text(message)
    # Dữ liệu trong phong bì có thể trích nguyên prompt worker, không chạy lại đánh dấu đó.
    envelope = ENVELOPE.search(text) is not None
    takeover = TAKEOVER.search(text)
    d = parse_directives("" if envelope or takeover else text)
    verbs, kv = d["verbs"], d["kv"]
    state = session.load_state()
    if "pm" in verbs:
        state["pm"] = True
        state["noack"] = bool({"noack", "failfirst"} & verbs)
        state["pm_ratelimit"] = "ratelimit" in verbs
        state["edit_plan"] = "editplan" in verbs
        try:
            state["slow_wake"] = float(kv.get("slowwake") or 0)
        except ValueError:
            state["slow_wake"] = 0.0
        verbs.discard("ratelimit")
        session.save_state(state)
    if envelope and state.get("pm_ratelimit"):
        handle_pm_envelope(session, text, noack=True)
        verbs.add("ratelimit")
    log("turn", sid=session.sid, model=session.model, turn=session.turns, cwd=session.cwd,
        prompt=text[:400], prompt_full=text, image_blocks=image_block_count(message),
        verbs=sorted(verbs), kv=kv, envelope=envelope, takeover=bool(takeover))

    session.init_event()
    session.write_record("user", {"role": "user", "content": text})

    if "crash" in verbs:
        try:
            code = int(kv.get("crash") or kv.get("code") or 1)
        except ValueError:
            code = 1
        stream_text("sắp chết")
        log("crash", code=code)
        die(code)

    if "sleep" in verbs:
        try:
            secs = float(kv.get("sleep") or 0)
        except ValueError:
            secs = 0.0
        stream_text("đang giữ lượt")
        if interruptible_sleep(secs):
            finish_error(session, "Request interrupted by user", started)
            log("turn_end", outcome="interrupted")
            return

    if kv.get("barrier") == "2":
        path = os.path.join(session.state_dir, "barrier")
        os.makedirs(path, exist_ok=True)
        with open(os.path.join(path, session.sid), "w"):
            pass
        while len(os.listdir(path)) < 2:
            if time.monotonic() - started > 10 or interruptible_sleep(0.01):
                finish_error(session, "Không đủ hai worker", started)
                return

    if "ratelimit" in verbs:
        reset = int(time.time()) + 3600
        info = {"status": "rejected", "resetsAt": reset, "rateLimitType": "five_hour",
                "unifiedWindows": {"five_hour": {"status": "rejected", "utilization": 1.0, "resetsAt": reset}}}
        emit({"type": "rate_limit_event", "rate_limit_info": info, "session_id": session.sid})
        msg_text = "You've hit your limit · resets 11:59pm (fake)"
        emit({
            "type": "assistant", "session_id": session.sid, "error": "rate_limit",
            "is_api_error_message": True, "api_error_status": 429, "api_error": "usage_limit_reached",
            "message": {"id": "msg_fake_ratelimit", "type": "message", "role": "assistant", "model": "<synthetic>",
                        "content": [{"type": "text", "text": msg_text}], "stop_reason": "stop_sequence",
                        "usage": {"input_tokens": 0, "output_tokens": 0}},
        })
        finish_error(session, msg_text, started, {"api_error_status": 429})
        log("turn_end", sid=session.sid, outcome="ratelimit", status=429, envelope=envelope)
        return

    if "fail" in verbs:
        finish_error(session, "FAKE simulated failure", started)
        log("turn_end", outcome="fail")
        return

    files = safe_write_files(session.cwd, kv["files"].split(",")) if kv.get("files") else []

    if takeover:
        rec = handle_pm_takeover(session, takeover.group(1), takeover.group(2))
        reply = f"PM-TAKEOVER parent={rec['parent']} seqs={rec['seqs']}"
        stream_text(reply)
        finish_ok(session, reply, started)
        log("turn_end", outcome="pm_takeover", parent=rec["parent"], seqs=rec["seqs"])
        return

    if envelope:
        noack = bool(state.get("noack")) or "noack" in verbs
        count, last_to = handle_pm_envelope(session, text, noack)
        reply = f"PM-{'SEEN' if noack else 'ACK'} envelopes={count} toSeq={last_to}"
        stream_text(reply)
        slow = float(state.get("slow_wake") or 0)
        if slow > 0 and interruptible_sleep(slow):
            finish_error(session, "Request interrupted by user", started)
            log("turn_end", outcome="interrupted", envelope=True)
            return
        finish_ok(session, reply, started)
        log("turn_end", outcome="pm_envelope", envelopes=count, toSeq=last_to, noack=noack)
        return

    wants_report = bool(verbs & {"ok", "blocked", "failed", "badreport", "testfail", "testok"}) or (
        "muop-report" in text and "nomarker" not in verbs)
    if "pm" in verbs:
        reply = "PM-READY"
        wants_report = False
    else:
        reply = "FAKE-REPLY"
    if "nomarker" in verbs:
        wants_report = False
    outcome = "text"
    if wants_report:
        if "badreport" in verbs:
            reply = f'{reply}\n<muop-report>{{"status": "done", "summary": </muop-report>'
            outcome = "badreport"
        elif "blocked" in verbs:
            why = kv.get("reason") or "fake blocked"
            reply = wrap_report(f"{reply} blocked", build_report("blocked", why, files, [why]))
            outcome = "blocked"
        elif "testfail" in verbs:
            issues = split_items(kv.get("issue") or kv.get("issues"), ["fake test failed"])
            recs = split_items(kv.get("recommend") or kv.get("recommendations"), ["fake recommend fix"])
            checks = split_items(kv.get("checks"), ["fake test: failed"])
            summary = kv.get("summary") or issues[0]
            reply = wrap_report(
                f"{reply} testfail",
                build_report("failed", summary, files, issues, checks=checks, recommendations=recs),
            )
            outcome = "testfail"
        elif "testok" in verbs:
            checks = split_items(kv.get("checks"), ["fake test: passed"])
            summary = kv.get("summary") or "fake test ok"
            reply = wrap_report(
                f"{reply} testok",
                build_report("done", summary, files, [], checks=checks),
            )
            outcome = "testok"
        elif "failed" in verbs:
            reply = wrap_report(f"{reply} failed", build_report("failed", "fake failed", files, ["fake failed"]))
            outcome = "failed"
        else:
            reply = wrap_report(f"{reply} ok", build_report("done", "fake ok", files, []))
            outcome = "ok"
    stream_text(reply)
    finish_ok(session, reply, started)
    log("turn_end", outcome=outcome, files=files)
    if {"pm", "failfirst"} <= verbs:
        log("failfirst", sid=session.sid)
        die(7)


# ---------------------------------------------------------------- control_request


def answer_control(session, obj):
    rid = obj.get("request_id", "")
    sub = (obj.get("request") or {}).get("subtype", "")
    if sub == "interrupt":
        INTERRUPT.set()
    payload = {}
    if sub == "initialize":
        payload = {
            "models": [{"value": "fake", "resolvedModel": "claude-fake-haiku", "displayName": "Fake"}],
            "account": {"email": "fake@example.invalid", "subscriptionType": "fake"},
            "commands": [], "output_style": "default",
        }
    elif sub == "get_usage":
        payload = {"rate_limits": {"five_hour": {"utilization": 1, "resets_at": None},
                                   "seven_day": {"utilization": 1, "resets_at": None}}}
    log("control", subtype=sub)
    emit({"type": "control_response", "response": {"subtype": "success", "request_id": rid, "response": payload}})


# ---------------------------------------------------------------- điểm vào


def parse_args(argv):
    out, i = {}, 0
    flags_with_value = {"--model", "--resume", "--session-id", "--effort", "--append-system-prompt",
                        "--permission-prompt-tool", "--permission-mode", "--input-format",
                        "--output-format", "--add-dir"}
    while i < len(argv):
        a = argv[i]
        if a in flags_with_value and i + 1 < len(argv):
            out[a[2:]] = argv[i + 1]
            i += 2
        elif a.startswith("--"):
            out[a[2:]] = True
            i += 1
        else:
            i += 1
    return out


def one_shot(argv):
    """Các lệnh không phải phiên chat: auth status, --version, --help. Trả mã thoát hoặc None."""
    if argv[:2] == ["auth", "status"]:
        print(json.dumps({"loggedIn": True, "authMethod": "fake", "email": "fake@example.invalid",
                          "subscriptionType": "max"}))
        return 0
    if argv[:1] == ["auth"]:
        sys.stderr.write("fake claude: auth không hỗ trợ trong chế độ cô lập\n")
        return 1
    if "--version" in argv or "-v" in argv:
        print("0.0.0-fake (Claude Code)")
        return 0
    if "--help" in argv or "-h" in argv:
        print("Usage: claude [options] [prompt]\n  --model <model>   Model (fake)\n  --resume <id>     Resume (fake)")
        return 0
    return None


def main():
    argv = sys.argv[1:]
    code = one_shot(argv)
    if code is not None:
        return code
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    args = parse_args(argv)
    session = Session(args)
    log("start", argv=argv, sid=session.sid, cwd=session.cwd)

    inbox = queue.Queue()

    def reader():
        for raw in sys.stdin:
            raw = raw.strip()
            if not raw:
                continue
            try:
                obj = json.loads(raw)
            except ValueError:
                continue
            kind = obj.get("type")
            if kind == "control_request":
                answer_control(session, obj)
            elif kind == "user":
                inbox.put(obj)
            # control_response từ server (đáp án quyền...): bỏ qua
        STDIN_CLOSED.set()
        inbox.put(None)

    threading.Thread(target=reader, daemon=True).start()

    while True:
        obj = inbox.get()
        if obj is None:
            break
        run_turn(session, obj.get("message") or {})
    log("stdin_closed")
    die(0)


if __name__ == "__main__":
    sys.exit(main())
