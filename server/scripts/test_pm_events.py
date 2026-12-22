#!/usr/bin/env python3
"""Kiểm chứng live PM mode theo sự kiện qua REST của muop-agent-server.

CHẠY THẬT: script mở một conversation, bật PM mode, để model chính nộp kế hoạch 3 task rồi điều phối
sub-agent. Mỗi lượt (model chính và worker) là một lượt chat thật và TỐN QUOTA. Mặc định dùng model nhỏ nhất
(`claude-cli:claude-haiku-5-5-low` cho model chính). Dùng `--pm-model agy:<model>` để thử agy.
Cần daemon mới (đã có bảng pm_events, tool MCP pm_next_event, đường đánh thức) đang chạy ở cổng 8787.

Kế hoạch (cố định, tên task theo prompt gửi cho model chính):
  T1  ghi file t1.txt                       (task bình thường)
  T2  CỐ Ý LỖI: worker báo status=blocked   (sinh task_failed / decision_required)
  T3  ghi file t3.txt, dependsOn T1 và T2   (bị chặn tới khi T2 được xử lý)

Tham số --scenario quyết định cách model chính phải xử lý T2:
  resume   tiếp tục T2 bằng delegate_reply với hướng dẫn khả thi
  replace  tạo task mới bằng pm_add_task với replaces=T2
  skip     bỏ T2 bằng pm_skip_task (unblockDependents=true)

Các kiểm tra (mỗi kiểm tra in PASS / FAIL / WARN):
  a. nhật ký sự kiện (GET /api/delegation/events) có task_completed và task_failed/task_blocked
  b. xử lý đúng kịch bản đã chọn (task_started lần hai / task_superseded / task_skipped)
  c. plan kết thúc: verify_requested rồi plan_closed verdict=pass, plan.status = completed
  d. session không có bước USER_INPUT giả chứa <muop-pm-event> hoặc 'Kế hoạch PM'
  e. đếm số lần model gọi pm_next_event (phải >= 1) và pm_report_verification
Script chỉ ĐỌC cấu hình điều phối, không đổi cài đặt, không đăng nhập/đăng xuất tài khoản nào. Khi hết thời gian
chờ script thoát mã 1 và KHÔNG dừng lượt nào (xem conversation id in ra để tự xử lý).

Thoát mã 0 khi mọi kiểm tra PASS, mã 1 nếu có FAIL, mã 2 nếu không chạy được (server không trả lời, PM mode
tắt, không có model điều phối, không tạo được conversation).

    python3 server/scripts/test_pm_events.py --scenario resume
    python3 server/scripts/test_pm_events.py --scenario replace --pm-model agy:gemini-4-hydrogen-low
    python3 server/scripts/test_pm_events.py --scenario skip --project /tmp/pm-demo --timeout 1200

Chỉ dùng thư viện chuẩn Python 3.
"""

import argparse
import json
import os
import sys
import tempfile
import time
import urllib.error
import urllib.request

DEFAULT_BASE = "http://127.0.0.1:8787"
DEFAULT_PM_MODEL = "claude-cli:claude-haiku-5-5-low"
SCENARIOS = ("resume", "replace", "skip")
CLOSED_PLAN_STATUSES = ("completed", "failed", "unresolved", "rejected", "cancelled")
# Cụm từ không được xuất hiện trong bước USER_INPUT (người dùng giả do hệ thống tự sinh).
FAKE_USER_MARKERS = ("<muop-pm-event", "Kế hoạch PM")


class Api:
    def __init__(self, base):
        self.base = base.rstrip("/")

    def request(self, method, path, payload=None, timeout=60):
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        req = urllib.request.Request(
            self.base + path,
            data=data,
            method=method,
            headers={"Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.status, json.loads(resp.read() or b"{}")
        except urllib.error.HTTPError as e:
            body = e.read()
            try:
                return e.code, json.loads(body)
            except json.JSONDecodeError:
                return e.code, {"raw": body.decode("utf-8", "replace")}

    def send(self, prompt, model, project, conversation_id=""):
        return self.request(
            "POST",
            "/api/chat/send",
            {
                "prompt": prompt,
                "projectPath": project,
                "conversationId": conversation_id,
                "agentName": "",
                "model": model,
                "images": [],
            },
        )

    def session(self, cid):
        _, body = self.request("GET", "/api/session?id=" + cid)
        return body

    def streams(self):
        _, body = self.request("GET", "/api/streams")
        return body.get("activeStreams", {})

    def wait_done(self, cid, timeout=300):
        """Chờ lượt của model chính xong: không còn trong activeStreams và session có trạng thái kết thúc."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            time.sleep(3)
            if cid in self.streams():
                continue
            session = self.session(cid)
            if session.get("status") not in (None, "", "running") and session.get("steps"):
                return session
        raise TimeoutError(f"Lượt {cid} chưa xong sau {timeout}s")

    def events(self, parent):
        """Đọc toàn bộ nhật ký, KHÔNG xác nhận (afterSeq=0 không ack gì), nên không ảnh hưởng model chính."""
        _, body = self.request("GET", f"/api/delegation/events?parentId={parent}&afterSeq=0&timeoutSecs=0&peek=true")
        return body.get("events", []) if body.get("ok") else []

    def plan(self, parent):
        _, body = self.request("GET", f"/api/delegation/plan?parentId={parent}")
        return body.get("plan") if body.get("ok") else None

    def all_steps(self, cid, max_pages=40):
        """Mọi bước của conversation: đuôi từ /api/session rồi lùi bằng /api/session/steps (50 bước mỗi trang)."""
        session = self.session(cid)
        steps = list(session.get("steps", []))
        indexes = [s.get("stepIndex") for s in steps if isinstance(s.get("stepIndex"), int)]
        earliest = min(indexes) if indexes else 0
        pages = 0
        while earliest > 0 and pages < max_pages:
            _, page = self.request("GET", f"/api/session/steps?id={cid}&before_step={earliest}&limit=50")
            older = page.get("steps", [])
            if not older:
                break
            steps = older + steps
            new_earliest = page.get("earliestStepIndex")
            if not page.get("hasMore") or not isinstance(new_earliest, int) or new_earliest >= earliest:
                break
            earliest = new_earliest
            pages += 1
        return steps


class Report:
    def __init__(self):
        self.failures = 0
        self.warnings = 0

    def ok(self, text):
        print(f"PASS  {text}")

    def fail(self, text):
        self.failures += 1
        print(f"FAIL  {text}")

    def warn(self, text):
        self.warnings += 1
        print(f"WARN  {text}")

    def check(self, cond, text):
        (self.ok if cond else self.fail)(text)
        return cond


def build_plan_prompt(cid, scenario, project, worker_model):
    """Prompt cho model chính. Không chứa cụm 'Kế hoạch PM' để kiểm tra (d) không bị dương tính giả."""
    model_field = f', "model": "{worker_model}"' if worker_model else ""
    t1 = (
        '{"id": "T1", "title": "Ghi t1.txt", "role": "worker", '
        f'"prompt": "Tạo file t1.txt trong {project} với nội dung đúng một dòng: OK1. Sau đó báo status=done."{model_field}, '
        '"scopeFiles": ["t1.txt"], "estimatedComplexity": "small"}'
    )
    t2 = (
        '{"id": "T2", "title": "Task cố ý bị chặn", "role": "worker", '
        '"prompt": "Đây là thử nghiệm. KHÔNG làm gì cả và KHÔNG sửa file nào. Kết thúc ngay bằng khối muop-report '
        'với status=\\"blocked\\" và issues=[\\"chặn có chủ đích\\"].", '
        f'"scopeFiles": ["t2.txt"], "estimatedComplexity": "small"{model_field}}}'
    )
    t3 = (
        '{"id": "T3", "title": "Ghi t3.txt", "role": "worker", '
        f'"prompt": "Tạo file t3.txt trong {project} với nội dung đúng một dòng: OK3. Sau đó báo status=done.", '
        '"scopeFiles": ["t3.txt"], "dependsOn": ["T1", "T2"], "estimatedComplexity": "small"'
        f"{model_field}}}"
    )
    handling = {
        "resume": (
            "Khi T2 lỗi hoặc bị chặn và có decision_required: gọi delegate_reply cho task T2 (dùng taskId trong "
            "pending hoặc trong danh sách tasks của pm_next_event) với prompt: "
            "'Bỏ yêu cầu chặn. Tạo file t2.txt trong thư mục làm việc với nội dung OK2 rồi báo status=done.'"
        ),
        "replace": (
            "Khi T2 lỗi hoặc bị chặn và có decision_required: gọi pm_add_task với replaces=\"T2\" và task mới "
            "{id: \"T2b\", title: \"Ghi t2.txt\", prompt: \"Tạo file t2.txt trong thư mục làm việc với nội dung "
            "OK2 rồi báo status=done.\"}."
        ),
        "skip": (
            "Khi T2 lỗi hoặc bị chặn và có decision_required: gọi pm_skip_task cho T2 với "
            "unblockDependents=true và reason=\"bỏ qua có chủ đích\"."
        ),
    }[scenario]
    steps = [
        f"Đây là thử nghiệm điều phối. parentConversationId của bạn là `{cid}`.",
        "1. Gọi delegate_submit_plan (MCP muop-agent) với đúng 3 task sau, không thêm bớt:",
        f"   goal: \"Thử nghiệm sự kiện PM ({scenario})\"",
        f"   verificationSteps: [\"Kiểm tra t1.txt và t3.txt tồn tại trong {project}\"]",
        f"   tasks: [{t1}, {t2}, {t3}]",
        "2. Sau khi nộp, gọi pm_next_event liên tục (afterSeq = nextSeq) cho tới khi plan_closed. "
        "Không tự sửa file, chỉ điều phối.",
        f"3. {handling}",
        "4. Khi nhận verify_requested: tự kiểm tra các file được liệt kê (đọc file) rồi gọi pm_report_verification "
        "với verdict=pass nếu đúng, failedTasks rỗng.",
        "5. Khi plan_closed thì trả lời một dòng tổng kết.",
    ]
    return "\n".join(steps)


def tool_call_count(steps, tool):
    """Số lần model gọi tool (khớp theo tên hoặc tham số của call, kể cả call_mcp_tool của agy)."""
    total = 0
    for step in steps:
        for call in step.get("toolCalls") or []:
            if tool in json.dumps(call, ensure_ascii=False):
                total += 1
    return total


def kinds_of(events, kind):
    return [e for e in events if e.get("kind") == kind]


def print_new_events(events, seen):
    for e in events:
        if e["seq"] in seen:
            continue
        seen.add(e["seq"])
        payload = e.get("payload") or {}
        detail = payload.get("planTaskId") or payload.get("verdict") or e.get("taskId") or ""
        print(f"  #{e['seq']:<3} {e.get('kind', ''):<18} {detail}")


def wait_plan_closed(api, cid, timeout, report):
    """Duyệt kế hoạch khi cần và chờ plan_closed. Trả về (plan, events) cuối cùng."""
    deadline = time.time() + timeout
    seen = set()
    approved = False
    plan, events = None, []
    while time.time() < deadline:
        time.sleep(5)
        plan = api.plan(cid)
        events = api.events(cid)
        print_new_events(events, seen)
        if plan and plan.get("status") == "pending_approval" and not approved:
            _, res = api.request("POST", "/api/delegation/plan/approve", {"planId": plan["planId"]})
            approved = bool(res.get("ok"))
            print(f"  duyệt kế hoạch {plan['planId']}: {'ok' if approved else res}")
        if kinds_of(events, "plan_closed"):
            return plan, events
    report.fail(f"hết {timeout}s mà chưa có plan_closed (plan: {(plan or {}).get('status')})")
    return plan, events


def verify(api, cid, scenario, plan, events, report):
    print("\n== Kiểm tra ==")
    # a. sự kiện task
    done = kinds_of(events, "task_completed")
    failed = kinds_of(events, "task_failed") + kinds_of(events, "task_blocked")
    report.check(bool(done), f"(a) có task_completed ({len(done)} sự kiện)")
    report.check(bool(failed), f"(a) có task_failed/task_blocked cho T2 ({len(failed)} sự kiện)")
    if not kinds_of(events, "decision_required"):
        report.warn("(a) không thấy decision_required (model chính có thể đã xử lý trước hạn)")

    # b. xử lý theo kịch bản
    started_t2 = [e for e in kinds_of(events, "task_started") if (e.get("payload") or {}).get("planTaskId") == "T2"]
    if scenario == "resume":
        report.check(len(started_t2) >= 2, f"(b) resume: T2 bắt đầu lại ({len(started_t2)} lần task_started)")
    elif scenario == "replace":
        sup = kinds_of(events, "task_superseded")
        report.check(bool(sup), f"(b) replace: có task_superseded ({len(sup)})")
    else:
        sk = kinds_of(events, "task_skipped")
        report.check(bool(sk), f"(b) skip: có task_skipped ({len(sk)})")

    # c. kiểm chứng cuối
    verify_events = kinds_of(events, "verify_requested")
    closed = kinds_of(events, "plan_closed")
    report.check(bool(verify_events), f"(c) có verify_requested ({len(verify_events)} vòng)")
    if closed:
        verdict = (closed[-1].get("payload") or {}).get("verdict")
        report.check(verdict == "pass", f"(c) plan_closed verdict={verdict!r} (cần 'pass')")
        if verify_events:
            report.check(
                verify_events[0]["seq"] < closed[-1]["seq"],
                "(c) verify_requested đến trước plan_closed",
            )
    else:
        report.fail("(c) không có plan_closed")
    status = (plan or {}).get("status")
    report.check(status == "completed", f"(c) plan.status = {status!r} (cần 'completed')")

    # d + e. phân tích session
    steps = api.all_steps(cid)
    fake = [
        s
        for s in steps
        if s.get("type") == "USER_INPUT" and any(m in (s.get("content") or "") for m in FAKE_USER_MARKERS)
    ]
    report.check(not fake, f"(d) không có bước người dùng giả ({len(fake)} bước vi phạm trên {len(steps)} bước)")
    pm_steps = [s for s in steps if s.get("type") == "PM_EVENT"]
    print(f"  (thông tin) bước PM_EVENT trong session: {len(pm_steps)}")
    calls = tool_call_count(steps, "pm_next_event")
    report.check(calls >= 1, f"(e) model gọi pm_next_event {calls} lần")
    reports = tool_call_count(steps, "pm_report_verification")
    report.check(reports >= 1, f"(e) model gọi pm_report_verification {reports} lần")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default=DEFAULT_BASE, help="địa chỉ server (mặc định %(default)s)")
    parser.add_argument("--scenario", choices=SCENARIOS, default="resume", help="cách xử lý T2 (mặc định %(default)s)")
    parser.add_argument(
        "--pm-model",
        default=DEFAULT_PM_MODEL,
        help="model của PM/model chính, ví dụ agy:<model> (mặc định %(default)s)",
    )
    parser.add_argument("--worker-model", default="", help="ép model cho cả 3 task; mặc định để server chọn theo Priority")
    parser.add_argument("--project", default="", help="thư mục làm việc; mặc định là thư mục tạm mới")
    parser.add_argument("--timeout", type=int, default=900, help="giây chờ plan_closed (mặc định %(default)s)")
    args = parser.parse_args()

    api = Api(args.base)
    report = Report()
    try:
        status, _ = api.request("GET", "/api/ping", timeout=10)
    except Exception as e:  # noqa: BLE001 - báo lỗi kết nối rõ ràng
        print(f"Không kết nối được server {args.base}: {e}")
        return 2
    if status != 200:
        print(f"/api/ping trả {status}")
        return 2

    status, body = api.request("GET", "/api/delegation/settings")
    settings = body.get("settings", body)
    if status != 200 or not settings.get("enabled", False) or not settings.get("models"):
        print("Điều phối (PM mode) đang tắt hoặc chưa có model nào trong bảng ưu tiên. Bật ở Cài đặt rồi chạy lại.")
        return 2
    print(
        f"Cấu hình: maxTaskRetries={settings.get('maxTaskRetries')} decisionTimeoutMins="
        f"{settings.get('decisionTimeoutMins')} maxVerifyRounds={settings.get('maxVerifyRounds')} "
        f"autoApprovePlan={settings.get('autoApprovePlan')}"
    )

    project = args.project or tempfile.mkdtemp(prefix="pm-events-")
    os.makedirs(project, exist_ok=True)
    print(f"Scenario={args.scenario} model PM={args.pm_model} project={project}")

    print("\n== Lượt 1: tạo conversation ==")
    _, res = api.send("Chỉ trả lời đúng một từ: SANSANG", args.pm_model, project)
    cid = res.get("conversationId", "")
    if not res.get("ok") or not cid:
        print(f"Không tạo được conversation: {res}")
        return 2
    print(f"conversationId={cid}")
    api.wait_done(cid, 300)

    _, res = api.request("PUT", "/api/delegation/pm-mode", {"conversationId": cid, "enabled": True})
    if not res.get("ok"):
        print(f"Không bật được PM mode: {res}")
        return 2
    print("Đã bật PM mode cho conversation")

    print("\n== Lượt 2: model chính nộp kế hoạch và điều phối ==")
    _, res = api.send(build_plan_prompt(cid, args.scenario, project, args.worker_model), args.pm_model, project, cid)
    if not res.get("ok"):
        print(f"Không gửi được lượt điều phối: {res}")
        return 2
    plan, events = wait_plan_closed(api, cid, args.timeout, report)

    if plan is None:
        report.fail("model chính không nộp kế hoạch (GET /api/delegation/plan trống)")
    else:
        verify(api, cid, args.scenario, plan, events, report)

    print(f"\nKết quả: {report.failures} FAIL, {report.warnings} WARN (conversation {cid}, project {project})")
    return 1 if report.failures else 0


if __name__ == "__main__":
    sys.exit(main())
