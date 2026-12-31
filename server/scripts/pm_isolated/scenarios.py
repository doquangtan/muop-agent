#!/usr/bin/env python3
"""Bộ kịch bản LIVE cho PM mode, chạy trên server cô lập + CLI claude giả (xem README.md).

Mỗi kịch bản là một hàm `s_<chữ cái>(ctx)`: dựng server sạch riêng qua `ctx.server(...)`, đóng vai PM bằng REST,
in PASS/FAIL từng kiểm tra. Không chạy trực tiếp: dùng `run_all.py`. Chỉ dùng thư viện chuẩn Python 3.

Nhóm 1 (a-c) luồng thường, nhóm 2 (d-j) lỗi do model quyết, nhóm 3 (k-q) NGƯNG NGANG (kill -9, SIGTERM, restart),
nhóm 4 (r-z) ngưng ngang khác (crash worker, dừng/hủy/xóa, đường đánh thức, idle polling),
nhóm 5 (aa-ah) khóa chat khi plan chạy, đổi điều phối viên (`delegation/lock.rs`, `delegation/coordinator.rs`),
quota 5h còn lại tối thiểu và `delegate_quota` (`delegation/quota_guard.rs`), vòng tester báo lỗi rồi test lại (`ag`), sửa kế hoạch chờ duyệt (`ah`).

Quy ước kiểm tra: `ctx.check` (PASS/FAIL), `ctx.known(...)` (KNOWN_BUG khi một lỗi THẬT của server đã được xác
nhận bằng chạy thật: kịch bản được giữ nguyên, lỗi ghi rõ ở mô tả), `ctx.info` ghi kết quả quan sát thật.
"""

import calendar
import json
import os
import re
import sqlite3
import time
from collections import Counter
from contextlib import closing
from datetime import datetime

import harness
from harness import HarnessError, IsolatedServer

WORKER = "claude-cli:fake-worker"
WORKER2 = "claude-cli:fake-worker2"


class Abort(Exception):
    """Dừng kịch bản hiện tại sau một kiểm tra bắt buộc đã FAIL (các kiểm tra sau không còn ý nghĩa)."""


class SetupError(Exception):
    """Không dựng được server thử (build/khởi động lỗi): run_all thoát mã 2."""


# ---------------------------------------------------------------- khung kiểm tra


class Ctx:
    def __init__(self, letter):
        self.letter = letter
        self.results = []  # {name, status, detail}
        self.servers = []
        self.notes = []

    # --- ghi kết quả
    def _add(self, status, name, detail=""):
        self.results.append({"name": name, "status": status, "detail": str(detail)})
        tail = f" -- {detail}" if detail not in ("", None) else ""
        if status == "PASS" and len(tail) > 450:
            tail = ""
        print(f"  [{status}] {name}{tail}", flush=True)

    def check(self, name, cond, detail=""):
        self._add("PASS" if cond else "FAIL", name, detail)
        return bool(cond)

    def known(self, name, cond, bug):
        """Lỗi THẬT của PM mode đã tái hiện: cond đúng thì PASS (lỗi đã được sửa), sai thì KNOWN_BUG."""
        if cond:
            self._add("PASS", name)
        else:
            self._add("KNOWN_BUG", name, bug)
        return bool(cond)

    def info(self, name, value):
        self.notes.append({"name": name, "value": str(value)})
        print(f"  [INFO] {name}: {value}", flush=True)

    def need(self, name, cond, detail=""):
        if not self.check(name, cond, detail):
            raise Abort(name)

    def until(self, fn, timeout, what, fatal=True, interval=0.25):
        """Chờ fn() trả giá trị khác rỗng. Hết giờ: ghi FAIL (và Abort nếu fatal)."""
        deadline = time.monotonic() + timeout
        last_err = None
        while time.monotonic() < deadline:
            try:
                val = fn()
            except OSError as e:  # REST có thể tạm lỗi ngay sau restart
                last_err, val = e, None
            if val:
                return val
            time.sleep(interval)
        self.check(f"chờ: {what}", False, f"hết {timeout}s" + (f" ({last_err})" if last_err else ""))
        if fatal:
            raise Abort(what)
        return None

    # --- server
    def server(self, pm_env=None, bootstrap=True, noack=False, pm_flag="", **delegation):
        try:
            srv = IsolatedServer(pm_env=pm_env, name=f"pmtest-{self.letter}")
            self.servers.append(srv)
            srv.start()
            if bootstrap:
                srv.setup()
                srv.configure_delegation(**delegation)
                srv.create_pm_conversation(noack=noack, pm_flag=pm_flag)
        except (OSError, HarnessError) as e:
            raise SetupError(str(e)) from e
        return srv

    def finish(self):
        roots = [s.root for s in self.servers]
        for s in self.servers:
            try:
                s.cleanup()
            except Exception as e:  # noqa: BLE001
                self.check("cleanup", False, e)
        if roots and not os.environ.get("MUOP_TEST_KEEP_ROOT"):
            left = {r: harness.procs_of_root(r) for r in roots if harness.procs_of_root(r)}
            gone = all(not os.path.exists(r) for r in roots)
            self.check("dọn sạch: không tiến trình sót, đã xóa thư mục tạm", not left and gone,
                       f"sót={left} thư_mục_còn={[r for r in roots if os.path.exists(r)]}")

    def verdict(self):
        st = [r["status"] for r in self.results]
        if "FAIL" in st:
            return "FAIL"
        if "KNOWN_BUG" in st:
            return "KNOWN_BUG"
        if "KNOWN_GAP" in st:
            return "KNOWN_GAP"
        return "PASS"


# ---------------------------------------------------------------- helper REST / log


def fk(*marks):
    """fk('ok', 'sleep=2') -> '[[FAKE ok]] [[FAKE sleep=2]]'."""
    return " ".join(f"[[FAKE {m}]]" for m in marks)


def T(srv, tid, prompt, deps=(), **extra):
    return srv.task(tid, prompt, depends_on=deps, **extra)


def parse_ts(text):
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)?", text or "")
    if not m:
        return 0.0
    base = calendar.timegm(datetime.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S").timetuple())
    frac = float("0." + m.group(2)) if m.group(2) else 0.0
    tz = m.group(3) or "Z"
    off = 0 if tz == "Z" else (1 if tz[0] == "+" else -1) * (int(tz[1:3]) * 3600 + int(tz[4:6]) * 60)
    return base + frac - off


def plan_of(srv, plan_id):
    return srv.get(f"/api/delegation/plan?planId={plan_id}")[1].get("plan") or {}


def ptask(plan, tid):
    for t in plan.get("tasks", []):
        if t["id"] == tid:
            return t
    return {}


def pstatus(srv, plan_id, tid):
    return ptask(plan_of(srv, plan_id), tid).get("status")


def evs(srv, kind=None, task=None):
    out = []
    for e in srv.events():
        if kind is not None and e["kind"] != kind:
            continue
        if task is not None and (e.get("payload") or {}).get("planTaskId") != task:
            continue
        out.append(e)
    return out


def n_ev(srv, kind, task=None):
    return len(evs(srv, kind, task))


def kinds_counter(srv):
    return Counter(e["kind"] for e in srv.events())


def pm_report(srv, plan_id, verdict, notes="ok", failed=()):
    return srv.post("/api/delegation/plan/verify-report",
                    {"planId": plan_id, "verdict": verdict, "notes": notes, "failedTasks": list(failed)})


def reply(srv, task_id, prompt):
    return srv.post("/api/delegation/reply", {"taskId": task_id, "prompt": prompt})


def skip(srv, plan_id, tid, unblock, reason="bỏ qua"):
    return srv.post("/api/delegation/task/skip", {"planId": plan_id, "planTaskId": tid, "reason": reason,
                                                  "unblockDependents": unblock})


def add_task(srv, plan_id, task, replaces=None):
    body = {"planId": plan_id, "task": task}
    if replaces:
        body["replaces"] = replaces
    return srv.post("/api/delegation/plan/add-task", body)


def poll_events(srv, after, timeout_secs=1):
    return srv.get(f"/api/delegation/events?parentId={srv.pm_conversation}&afterSeq={after}"
                   f"&timeoutSecs={timeout_secs}", timeout=30)[1]


def new_plan(srv, tasks, approve=True, **kw):
    plan = srv.submit_plan(tasks, **kw)
    if approve:
        srv.approve(plan["planId"])
    return plan["planId"]


def fake_intervals(srv):
    """Các lượt của fake_claude: [{pid, sid, start, end}] (end=None nếu chưa kết thúc)."""
    cur, out = {}, []
    for r in srv.fake_log_records():
        ev, pid = r.get("event"), r.get("pid")
        if ev == "turn":
            cur[pid] = {"pid": pid, "sid": r.get("sid"), "start": parse_ts(r["ts"]), "end": None,
                        "envelope": r.get("envelope", False), "verbs": r.get("verbs", [])}
            out.append(cur[pid])
        elif ev in ("turn_end", "crash", "exit") and pid in cur and cur[pid]["end"] is None:
            cur[pid]["end"] = parse_ts(r["ts"])
    return out


def worker_intervals(srv, sids):
    return [i for i in fake_intervals(srv) if i["sid"] in sids]


def max_overlap(intervals):
    points = []
    for i in intervals:
        points.append((i["start"], 1))
        points.append((i["end"] if i["end"] is not None else i["start"] + 3600, -1))
    cur = best = 0
    for _, d in sorted(points, key=lambda p: (p[0], p[1])):
        cur += d
        best = max(best, cur)
    return best


def fake_pids(srv):
    return sorted({r["pid"] for r in srv.fake_log_records() if r.get("event") == "start"})


def alive_fake_pids(srv):
    return [p for p in fake_pids(srv) if harness.alive(p)]


def db_path(srv):
    for dirpath, _dirs, files in os.walk(srv.home):
        if "muop-agent.db" in files:
            return os.path.join(dirpath, "muop-agent.db")
    return None


def db_events(srv):
    """Đọc thẳng pm_events trong DB thử (mode=ro) để đối chiếu với REST."""
    path = db_path(srv)
    if not path:
        return []
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
    try:
        return [{"seq": r[0], "kind": r[1], "taskId": r[2], "payload": json.loads(r[3] or "{}")}
                for r in con.execute("SELECT seq, kind, task_id, payload_json FROM pm_events ORDER BY seq")]
    finally:
        con.close()


def snapshot(srv, plan_id):
    """Ảnh chụp ổn định của kế hoạch + nhật ký sự kiện (bỏ trường thời gian)."""
    plan = plan_of(srv, plan_id)
    for k in ("updatedAt", "createdAt"):
        plan.pop(k, None)
    return {"plan": plan, "events": [(e["seq"], e["kind"], e["taskId"]) for e in srv.events()]}


def sequential(srv, ctx, label=""):
    seqs = [e["seq"] for e in srv.events()]
    ctx.check(f"{label}seq sự kiện tăng chặt, không trùng", seqs == sorted(set(seqs)), seqs)


def run_to_verify(srv, ctx, plan_id, timeout=90):
    ctx.until(lambda: plan_of(srv, plan_id).get("status") == "verifying"
              and any(e["planId"] == plan_id for e in evs(srv, "verify_requested")),
              timeout, "plan chuyển verifying và có verify_requested")


# ================================================================ NHÓM 1: luồng thường


def s_a(ctx):
    """3 task thành công -> verify_requested -> report pass -> plan_closed pass, không sự kiện dư."""
    srv = ctx.server()
    pid = new_plan(srv, [T(srv, "T1", fk("files=a.txt", "ok")), T(srv, "T2", fk("files=b.txt", "ok")),
                         T(srv, "T3", fk("ok"), deps=["T1", "T2"])])
    run_to_verify(srv, ctx, pid)
    st, res = pm_report(srv, pid, "pass", "mọi thứ đạt")
    ctx.check("report pass trả 200", st == 200 and res.get("ok"), res)
    ctx.until(lambda: n_ev(srv, "plan_closed") >= 1, 20, "plan_closed")
    time.sleep(2.0)  # khoảng lặng: không được có sự kiện dư xuất hiện thêm
    c = kinds_counter(srv)
    expect = Counter({"plan_approved": 1, "task_started": 3, "task_completed": 3, "verify_requested": 1,
                      "plan_closed": 1})
    ctx.check("đúng tập sự kiện, không dư", c == expect, f"thật={dict(c)} mong={dict(expect)}")
    kinds = [e["kind"] for e in srv.events()]
    ctx.check("plan_approved đứng đầu, plan_closed đứng cuối", kinds[0] == "plan_approved" and kinds[-1] == "plan_closed", kinds)
    last_done = max(i for i, k in enumerate(kinds) if k == "task_completed")
    ctx.check("verify_requested sau mọi task_completed", kinds.index("verify_requested") > last_done, kinds)
    sequential(srv, ctx)
    vr = evs(srv, "verify_requested")[0]["payload"]
    ctx.check("verify_requested mang file đã sửa", set(vr.get("filesModified", [])) >= {"a.txt", "b.txt"}, vr.get("filesModified"))
    ctx.check("plan_closed verdict=pass", evs(srv, "plan_closed")[0]["payload"].get("verdict") == "pass")
    ctx.check("plan completed", plan_of(srv, pid).get("status") == "completed")
    ctx.check("report lần hai bị 409", pm_report(srv, pid, "pass")[0] == 409)


def s_b(ctx):
    """8 task, maxSubagents=3: không bao giờ >3 chạy cùng lúc, slot trả dần, mọi task xong."""
    srv = ctx.server(maxSubagents=3, maxConcurrentTotal=8)
    tasks = [T(srv, f"T{i}", fk("sleep=2", "ok")) for i in range(1, 9)]
    pid = new_plan(srv, tasks)
    max_run = max_list = 0
    mixed = False
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        plan = plan_of(srv, pid)
        stat = Counter(t["status"] for t in plan.get("tasks", []))
        max_run = max(max_run, stat.get("running", 0) + stat.get("queued", 0))
        listing = srv.get(f"/api/delegation/list?parentId={srv.pm_conversation}")[1]
        max_list = max(max_list, listing.get("runningSubagents", 0), listing.get("usedSubagents", 0))
        if stat.get("completed", 0) >= 1 and stat.get("planned", 0) + stat.get("queued", 0) >= 1:
            mixed = True
        if plan.get("status") == "verifying":
            break
        time.sleep(0.1)
    ctx.check("plan tới verifying", plan_of(srv, pid).get("status") == "verifying")
    ctx.check("không bao giờ >3 task running/queued (poll plan)", max_run <= 3, f"max={max_run}")
    ctx.check("không bao giờ >3 slot (poll /list)", max_list <= 3, f"max={max_list}")
    sids = {t["childConversationId"] for t in plan_of(srv, pid)["tasks"]}
    intervals = worker_intervals(srv, sids)
    ctx.check("đủ 8 lượt worker đã kết thúc", len(sids) == len(intervals) == 8 and all(i["end"] for i in intervals))
    ov = max_overlap(intervals)
    ctx.check("đồng thời thật trong fake_claude ≤3", ov <= 3, f"overlap={ov}")
    ctx.check("có chạy song song (≥2)", ov >= 2, f"overlap={ov}")
    ctx.check("slot trả dần: thấy task xong khi còn task chờ", mixed)
    ctx.check("cả 8 task completed", all(t["status"] == "completed" for t in plan_of(srv, pid)["tasks"]))
    ctx.check("task_started = 8, task_completed = 8", n_ev(srv, "task_started") == 8 and n_ev(srv, "task_completed") == 8)
    ctx.info("overlap tối đa", ov)


def s_c(ctx):
    """Task độc lập chạy song song, task phụ thuộc chờ đúng thứ tự wave."""
    srv = ctx.server()
    pid = new_plan(srv, [
        T(srv, "T1", fk("sleep=2", "ok")), T(srv, "T2", fk("sleep=2", "ok")),
        T(srv, "T3", fk("sleep=1", "ok"), deps=["T1", "T2"]), T(srv, "T4", fk("ok"), deps=["T3"]),
        T(srv, "T5", fk("sleep=2", "ok"))])
    run_to_verify(srv, ctx, pid)
    plan = plan_of(srv, pid)
    wave = {t["id"]: t["wave"] for t in plan["tasks"]}
    ctx.check("wave đúng: T1,T2,T5=0, T3=1, T4=2", (wave["T1"], wave["T2"], wave["T5"], wave["T3"], wave["T4"]) == (0, 0, 0, 1, 2), wave)
    iv = {}
    for t in plan["tasks"]:
        got = worker_intervals(srv, {t["childConversationId"]})
        iv[t["id"]] = got[0] if len(got) == 1 and got[0]["end"] else None
    ctx.need("mỗi task có đúng một lượt fake ghi nhận", all(iv.values()), iv)

    def overlaps(a, b):
        return iv[a]["start"] < iv[b]["end"] and iv[b]["start"] < iv[a]["end"]
    ctx.check("T1, T2, T5 độc lập chạy chồng nhau", overlaps("T1", "T2") and overlaps("T1", "T5") and overlaps("T2", "T5"))
    ctx.check("T3 chỉ bắt đầu sau khi T1 và T2 kết thúc", iv["T3"]["start"] >= max(iv["T1"]["end"], iv["T2"]["end"]))
    ctx.check("T4 chỉ bắt đầu sau khi T3 kết thúc", iv["T4"]["start"] >= iv["T3"]["end"])
    order = [e["payload"]["planTaskId"] for e in evs(srv, "task_started")]
    ctx.check("task_started của T3 sau T1, T2; của T4 sau T3", order.index("T3") > max(order.index("T1"), order.index("T2")) and order.index("T4") > order.index("T3"), order)


# ================================================================ NHÓM 2: lỗi do model quyết


def fail_first_plan(srv, ctx, extra_tasks=(), first=None):
    """T1 báo failed; trả plan_id, chờ decision_required."""
    first = first or fk("failed")
    pid = new_plan(srv, [T(srv, "T1", first), *extra_tasks])
    ctx.until(lambda: n_ev(srv, "decision_required") >= 1, 90, "decision_required")
    return pid


def s_d(ctx):
    """failed -> resume -> completed, task phụ thuộc được chạy tiếp."""
    srv = ctx.server()
    pid = fail_first_plan(srv, ctx, [T(srv, "T2", fk("ok"), deps=["T1"])])
    ctx.check("T1 failed, T2 blocked", (pstatus(srv, pid, "T1"), pstatus(srv, pid, "T2")) == ("failed", "blocked"),
              (pstatus(srv, pid, "T1"), pstatus(srv, pid, "T2")))
    tf = evs(srv, "task_failed", "T1")[0]["payload"]
    ctx.check("đọc được báo cáo failed", tf.get("reportParsed") is True and tf["report"]["status"] == "failed")
    ctx.check("task_failed có options gồm resume", "resume" in tf.get("options", []), tf.get("options"))
    st, res = reply(srv, ptask(plan_of(srv, pid), "T1")["taskId"], fk("ok"))
    ctx.check("resume trả 200", st == 200 and res.get("ok"), res)
    run_to_verify(srv, ctx, pid)
    ctx.check("T1 và T2 completed", pstatus(srv, pid, "T1") == "completed" and pstatus(srv, pid, "T2") == "completed")
    ts = evs(srv, "task_started", "T1")
    ctx.check("task_started của T1 xuất hiện lần hai với retriesUsed=1", len(ts) == 2 and ts[-1]["payload"].get("retriesUsed") == 1, [t["payload"] for t in ts])
    ctx.check("không phát lại decision_required", n_ev(srv, "decision_required") == 1)
    ctx.check("report pass đóng plan", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: n_ev(srv, "plan_closed") == 1, 20, "plan_closed")


def s_e(ctx):
    """failed -> replace bằng task mới (superseded), phụ thuộc chuyển sang task mới."""
    srv = ctx.server()
    pid = fail_first_plan(srv, ctx, [T(srv, "T2", fk("ok"), deps=["T1"])])
    st, res = add_task(srv, pid, T(srv, "T1b", fk("files=fix.txt", "ok")), replaces="T1")
    ctx.check("add-task replaces trả 200", st == 200 and res.get("ok"), res)
    run_to_verify(srv, ctx, pid)
    plan = plan_of(srv, pid)
    ctx.check("T1 superseded", pstatus(srv, pid, "T1") == "superseded")
    ctx.check("T2 phụ thuộc đã chuyển sang T1b", "T1b" in ptask(plan, "T2").get("dependsOn", []) and "T1" not in ptask(plan, "T2").get("dependsOn", []), ptask(plan, "T2").get("dependsOn"))
    ctx.check("T1b và T2 completed", pstatus(srv, pid, "T1b") == "completed" and pstatus(srv, pid, "T2") == "completed")
    sup = evs(srv, "task_superseded")
    ctx.check("đúng một task_superseded cho T1", len(sup) == 1 and sup[0]["payload"].get("planTaskId") == "T1", [s["payload"] for s in sup])
    ctx.check("task_superseded mang replacementPlanTaskId=T1b", sup and sup[0]["payload"].get("replacementPlanTaskId") == "T1b")
    ctx.check("pass đóng plan", pm_report(srv, pid, "pass")[0] == 200)


def s_f(ctx):
    """failed -> skip, unblock=true (task phụ thuộc chạy tiếp) và unblock=false (bị hủy)."""
    srv = ctx.server()
    pid = fail_first_plan(srv, ctx, [T(srv, "T2", fk("ok"), deps=["T1"]), T(srv, "T3", fk("ok"))])
    st, res = skip(srv, pid, "T1", True)
    ctx.check("skip unblock=true trả 200", st == 200 and res.get("ok"), res)
    run_to_verify(srv, ctx, pid)
    ctx.check("[unblock] T1 skipped, T2 completed", (pstatus(srv, pid, "T1"), pstatus(srv, pid, "T2")) == ("skipped", "completed"),
              (pstatus(srv, pid, "T1"), pstatus(srv, pid, "T2")))
    ctx.check("[unblock] task_skipped payload unblockDependents=true", evs(srv, "task_skipped", "T1")[0]["payload"].get("unblockDependents") is True)
    ctx.check("[unblock] pass đóng plan", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: n_ev(srv, "plan_closed") == 1, 20, "plan_closed (unblock)")

    srv2 = ctx.server()
    pid2 = fail_first_plan(srv2, ctx, [T(srv2, "T2", fk("ok"), deps=["T1"]), T(srv2, "T3", fk("ok"))])
    st, res = skip(srv2, pid2, "T1", False)
    ctx.check("skip unblock=false trả 200", st == 200 and res.get("ok"), res)
    run_to_verify(srv2, ctx, pid2)
    ctx.check("[no-unblock] T1 skipped, T2 cancelled, T3 completed",
              (pstatus(srv2, pid2, "T1"), pstatus(srv2, pid2, "T2"), pstatus(srv2, pid2, "T3")) == ("skipped", "cancelled", "completed"),
              (pstatus(srv2, pid2, "T1"), pstatus(srv2, pid2, "T2"), pstatus(srv2, pid2, "T3")))
    cancelled = evs(srv2, "task_cancelled", "T2")
    ctx.check("[no-unblock] T2 nhận đúng một task_cancelled", len(cancelled) == 1, len(cancelled))
    vr = evs(srv2, "verify_requested")[0]["payload"]
    ctx.check("[no-unblock] verify_requested.failedTasks có T2", "T2" in vr.get("failedTasks", []), vr.get("failedTasks"))
    ctx.check("[no-unblock] không có task_started cho T2", n_ev(srv2, "task_started", "T2") == 0)
    ctx.check("[no-unblock] pass đóng plan", pm_report(srv2, pid2, "pass")[0] == 200)


def s_g(ctx):
    """Worker tự báo blocked -> task_blocked(worker_blocked) + decision_required; model quyết bỏ qua."""
    srv = ctx.server()
    pid = new_plan(srv, [T(srv, "T1", fk("blocked reason=thiếu dữ liệu đầu vào")), T(srv, "T2", fk("ok"), deps=["T1"])])
    ctx.until(lambda: n_ev(srv, "decision_required") >= 1, 90, "decision_required")
    blocked = evs(srv, "task_blocked", "T1")
    ctx.need("có task_blocked cho T1", len(blocked) >= 1, [e["kind"] for e in srv.events()])
    p = blocked[0]["payload"]
    ctx.check("failureKind = worker_blocked", p.get("failureKind") == "worker_blocked", p)
    ctx.check("lý do worker báo được giữ lại", "thiếu dữ liệu" in json.dumps(p, ensure_ascii=False), p.get("error"))
    # finish_failed_task ghi cả báo cáo task_failed và tín hiệu task_blocked.
    failed = evs(srv, "task_failed", "T1")
    ctx.check("T1 blocked, báo cáo worker_blocked chỉ ghi một lần",
              pstatus(srv, pid, "T1") == "blocked" and len(blocked) == len(failed) == 1
              and failed[0]["payload"]["failureKind"] == "worker_blocked"
              and failed[0]["payload"]["reportParsed"] is True
              and failed[0]["payload"]["report"]["status"] == "blocked", kinds_counter(srv))
    ctx.check("T2 blocked vì phụ thuộc", pstatus(srv, pid, "T2") == "blocked")
    ctx.check("skip unblock=true trả 200", skip(srv, pid, "T1", True, "chấp nhận thiếu")[0] == 200)
    run_to_verify(srv, ctx, pid)
    ctx.check("T2 chạy xong sau khi bỏ qua T1", pstatus(srv, pid, "T2") == "completed")
    ctx.check("pass đóng plan", pm_report(srv, pid, "pass")[0] == 200)


def s_h(ctx):
    """Rate limit: delegation thường -> task_fallback rồi fallback_exhausted; task trong plan -> rate_limit."""
    models = [{"model": WORKER, "enabled": True, "roleHint": "general", "maxConcurrent": 4},
              {"model": WORKER2, "enabled": True, "roleHint": "general", "maxConcurrent": 4}]
    srv = ctx.server(models=models, autoFallbackOnError=True)
    st, res = srv.post("/api/delegation/start", {"parentConversationId": srv.pm_conversation, "projectPath": srv.project,
                                                 "title": "RL", "prompt": fk("ratelimit"), "model": WORKER, "role": "worker"})
    ctx.need("delegation/start trả 200", st == 200 and res.get("ok"), res)
    tid = res["taskId"]
    ctx.until(lambda: [e for e in srv.events() if e["kind"] == "task_failed" and e["taskId"] == tid], 60, "task_failed của delegation thường")
    mine = [e for e in srv.events() if e["taskId"] == tid]
    kinds = [e["kind"] for e in mine]
    fb = [e for e in mine if e["kind"] == "task_fallback"]
    fail = [e for e in mine if e["kind"] == "task_failed"][0]["payload"]
    ctx.check("có đúng một task_fallback từ model 1 sang model 2", len(fb) == 1 and fb[0]["payload"].get("from") == WORKER and fb[0]["payload"].get("to") == WORKER2, [e["payload"] for e in fb])
    ctx.check("task_failed.failureKind = fallback_exhausted", fail.get("failureKind") == "fallback_exhausted", fail)
    ctx.check("fallbackHistory có một bước", len(fail.get("fallbackHistory", [])) == 1, fail.get("fallbackHistory"))
    ctx.check("fallback_exhausted có đủ lựa chọn replace/skip/cancel", {"replace", "skip", "cancel"} <= set(fail.get("options", [])), fail.get("options"))
    ctx.info("chuỗi sự kiện delegation thường", kinds)
    # task trong plan: server KHÔNG tự fallback (PM quyết), nên kind là rate_limit
    pid = new_plan(srv, [T(srv, "T1", fk("ratelimit"))])
    ctx.until(lambda: n_ev(srv, "task_failed", "T1") >= 1, 90, "task_failed của task trong plan")
    p = evs(srv, "task_failed", "T1")[0]["payload"]
    ctx.check("task trong plan: failureKind = rate_limit", p.get("failureKind") == "rate_limit", p.get("failureKind"))
    ctx.check("task trong plan: không tự fallback", n_ev(srv, "task_fallback", "T1") == 0)
    qh = str(p.get("quotaHint") or "")
    ctx.check("task trong plan: task_failed có quotaHint nhắc delegate_quota và pm_add_task",
              "delegate_quota" in qh and "pm_add_task" in qh and WORKER in qh, qh)
    ctx.check("task trong plan: suggestedModels loại hết model cùng CLI bị rate_limit",
              all(not m.startswith("claude-cli:") for m in p.get("suggestedModels", [])), p.get("suggestedModels"))
    ctx.check("task trong plan: decision_required được phát", ctx.until(lambda: [e for e in srv.events() if e["kind"] == "decision_required" and e["planId"] == pid], 30, "decision_required của plan", fatal=False) is not None)


def s_i(ctx):
    """Chạm maxTaskRetries: resume lần vượt trần bị 409, options bỏ resume."""
    srv = ctx.server(maxTaskRetries=1)
    pid = fail_first_plan(srv, ctx, first=fk("fail"))
    first = evs(srv, "task_failed", "T1")[0]["payload"]
    ctx.check("lần lỗi đầu: retriesUsed=0, maxTaskRetries=1, có resume", first.get("retriesUsed") == 0 and first.get("maxTaskRetries") == 1 and "resume" in first.get("options", []), first)
    tid = ptask(plan_of(srv, pid), "T1")["taskId"]
    st, res = reply(srv, tid, fk("fail"))
    ctx.check("resume lần 1 trả 200", st == 200 and res.get("ok"), res)
    ctx.until(lambda: n_ev(srv, "task_failed", "T1") >= 2, 60, "task_failed lần hai")
    second = evs(srv, "task_failed", "T1")[-1]["payload"]
    ctx.check("lần lỗi hai: retriesUsed=1 và options không còn resume", second.get("retriesUsed") == 1 and "resume" not in second.get("options", []), second)
    st, res = reply(srv, tid, fk("ok"))
    ctx.check("resume vượt trần bị 409", st == 409, (st, res))
    ctx.check("trạng thái task vẫn failed sau khi bị từ chối", pstatus(srv, pid, "T1") == "failed")
    ctx.check("replace vẫn dùng được", add_task(srv, pid, T(srv, "T1b", fk("ok")), replaces="T1")[0] == 200)
    run_to_verify(srv, ctx, pid)
    ctx.check("pass đóng plan", pm_report(srv, pid, "pass")[0] == 200)


def s_j(ctx):
    """Verify fail -> needs_fix -> sửa -> pass; và hết maxVerifyRounds -> unresolved."""
    srv = ctx.server(maxVerifyRounds=2)
    pid = new_plan(srv, [T(srv, "T1", fk("ok")), T(srv, "T2", fk("ok"))])
    run_to_verify(srv, ctx, pid)
    ctx.check("vòng 1: verify_requested round=1", evs(srv, "verify_requested")[0]["payload"].get("round") == 1)
    st, res = pm_report(srv, pid, "fail", "T1 sai", ["T1"])
    ctx.check("report fail trả 200", st == 200 and res.get("ok"), res)
    plan = plan_of(srv, pid)
    ctx.check("plan needs_fix, T1 failed (verification_failed), T2 vẫn completed",
              plan.get("status") == "needs_fix" and pstatus(srv, pid, "T1") == "failed" and pstatus(srv, pid, "T2") == "completed",
              (plan.get("status"), pstatus(srv, pid, "T1")))
    st, res = reply(srv, ptask(plan, "T1")["taskId"], fk("ok"))
    ctx.check("sửa T1 bằng resume trả 200", st == 200 and res.get("ok"), res)
    ctx.until(lambda: n_ev(srv, "verify_requested") >= 2, 90, "verify_requested vòng 2")
    ctx.check("vòng 2: round=2", evs(srv, "verify_requested")[-1]["payload"].get("round") == 2)
    ctx.check("report pass sau khi sửa đóng plan", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: n_ev(srv, "plan_closed") == 1, 20, "plan_closed pass")
    ctx.check("verdict=pass", evs(srv, "plan_closed")[0]["payload"].get("verdict") == "pass")

    srv2 = ctx.server(maxVerifyRounds=2)
    pid2 = new_plan(srv2, [T(srv2, "T1", fk("ok"))])
    run_to_verify(srv2, ctx, pid2)
    pm_report(srv2, pid2, "fail", "vòng 1", ["T1"])
    reply(srv2, ptask(plan_of(srv2, pid2), "T1")["taskId"], fk("ok"))
    ctx.until(lambda: n_ev(srv2, "verify_requested") >= 2, 90, "verify_requested vòng 2 (ca unresolved)")
    st, res = pm_report(srv2, pid2, "fail", "vòng 2", ["T1"])
    ctx.check("fail ở vòng cuối trả 200", st == 200 and res.get("ok"), res)
    ctx.until(lambda: n_ev(srv2, "plan_closed") >= 1, 20, "plan_closed unresolved")
    ctx.check("verdict=unresolved, plan unresolved", evs(srv2, "plan_closed")[0]["payload"].get("verdict") == "unresolved" and plan_of(srv2, pid2).get("status") == "unresolved")
    ctx.check("không có needs_fix thứ hai/ sự kiện dư sau khi đóng", n_ev(srv2, "plan_closed") == 1 and n_ev(srv2, "verify_requested") == 2)
    ctx.check("report sau khi đóng bị 409", pm_report(srv2, pid2, "pass")[0] == 409)


# ================================================================ NHÓM 3: NGƯNG NGANG (kill -9 / restart)


def s_k(ctx):
    """kill -9 khi worker [[FAKE sleep]] đang chạy: ghi kết quả thật sau restart rồi resume."""
    srv = ctx.server()
    pid = new_plan(srv, [T(srv, "T1", fk("sleep=6", "ok")), T(srv, "T2", fk("ok"), deps=["T1"])])
    ctx.until(lambda: n_ev(srv, "task_started", "T1") >= 1, 60, "task_started T1")
    child = ctx.until(lambda: ptask(plan_of(srv, pid), "T1").get("childConversationId"), 30, "child conversation của T1")
    ctx.until(lambda: any(i["sid"] == child and i["end"] is None for i in fake_intervals(srv)), 30, "fake đang giữ lượt [[FAKE sleep]]")
    before = alive_fake_pids(srv)
    ctx.info("fake sống trước kill -9", before)
    srv.kill9(kill_children=False)  # server chết, fake_claude (worker) sống tiếp
    worker_pids = [p for p in before if any(i["pid"] == p and i["sid"] == child for i in fake_intervals(srv))]
    ctx.need("xác định PID worker", len(worker_pids) == 1, worker_pids)
    ctx.info("worker còn sống ngay sau kill", [p for p in worker_pids if harness.alive(p)])
    srv.start()
    ctx.info("fake sống ngay sau restart", [p for p in worker_pids if harness.alive(p)])
    ctx.until(lambda: n_ev(srv, "decision_required") >= 1, 60, "decision_required sau restart")
    plan = plan_of(srv, pid)
    ctx.info("trạng thái sau restart", {t["id"]: t["status"] for t in plan["tasks"]})
    ctx.check("T1 interrupted", ptask(plan, "T1").get("status") == "interrupted", ptask(plan, "T1").get("status"))
    tf = evs(srv, "task_failed", "T1")
    ctx.check("đúng MỘT task_failed cho T1", len(tf) == 1, [e["payload"].get("failureKind") for e in tf])
    ctx.check("task_failed.failureKind = interrupted", tf and tf[0]["payload"].get("failureKind") == "interrupted", tf[0]["payload"] if tf else None)
    ctx.check("T2 blocked chờ quyết định", ptask(plan, "T2").get("status") == "blocked")
    ctx.check("đúng một decision_required", n_ev(srv, "decision_required") == 1)
    # tiến trình fake mồ côi: ghi kết quả thật (được server nhận lại hay tự thoát)
    gone = ctx.until(lambda: not any(harness.alive(p) for p in worker_pids), 40, "worker fake mồ côi tự thoát hoặc bị dọn", fatal=False)
    ctx.info("worker mồ côi đã biến mất", bool(gone))
    task_id = ptask(plan, "T1")["taskId"]
    st, body = srv.get(f"/api/delegation/status?taskId={task_id}")
    ctx.check("worker vẫn interrupted sau khi PID cũ thoát", st == 200 and body["task"]["status"] == "interrupted")
    ctx.info("T1 sau khi orphan thoát", pstatus(srv, pid, "T1"))
    st, res = reply(srv, ptask(plan_of(srv, pid), "T1")["taskId"], fk("ok"))
    ctx.check("resume sau restart trả 200", st == 200 and res.get("ok"), (st, res))
    run_to_verify(srv, ctx, pid)
    ctx.check("T1 và T2 completed sau resume", pstatus(srv, pid, "T1") == "completed" and pstatus(srv, pid, "T2") == "completed")
    ctx.check("vẫn đúng MỘT task_failed, một decision_required", n_ev(srv, "task_failed", "T1") == 1 and n_ev(srv, "decision_required") == 1)
    sequential(srv, ctx)
    ctx.check("pass đóng plan", pm_report(srv, pid, "pass")[0] == 200)


def fail_with_deadline(ctx, secs):
    srv = ctx.server(pm_env={"MUOP_PM_DECISION_TIMEOUT_SECS": str(secs)})
    pid = new_plan(srv, [T(srv, "T1", fk("failed")), T(srv, "T2", fk("ok"), deps=["T1"])])
    ctx.until(lambda: n_ev(srv, "decision_required") >= 1, 90, "decision_required")
    ev = evs(srv, "decision_required")[0]
    deadline = parse_ts((ev["payload"] or {}).get("deadlineAt", ""))
    ctx.need("decision_required có deadlineAt", deadline > 0, ev["payload"])
    return srv, pid, deadline


def s_l(ctx):
    """kill -9 khi đang decision_required (hạn chưa tới): sau restart hẹn giờ được dựng lại -> unresolved."""
    srv, pid, deadline = fail_with_deadline(ctx, 7)
    srv.kill9()
    srv.start()
    t_up = time.time()
    ctx.info("còn lại tới hạn sau khi server lên (giây)", round(deadline - t_up, 1))
    ctx.need("server lên lại trước hạn (kịch bản hợp lệ)", t_up < deadline - 2, f"hạn còn {deadline - t_up:.1f}s")
    ctx.check("sau restart plan vẫn executing với T1 failed (chưa đóng sớm)", plan_of(srv, pid).get("status") == "executing" and pstatus(srv, pid, "T1") == "failed")
    ctx.check("không phát lại decision_required khi khởi động", n_ev(srv, "decision_required") == 1)
    ctx.until(lambda: n_ev(srv, "plan_closed") >= 1, max(10, deadline - time.time() + 25), "plan_closed do hết hạn")
    closed_at = time.time()
    c = evs(srv, "plan_closed")
    ctx.check("đúng một plan_closed verdict=unresolved", len(c) == 1 and c[0]["payload"].get("verdict") == "unresolved", [e["payload"] for e in c])
    ctx.check("không đóng sớm hơn hạn quá 1 giây", closed_at >= deadline - 1.0, f"đóng lúc {closed_at - deadline:+.1f}s so với hạn")
    ctx.info("độ trễ đóng so với hạn (giây)", round(closed_at - deadline, 1))
    plan = plan_of(srv, pid)
    ctx.check("plan unresolved, T2 bị hủy", plan.get("status") == "unresolved" and pstatus(srv, pid, "T2") == "cancelled", (plan.get("status"), pstatus(srv, pid, "T2")))
    time.sleep(1.5)
    ctx.check("không có plan_closed thứ hai", n_ev(srv, "plan_closed") == 1)
    sequential(srv, ctx)


def s_m(ctx):
    """kill -9 khi hạn quyết định đã qua lúc server chết: restart đóng ngay."""
    srv, pid, deadline = fail_with_deadline(ctx, 4)
    srv.kill9()
    wait = deadline + 1.5 - time.time()
    if wait > 0:
        time.sleep(wait)
    ctx.check("hạn đã qua trong lúc server chết", time.time() > deadline, f"{time.time() - deadline:+.1f}s")
    ctx.check("plan_closed chưa có trước restart", n_ev_db(srv, "plan_closed") == 0)
    srv.start()
    t_up = time.time()
    ctx.until(lambda: n_ev(srv, "plan_closed") >= 1, 20, "plan_closed ngay sau restart")
    ctx.check("plan_closed trong 2 giây sau khi lên", time.time() - t_up < 2, round(time.time() - t_up, 2))
    c = evs(srv, "plan_closed")
    ctx.check("đúng một plan_closed verdict=unresolved", len(c) == 1 and c[0]["payload"].get("verdict") == "unresolved", [e["payload"] for e in c])
    ctx.check("plan unresolved, T2 cancelled", plan_of(srv, pid).get("status") == "unresolved" and pstatus(srv, pid, "T2") == "cancelled")
    ctx.check("đúng một decision_required", n_ev(srv, "decision_required") == 1)
    srv.restart(hard=False)  # SIGTERM + start: đã đóng thì không đóng lại
    time.sleep(2)
    ctx.check("restart tiếp theo không đóng/phát lại gì", n_ev(srv, "plan_closed") == 1 and n_ev(srv, "decision_required") == 1)
    sequential(srv, ctx)


def n_ev_db(srv, kind):
    return sum(1 for e in db_events(srv) if e["kind"] == kind)


def pm_envelopes(srv):
    return srv.pm_inbox_records()


def cursor(srv):
    with closing(sqlite3.connect(f"file:{db_path(srv)}?mode=ro", uri=True)) as db:
        row = db.execute("SELECT acked_seq FROM pm_event_cursor WHERE parent_conversation_id=?",
                         (srv.pm_conversation,)).fetchone()
        return row[0] if row else 0


def s_n(ctx):
    """kill -9 khi sự kiện đã append mà PM chưa nhận/ack: sau restart giao lại ĐÚNG MỘT LẦN."""
    srv = ctx.server(noack=True)
    pm = srv.pm_conversation
    srv.chat(fk("pm noack", "sleep=12"), conversation_id=pm, wait=False)
    ctx.until(lambda: any(v.get("conversationId") == pm and v.get("isRunning") for v in srv.streams().values()), 20, "PM đang giữ lượt (sleep)")
    pid = new_plan(srv, [T(srv, "T1", fk("ok"))])
    ctx.until(lambda: n_ev(srv, "verify_requested") >= 1, 90, "verify_requested trong lúc PM bận")
    ctx.check("trước kill: PM bận nên chưa nhận phong bì nào", pm_envelopes(srv) == [], pm_envelopes(srv))
    before = [(e["seq"], e["kind"]) for e in srv.events()]
    ctx.need("cursor chưa ack trước kill", cursor(srv) == 0)
    srv.kill9()
    srv.start()
    ctx.check("vẫn verifying", plan_of(srv, pid)["status"] == "verifying")
    ctx.until(lambda: len(pm_envelopes(srv)) >= 1, 60, "PM nhận phong bì sau restart")
    time.sleep(2)  # khoảng lặng: nếu giao trùng thì sẽ có phong bì thứ hai
    inbox = pm_envelopes(srv)
    ctx.info("PM_INBOX sau restart", inbox)
    ctx.check("đúng MỘT phong bì được giao (không trùng)", len(inbox) == 1, inbox)
    top = max(s for s, _ in before)
    ctx.check("phong bì phủ tới sự kiện cuối trước kill (không mất)", inbox and inbox[0]["seqs"] == [seq for seq, _ in before], (inbox[0]["toSeq"] if inbox else None, top))
    ctx.check("phong bì có plan_approved, task_completed, verify_requested", inbox and {"plan_approved", "task_completed", "verify_requested"} <= set(inbox[0]["kinds"]), inbox[0]["kinds"] if inbox else None)
    ctx.check("fake PM không tự ack (noack) nhưng server đã ack sau khi giao", inbox and inbox[0]["acked"] is False and cursor(srv) == inbox[0]["toSeq"], cursor(srv))
    turns = [i for i in fake_intervals(srv) if i["sid"] == pm and i["envelope"]]
    ctx.check("fake chỉ chạy đúng một lượt phong bì", len(turns) == 1, len(turns))
    ctx.check("không sự kiện nào bị mất so với trước kill", {x for x in before} <= {(e["seq"], e["kind"]) for e in srv.events()})


def s_o(ctx):
    """kill -9 khi plan đang verifying: không phát lại verify_requested, report_verification vẫn chạy."""
    srv = ctx.server()
    pid = new_plan(srv, [T(srv, "T1", fk("ok")), T(srv, "T2", fk("ok"), deps=["T1"])])
    run_to_verify(srv, ctx, pid)
    before = snapshot(srv, pid)
    srv.kill9()
    srv.start()
    time.sleep(3)
    after = snapshot(srv, pid)
    ctx.check("plan vẫn verifying", after["plan"].get("status") == "verifying", after["plan"].get("status"))
    ctx.check("không thêm/bớt sự kiện nào sau restart", after["events"] == before["events"], f"trước={len(before['events'])} sau={len(after['events'])}")
    ctx.check("verify_requested vẫn đúng 1", n_ev(srv, "verify_requested") == 1)
    ctx.check("trạng thái task giữ nguyên", {t["id"]: t["status"] for t in after["plan"]["tasks"]} == {t["id"]: t["status"] for t in before["plan"]["tasks"]})
    st, res = pm_report(srv, pid, "pass", "đạt sau restart")
    ctx.check("report_verification chạy sau restart", st == 200 and res.get("ok"), res)
    ctx.until(lambda: n_ev(srv, "plan_closed") >= 1, 20, "plan_closed")
    ctx.check("đúng một plan_closed verdict=pass", n_ev(srv, "plan_closed") == 1 and evs(srv, "plan_closed")[0]["payload"].get("verdict") == "pass")
    sequential(srv, ctx)


def s_p(ctx):
    """kill -9 hai lần liên tiếp, lần hai ngay trong lúc khởi động (giữa reconcile)."""
    for offset in ("khởi động", "sau khôi phục"):
        srv = ctx.server()
        pid = new_plan(srv, [T(srv, "T1", fk("sleep=25", "ok")), T(srv, "T2", fk("ok"), deps=["T1"])])
        ctx.until(lambda: n_ev(srv, "task_started", "T1") >= 1, 60, f"[{offset}] task_started T1")
        child = ctx.until(lambda: ptask(plan_of(srv, pid), "T1").get("childConversationId"), 30, f"[{offset}] child T1")
        ctx.until(lambda: any(i["sid"] == child and i["end"] is None for i in fake_intervals(srv)), 30, f"[{offset}] fake giữ lượt")
        srv.kill9()                       # kill thứ nhất (đang chạy worker)
        if offset == "khởi động":
            # Giữ khóa ghi để quá trình khởi động không thể hoàn tất đối soát.
            with closing(sqlite3.connect(db_path(srv))) as db:
                db.execute("BEGIN IMMEDIATE")
                srv.start(wait=False)
                time.sleep(0.05)
                ctx.need("chưa lắng nghe trước kill thứ hai", harness.listener_pid(srv.port) is None)
                srv.kill9()
                db.rollback()
        else:
            srv.start()
            ctx.until(lambda: n_ev(srv, "decision_required"), 10, "đã đối soát lần một")
            srv.kill9()
        ctx.info(f"[{offset}] mã thoát lần hai", srv.proc.returncode)
        srv.start()
        ctx.until(lambda: n_ev(srv, "decision_required") >= 1, 60, f"[{offset}] decision_required sau hai lần kill")
        plan = plan_of(srv, pid)
        tf = evs(srv, "task_failed", "T1")
        ctx.check(f"[{offset}] T1 interrupted", ptask(plan, "T1").get("status") == "interrupted", ptask(plan, "T1").get("status"))
        ctx.check(f"[{offset}] đúng MỘT task_failed(interrupted), không mất không trùng", len(tf) == 1 and tf[0]["payload"].get("failureKind") == "interrupted",
                  f"số task_failed={len(tf)}")
        ctx.check(f"[{offset}] đúng một decision_required", n_ev(srv, "decision_required") == 1, n_ev(srv, "decision_required"))
        ctx.check(f"[{offset}] T2 blocked", ptask(plan, "T2").get("status") == "blocked")
        sequential(srv, ctx, f"[{offset}] ")
        st, res = reply(srv, ptask(plan, "T1")["taskId"], fk("ok"))
        ctx.check(f"[{offset}] resume sau hai lần kill trả 200", st == 200 and res.get("ok"), (st, res))
        run_to_verify(srv, ctx, pid)
        ctx.check(f"[{offset}] plan chạy tiếp tới verifying", pstatus(srv, pid, "T2") == "completed")


def s_q(ctx):
    """SIGTERM sạch rồi restart: trạng thái y như ban đầu (plan đang chờ quyết định)."""
    srv = ctx.server()
    pid = new_plan(srv, [T(srv, "T1", fk("failed")), T(srv, "T2", fk("ok"), deps=["T1"]), T(srv, "T3", fk("ok"))])
    ctx.until(lambda: n_ev(srv, "decision_required") >= 1 and pstatus(srv, pid, "T3") == "completed", 90, "plan ổn định ở decision_required")
    time.sleep(1.5)
    before = snapshot(srv, pid)
    srv.stop()
    ctx.check("server dừng êm (SIGTERM)", not srv.running() and srv.proc.returncode in (0, -15, 143), srv.proc.returncode)
    srv.start()
    time.sleep(3)
    after = snapshot(srv, pid)
    ctx.check("nhật ký sự kiện y hệt (seq, kind, task)", after["events"] == before["events"], f"trước={len(before['events'])} sau={len(after['events'])}")
    ctx.check("kế hoạch y hệt (trạng thái, wave, lỗi...)", after["plan"] == before["plan"], {k: (before["plan"].get(k), after["plan"].get(k)) for k in after["plan"] if before["plan"].get(k) != after["plan"].get(k)})
    ctx.check("không có task_failed/decision_required thừa", n_ev(srv, "task_failed") == 1 and n_ev(srv, "decision_required") == 1)
    st, res = skip(srv, pid, "T1", True)
    ctx.check("sau restart vẫn xử lý tiếp được (skip)", st == 200 and res.get("ok"), res)
    run_to_verify(srv, ctx, pid)
    ctx.check("pass đóng plan", pm_report(srv, pid, "pass")[0] == 200)


# ================================================================ NHÓM 4: ngưng ngang khác


def s_r(ctx):
    """Worker crash đột ngột -> task_failed(cli_error), plan không treo."""
    srv = ctx.server()
    pid = new_plan(srv, [T(srv, "T1", fk("crash code=7")), T(srv, "T2", fk("ok"), deps=["T1"])])
    ctx.until(lambda: n_ev(srv, "task_failed", "T1") >= 1, 90, "task_failed sau crash")
    p = evs(srv, "task_failed", "T1")[0]["payload"]
    ctx.check("failureKind = cli_error", p.get("failureKind") == "cli_error", p)
    ctx.check("crash không có báo cáo: reportParsed=false", p.get("reportParsed") is False and "report" not in p)
    ctx.info("error của task_failed", p.get("error"))
    ctx.check("đúng một task_failed", n_ev(srv, "task_failed", "T1") == 1)
    ctx.until(lambda: n_ev(srv, "decision_required") >= 1, 30, "decision_required")
    ctx.check("T1 failed, T2 blocked", (pstatus(srv, pid, "T1"), pstatus(srv, pid, "T2")) == ("failed", "blocked"))
    worker = ptask(plan_of(srv, pid), "T1")["childConversationId"]
    crashed = [r["pid"] for r in srv.fake_log_records() if r["event"] == "crash" and r["code"] == 7]
    ctx.check("đúng worker crash mã 7 và PID đã chết", len(crashed) == 1 and not harness.alive(crashed[0])
              and crashed == [i["pid"] for i in worker_intervals(srv, {worker})], crashed)
    st, res = reply(srv, ptask(plan_of(srv, pid), "T1")["taskId"], fk("ok"))
    ctx.check("resume sau crash trả 200 (dựng lại tiến trình)", st == 200 and res.get("ok"), (st, res))
    run_to_verify(srv, ctx, pid)
    ctx.check("hoàn tất bình thường sau resume", pstatus(srv, pid, "T2") == "completed")


def sleeping_plan(ctx):
    srv = ctx.server(noack=True)
    pid = new_plan(srv, [T(srv, "T1", fk("sleep=40", "ok")), T(srv, "T2", fk("ok"), deps=["T1"])])
    child = ctx.until(lambda: ptask(plan_of(srv, pid), "T1").get("childConversationId"), 15, "child T1")
    wpid = ctx.until(lambda: next((i["pid"] for i in worker_intervals(srv, {child})
                                   if "sleep" in i["verbs"] and i["end"] is None), None), 10, "worker đang ngủ")
    ctx.until(lambda: cursor(srv) >= evs(srv, "task_started")[0]["seq"]
              and not srv.streams().get(srv.pm_conversation, {}).get("isRunning"), 10, "PM đã nhận sự kiện")
    ctx.need("worker vẫn đang chạy", pstatus(srv, pid, "T1") == "running" and harness.alive(wpid))
    return srv, pid, wpid


def check_stopped(ctx, srv, wpid):
    # Claude dùng tiến trình nhiều lượt. interrupt phải kết thúc lượt, PID có thể vẫn chờ stdin.
    def interrupted():
        return any(r["pid"] == wpid and r["event"] == "turn_end" and r["outcome"] == "interrupted"
                   for r in srv.fake_log_records())

    ctx.until(lambda: interrupted() or not harness.alive(wpid), 8, "worker dừng")
    ctx.check("lượt worker đã dừng", interrupted() or not harness.alive(wpid),
              f"pid={wpid}, interrupted={interrupted()}, alive={harness.alive(wpid)}")


def s_s(ctx):
    """Dừng task giữa chừng, phụ thuộc bị chặn."""
    srv, pid, wpid = sleeping_plan(ctx)
    tid = ptask(plan_of(srv, pid), "T1")["taskId"]
    st, res = srv.post("/api/delegation/cancel", {"taskId": tid})
    ctx.need("cancel trả 200 và status cancelled", st == 200 and res.get("status") == "cancelled", st)
    check_stopped(ctx, srv, wpid)
    ctx.until(lambda: n_ev(srv, "decision_required"), 10, "decision_required")
    ctx.check("đúng một task_cancelled cho T1", n_ev(srv, "task_cancelled", "T1") == 1, kinds_counter(srv))
    ctx.check("T1 cancelled, T2 blocked", (pstatus(srv, pid, "T1"), pstatus(srv, pid, "T2")) == ("cancelled", "blocked"))
    ctx.check("không có task_failed thừa cho T1", n_ev(srv, "task_failed", "T1") == 0)


def s_t(ctx):
    """Reject plan: plan_closed đúng một lần, không worker nào chạy; reject/duyệt giữa chừng bị từ chối."""
    srv = ctx.server()
    pid = new_plan(srv, [T(srv, "T1", fk("ok")), T(srv, "T2", fk("ok"), deps=["T1"]), T(srv, "T3", fk("ok"))], approve=False)
    ctx.check("plan pending_approval", plan_of(srv, pid).get("status") == "pending_approval")
    st, res = srv.post("/api/delegation/plan/reject", {"planId": pid, "reason": "không cần nữa"})
    ctx.check("reject trả 200", st == 200 and res.get("ok"), res)
    ctx.until(lambda: n_ev(srv, "plan_closed") >= 1, 15, "plan_closed")
    time.sleep(1.5)
    c = kinds_counter(srv)
    ctx.check("đúng một plan_rejected, một plan_closed(rejected)", c["plan_rejected"] == 1 and c["plan_closed"] == 1 and evs(srv, "plan_closed")[0]["payload"].get("verdict") == "rejected", dict(c))
    ctx.check("cả 3 task bị cancelled (task_cancelled ×3)", c["task_cancelled"] == 3, c["task_cancelled"])
    ctx.check("không worker nào khởi chạy (không task_started, fake không có lượt worker)", c["task_started"] == 0 and not [i for i in fake_intervals(srv) if i["sid"] != srv.pm_conversation], dict(c))
    ctx.check("plan rejected", plan_of(srv, pid).get("status") == "rejected")
    ctx.check("reject lần hai bị 409", srv.post("/api/delegation/plan/reject", {"planId": pid})[0] == 409)
    ctx.check("duyệt plan đã reject bị 409", srv.post("/api/delegation/plan/approve", {"planId": pid})[0] == 409)
    sequential(srv, ctx)

    # Reject chỉ áp dụng trước khi chạy. Đưa cha vào thùng rác gọi cancel_plan và giữ nhật ký.
    srv, pid, wpid = sleeping_plan(ctx)
    st, res = srv.post("/api/delegation/plan/reject", {"planId": pid, "reason": "muộn"})
    ctx.check("reject khi đang chạy bị từ chối", st == 409, (st, res))
    st, res = srv.post("/api/conversation/delete", {"conversationId": srv.pm_conversation})
    ctx.need("đưa cha vào thùng rác", st == 200 and res.get("ok"), res)
    check_stopped(ctx, srv, wpid)
    time.sleep(0.6)
    closed = evs(srv, "plan_closed")
    ctx.check("đúng một plan_closed cancelled", len(closed) == 1 and closed[0]["payload"]["verdict"] == "cancelled", closed)
    plan = plan_of(srv, pid)
    ctx.check("plan và cả hai task cancelled", plan["status"] == "cancelled"
              and [t["status"] for t in plan["tasks"]] == ["cancelled", "cancelled"])
    ctx.check("không chạy task phụ thuộc", not evs(srv, "task_started", "T2"))


def pm_counts(srv):
    tables = ("pm_plans", "pm_events", "pm_event_cursor", "conversation_pm_state", "delegated_tasks")
    with closing(sqlite3.connect(f"file:{db_path(srv)}?mode=ro", uri=True)) as db:
        return {table: db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] for table in tables}


def s_u(ctx):
    """Xóa vĩnh viễn ngay trong lúc chạy, đối chiếu cả DB cô lập lẫn REST."""
    srv, pid, wpid = sleeping_plan(ctx)
    before = pm_counts(srv)
    ctx.need("đủ dữ liệu trước khi xóa", all(before.values()), before)
    st, res = srv.post("/api/trash/purge", {"kind": "conversation", "id": srv.pm_conversation})
    ctx.need("xóa vĩnh viễn conversation cha", st == 200 and res.get("ok"), res)
    check_stopped(ctx, srv, wpid)
    for label in ("sau xóa", "sau restart"):
        if label == "sau restart":
            srv.restart()
        time.sleep(0.5)
        counts = pm_counts(srv)
        ctx.check(f"{label} — cả 5 bảng sạch", not any(counts.values()), counts)
        ctx.check(f"{label} — GET plan 404", srv.get(f"/api/delegation/plan?planId={pid}")[0] == 404)
        ctx.check(f"{label} — nhật ký rỗng", not srv.events())


def s_v(ctx):
    """PM không gọi pm_next_event: đường đánh thức giao lô khi PM nhả lượt, không giao khi PM còn bận."""
    srv = ctx.server(noack=True)
    pm = srv.pm_conversation
    srv.chat(fk("pm noack", "sleep=5"), conversation_id=pm, wait=False)
    ctx.until(lambda: any(v.get("conversationId") == pm and v.get("isRunning") for v in srv.streams().values()), 20, "PM đang giữ lượt")
    pid = new_plan(srv, [T(srv, "T1", fk("ok"))])
    ctx.until(lambda: n_ev(srv, "verify_requested") >= 1, 90, "verify_requested trong lúc PM bận")
    still_busy = any(v.get("conversationId") == pm and v.get("isRunning") for v in srv.streams().values())
    ctx.check("PM vẫn bận khi sự kiện đã sẵn sàng (điều kiện kịch bản)", still_busy)
    time.sleep(0.7)  # quá debounce nhiều lần: nếu server giao bừa thì đã có phong bì
    ctx.check("không giao phong bì khi PM còn lượt chạy", pm_envelopes(srv) == [] and not [i for i in fake_intervals(srv) if i["envelope"]], pm_envelopes(srv))
    ctx.check("không ack gì khi chưa giao (sự kiện vẫn chờ)", cursor(srv) == 0)
    ctx.until(lambda: len(pm_envelopes(srv)) >= 1, 60, "phong bì được giao sau khi PM nhả lượt")
    time.sleep(3)
    inbox = pm_envelopes(srv)
    sleep_turn = [i for i in fake_intervals(srv) if i["sid"] == pm and "sleep" in i["verbs"]][0]
    ctx.check("phong bì chỉ đến SAU khi lượt bận của PM kết thúc", all(parse_ts(r["ts"]) >= sleep_turn["end"] for r in inbox), (sleep_turn["end"], [r["ts"] for r in inbox]))
    ctx.check("đúng MỘT lô gồm plan_approved, task_completed, verify_requested", len(inbox) == 1 and {"plan_approved", "task_completed", "verify_requested"} <= set(inbox[0]["kinds"]), inbox)
    ctx.check("PM không tự ack", inbox and inbox[0]["acked"] is False)
    ctx.check("sau khi giao không còn sự kiện chờ", cursor(srv) == inbox[0]["toSeq"])
    ctx.check("PM quyết pass -> plan đóng", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: n_ev(srv, "plan_closed") >= 1, 20, "plan_closed")
    ctx.until(lambda: len(pm_envelopes(srv)) >= 2, 30, "plan_closed cũng đánh thức PM (lô thứ hai)", fatal=False)
    ctx.check("lô thứ hai chứa plan_closed", len(pm_envelopes(srv)) == 2 and "plan_closed" in pm_envelopes(srv)[-1]["kinds"], pm_envelopes(srv))


def s_w(ctx):
    """Idle polling liên tục: suggestion=yield đúng ở lần N (núm), sau đó sự kiện mới đánh thức."""
    n = 3
    srv = ctx.server(pm_env={"MUOP_PM_IDLE_YIELD_POLLS": str(n), "MUOP_PM_EVENT_MAX_TIMEOUT_SECS": "1"})
    res = []
    for _ in range(n + 1):
        body = poll_events(srv, 0, 1)
        res.append((body.get("idlePolls"), body.get("suggestion"), body.get("idle")))
    ctx.info("(idlePolls, suggestion, idle) từng lần poll", res)
    ctx.check("idlePolls tăng 1,2,3,4", [r[0] for r in res] == [1, 2, 3, 4], res)
    ctx.check(f"suggestion rỗng trước lần {n}, 'yield' từ lần {n}", [r[1] for r in res] == [""] * (n - 1) + ["yield"] * 2, [r[1] for r in res])
    ctx.check("mọi lần poll đều idle=true", all(r[2] is True for r in res))
    t0 = time.time()
    poll_events(srv, 0, 25)  # timeoutSecs>trần bị kẹp bởi núm (MAX=1): phải về trong ~1s, không treo 25s
    ctx.check("timeoutSecs lớn bị kẹp bởi núm event_max_timeout (≈1s)", time.time() - t0 < 5, f"{time.time() - t0:.1f}s")
    # sau khi gợi ý yield: PM nhả lượt (không poll nữa); sự kiện mới phải đánh thức PM
    inbox_before = len(pm_envelopes(srv))
    pid = new_plan(srv, [T(srv, "T1", fk("ok"))])
    ctx.until(lambda: len(pm_envelopes(srv)) > inbox_before, 60, "đường đánh thức giao phong bì cho PM đã yield")
    ctx.check("phong bì đánh thức chứa sự kiện của plan mới", any("plan_approved" in r["kinds"] or "verify_requested" in r["kinds"] for r in pm_envelopes(srv)), pm_envelopes(srv))
    ctx.until(lambda: plan_of(srv, pid).get("status") == "verifying", 60, "plan tới verifying")
    ctx.check("PM nhận lại sau yield rồi quyết pass", pm_report(srv, pid, "pass")[0] == 200)


def s_x(ctx):
    """A7. Quan sát client_id thực của cả lần gửi thất bại và lần thử lại.

    Từ commit giao thức đồng bộ (5d33dbf) lượt gửi lỗi KHÔNG xóa dòng `chat_client_messages` nữa: dòng được giữ ở
    `failed` rồi `claim` lại (`pending`) khi thử lại cùng mã, nên quan sát chuyển trạng thái thay vì xóa/chèn."""
    srv = ctx.server(pm_flag="failfirst", pm_env={"MUOP_PM_WAKE_RETRY_SECS": "2"})
    pm = srv.pm_conversation
    first = ctx.until(lambda: next((r for r in srv.fake_log_records()
                                    if r["event"] == "failfirst" and r["sid"] == pm), None), 5, "PM failfirst")
    ctx.until(lambda: not harness.alive(first["pid"]), 5, "tiến trình PM đầu tiên thoát")
    pid = new_plan(srv, [T(srv, "T1", fk("ok"))], approve=False)
    # Quan sát claim/release trong DB thử. Không sửa cursor hoặc dữ liệu nghiệp vụ.
    with closing(sqlite3.connect(db_path(srv))) as db:
        db.executescript("""
            CREATE TABLE wake_attempts(action TEXT, id TEXT);
            CREATE TRIGGER observe_claim AFTER INSERT ON chat_client_messages
            BEGIN INSERT INTO wake_attempts VALUES ('claim', NEW.client_id); END;
            CREATE TRIGGER observe_status AFTER UPDATE OF status ON chat_client_messages
            WHEN OLD.status <> NEW.status
            BEGIN INSERT INTO wake_attempts VALUES (NEW.status, NEW.client_id); END;
        """)

        def attempts():
            return db.execute("SELECT action, id FROM wake_attempts ORDER BY rowid").fetchall()

        # Lỗi result sau spawn đã quá muộn (ca z). Chặn exec đúng wrapper của
        # server này. Reject tạo một lô ổn định và không cần khởi chạy worker.
        os.chmod(srv.claude_bin, 0o600)
        try:
            st, res = srv.post("/api/delegation/plan/reject", {"planId": pid})
            ctx.need("tạo lô sự kiện reject", st == 200 and res.get("ok"), st)
            batch = srv.events()
            last = batch[-1]["seq"]
            mid = f"pm-event:{pm}:{last}"
            ctx.until(lambda: len(attempts()) >= 2, 6, "gửi lỗi và trả mã lô", interval=0.05)
            ctx.need("claim rồi failed", attempts() == [("claim", mid), ("failed", mid)], attempts())
            ctx.need("chưa giao, chưa ack", not pm_envelopes(srv) and cursor(srv) == 0, cursor(srv))
        finally:
            os.chmod(srv.claude_bin, 0o755)
        ctx.until(lambda: pm_envelopes(srv) and cursor(srv) == last, 10, "giao lại và ack")
        time.sleep(0.6)
        ctx.check("thử lại đúng client_message_id (failed -> pending -> accepted trên cùng một dòng)",
                  attempts()[:3] == [("claim", mid), ("failed", mid), ("pending", mid)]
                  and attempts()[-1] == ("accepted", mid) and {i for _, i in attempts()} == {mid}, attempts())
        inbox = pm_envelopes(srv)
        ctx.check("CLI chỉ nhận một lần và server tự ack đúng lô",
                  len(inbox) == 1 and not inbox[0]["acked"] and inbox[0]["seqs"] == [e["seq"] for e in batch]
                  and cursor(srv) == last, inbox)
        with open(srv.server_log, encoding="utf-8") as log:
            sent = re.findall(r'<muop-pm-event [^>]*>(.*?)</muop-pm-event>', log.read())
        ctx.check("hai lần gửi cùng nội dung", len(sent) == 2 and sent[0] == sent[1], len(sent))


def s_y(ctx):
    """A8. Hai worker cùng kết thúc, đối chiếu từng seq nhận được với nhật ký."""
    srv = ctx.server(noack=True, pm_env={"MUOP_PM_WAKE_DEBOUNCE_MS": "400"})
    pid = new_plan(srv, [T(srv, tid, fk("barrier=2", "ok")) for tid in ("T1", "T2")])
    run_to_verify(srv, ctx, pid)
    completed = evs(srv, "task_completed")
    ctx.need("đủ hai task_completed", {e["payload"]["planTaskId"] for e in completed} == {"T1", "T2"}
             and len(completed) == 2)
    delta = abs(parse_ts(completed[1]["createdAt"]) - parse_ts(completed[0]["createdAt"]))
    ctx.check("hai task xong trong một cửa sổ gom lô", delta < 0.4, f"{delta*1000:.1f} ms")
    expected = [(e["seq"], e["kind"]) for e in srv.events()]
    ctx.until(lambda: any(r["toSeq"] == expected[-1][0] for r in pm_envelopes(srv)), 10, "lô cuối")
    time.sleep(1.5)
    inbox = pm_envelopes(srv)
    received = [pair for r in inbox for pair in zip(r["seqs"], r["kinds"])]
    ctx.check("PM_INBOX đủ từng sự kiện, đúng thứ tự, không trùng", received == expected, inbox)
    ctx.check("cursor đúng cuối lô", cursor(srv) == expected[-1][0], cursor(srv))


def s_z(ctx):
    """PM gặp 429 sau khi server chấp nhận gửi, để hết hạn quyết định."""
    srv = ctx.server(pm_flag="ratelimit", pm_env={"MUOP_PM_DECISION_TIMEOUT_SECS": "6",
                                                 "MUOP_PM_WAKE_DEBOUNCE_MS": "700"})
    pid = fail_first_plan(srv, ctx)
    decision = evs(srv, "decision_required")[0]
    seq = decision["seq"]
    deadline = parse_ts(decision["payload"]["deadlineAt"])

    def deliveries():
        return [r for r in pm_envelopes(srv) if seq in r["seqs"]]

    ctx.until(deliveries, 5, "PM nhận decision_required")
    ctx.until(lambda: any(r["event"] == "turn_end" and r.get("sid") == srv.pm_conversation
                          and r.get("status") == 429 and r["envelope"]
                          and r["ts"] >= deliveries()[0]["ts"] for r in srv.fake_log_records()), 4, "PM trả 429")
    ctx.need("429 trong thời gian chờ quyết định", time.time() < deadline and plan_of(srv, pid)["status"] == "executing")
    ctx.need("PM không ack, server đã ack", not deliveries()[0]["acked"] and cursor(srv) >= seq, cursor(srv))
    ctx.until(lambda: n_ev(srv, "plan_closed"), 12, "hết hạn quyết định")
    closed = evs(srv, "plan_closed")
    ctx.need("hết hạn, plan_closed unresolved đúng một lần", len(closed) == 1
             and parse_ts(closed[0]["createdAt"]) >= deadline and closed[0]["payload"]["verdict"] == "unresolved"
             and plan_of(srv, pid)["status"] == "unresolved", closed)
    time.sleep(1)
    ctx.need("không giao lại decision_required", len(deliveries()) == 1, pm_envelopes(srv))
    ctx._add("KNOWN_GAP", "PM bị giới hạn 429",
             "Server ack khi gửi thành công. PM lỗi 429 không xử lý được lô, hết hạn thành unresolved.")



# ================================================================ NHÓM 5: khóa chat và đổi điều phối viên

PM2 = "claude-cli:fake-pm2"
PM3 = "claude-cli:fake-pm3"


def seed_models(srv, models=("claude-cli:fake-pm", PM2, PM3)):
    """Server cô lập không có model Claude thật; `coordinator/switch` chỉ nhận model nằm trong danh sách model.
    Ghi danh sách vào app_settings của DB thử (khóa `claude_model_ids`, giống lúc đăng nhập thật lưu)."""
    path = db_path(srv)
    with closing(sqlite3.connect(path, timeout=10)) as db:
        db.execute("INSERT OR REPLACE INTO app_settings(key, value, updated_at) VALUES (?, ?, ?)",
                   ("claude_model_ids", json.dumps(list(models)), "2026-12-23T00:00:00Z"))
        db.commit()
    st, meta = srv.get("/api/meta")
    return st == 200


def user_send(srv, prompt, cid=None, mid=None, model="claude-cli:fake-pm"):
    body = {"prompt": prompt, "projectPath": srv.project, "conversationId": cid or srv.pm_conversation,
            "agentName": "", "model": model, "images": []}
    if mid:
        body["clientMessageId"] = mid
    return srv.post("/api/chat/send", body)


def lock_of(srv):
    return srv.get(f"/api/delegation/pm-mode?conversationId={srv.pm_conversation}")[1].get("status", {}).get("lock")


def takeovers(srv):
    return [r for r in srv.pm_inbox_records() if r.get("takeover")]


def wake_envelopes(srv):
    return [r for r in srv.pm_inbox_records() if not r.get("takeover")]


def fake_turns(srv, sid=None):
    return [r for r in srv.fake_log_records() if r.get("event") == "turn" and (sid is None or r.get("sid") == sid)]


def s_aa(ctx):
    """Chat không còn bị khóa khi plan chạy: `lock` chỉ còn là trạng thái cho client (khóa nút PM/model); tin người dùng vẫn gửi được ở mọi trạng thái; lượt pm-event vẫn giao."""
    srv = ctx.server(pm_env={"MUOP_PM_WAKE_DEBOUNCE_MS": "200"})
    pm = srv.pm_conversation
    pid = new_plan(srv, [T(srv, "T1", fk("sleep=8", "ok"))], approve=False)
    ctx.check("plan pending_approval", plan_of(srv, pid).get("status") == "pending_approval")
    ctx.check("pending_approval: GET pm-mode không có lock", lock_of(srv) is None, lock_of(srv))
    st, res = user_send(srv, "tin khi chưa duyệt [[FAKE ok]]", mid="aa-pending")
    ctx.check("pending_approval: tin người dùng gửi được (200, ok, không pmLocked)",
              st == 200 and res.get("ok") is True and not res.get("pmLocked"), (st, res))
    srv.wait_turn_done(pm, timeout=30)

    srv.approve(pid)
    ctx.until(lambda: plan_of(srv, pid).get("status") == "executing", 10, "plan executing")
    lock = ctx.until(lambda: lock_of(srv), 10, "lock xuất hiện trong GET pm-mode")
    ctx.check("lock mô tả plan đang chạy",
              lock.get("planId") == pid and lock.get("status") == "executing" and lock.get("total") == 1
              and lock.get("completed") == 0, lock)
    st, res = user_send(srv, "TIN-KHI-PM-CHAY [[FAKE ok]]", mid="aa-running")
    ctx.check("executing: tin người dùng KHÔNG bị từ chối (ok, không pmLocked, status không failed)",
              st == 200 and res.get("ok") is True and not res.get("pmLocked") and res.get("status") != "failed", (st, res))
    ms = srv.get("/api/chat/message-status?clientMessageId=aa-running")
    ctx.info("message-status của tin gửi khi plan chạy", ms)

    # lượt pm-event (đánh thức) không bị khóa: phong bì plan_approved phải đến khi plan còn executing
    inbox = ctx.until(lambda: wake_envelopes(srv), 20, "phong bì đánh thức được giao khi chat đang bị khóa")
    ctx.check("phong bì giao trong lúc khóa mang plan_approved", any("plan_approved" in r["kinds"] for r in inbox), inbox)
    ctx.check("lúc giao phong bì plan vẫn executing (T1 còn ngủ)", plan_of(srv, pid).get("status") == "executing")

    run_to_verify(srv, ctx, pid, timeout=60)
    lock = lock_of(srv)
    ctx.check("verifying: lock vẫn báo cho client", bool(lock) and lock.get("status") == "verifying" and lock.get("completed") == 1, lock)
    st, res = user_send(srv, "TIN-VERIFYING [[FAKE ok]]", mid="aa-verifying")
    ctx.check("verifying: tin người dùng không bị từ chối pmLocked", st == 200 and not res.get("pmLocked"), (st, res))

    ctx.check("PM pass -> plan đóng", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: plan_of(srv, pid).get("status") == "completed", 20, "plan completed")
    ctx.check("plan xong: không còn lock", lock_of(srv) is None, lock_of(srv))
    ctx.until(lambda: not srv.streams().get(pm, {}).get("isRunning"), 30, "PM nhả lượt đánh thức", fatal=False)
    st, res = user_send(srv, "tin sau khi xong [[FAKE ok]]", mid="aa-after")
    ctx.check("plan xong: tin người dùng gửi được lại", st == 200 and res.get("ok") is True and not res.get("pmLocked"), (st, res))
    srv.wait_turn_done(pm, timeout=30)
    sequential(srv, ctx)


def s_ab(ctx):
    """Đổi điều phối viên khi điều phối viên cũ đang chạy: dừng lượt cũ, prompt chuyển giao, điều phối viên mới đọc đúng nhật ký."""
    # Debounce dài: sau khi lượt cũ bị dừng, vòng đánh thức không chen vào trước lượt chuyển giao (chạy đua đã quan sát
    # được với debounce 200 ms, xem mục 8.23 AGENTS.md), nên sự kiện chưa ack chỉ đến điều phối viên mới qua pm_next_event.
    srv = ctx.server(pm_flag="slowwake=60", pm_env={"MUOP_PM_WAKE_DEBOUNCE_MS": "4000"})
    pm = srv.pm_conversation
    ctx.need("seed danh sách model", seed_models(srv))
    pid = new_plan(srv, [T(srv, "T1", fk("sleep=8", "ok")), T(srv, "T2", fk("sleep=40", "ok"), deps=["T1"])])
    # PM cũ nhận phong bì plan_approved, ack rồi giữ lượt 60 giây (slowwake)
    ctx.until(lambda: wake_envelopes(srv), 20, "PM cũ nhận phong bì đầu")
    ctx.until(lambda: srv.streams().get(pm, {}).get("isRunning"), 10, "PM cũ đang bận (lượt đánh thức giữ lượt)")
    ctx.until(lambda: n_ev(srv, "task_completed", "T1") == 1 and pstatus(srv, pid, "T2") == "running", 40,
              "T1 xong, T2 đang chạy trong lúc PM cũ bận")
    acked = cursor(srv)
    completed_seq = evs(srv, "task_completed", "T1")[0]["seq"]
    ctx.need("điều kiện: PM cũ đã ack phong bì đầu nhưng chưa nhận task_completed", 0 < acked < completed_seq, (acked, completed_seq))
    ctx.need("điều kiện: PM cũ vẫn đang chạy", bool(srv.streams().get(pm, {}).get("isRunning")))
    starts_before = len([r for r in srv.fake_log_records() if r.get("event") == "start" and r.get("sid") == pm])

    body = {"conversationId": pm, "model": PM2, "reason": "PM cũ hết quota", "clientMessageId": "ab-sw-1"}
    st, res = srv.post("/api/delegation/coordinator/switch", body, timeout=60)
    ctx.need("switch trả 200 ok", st == 200 and res.get("ok") is True, (st, res))
    ctx.check("phản hồi: conversationId=root, model mới, stopped=true, duplicate=false, plan đúng",
              res.get("conversationId") == pm and res.get("model") == PM2 and res.get("stopped") is True
              and res.get("duplicate") is False and (res.get("plan") or {}).get("planId") == pid, res)

    recs = ctx.until(lambda: takeovers(srv), 20, "điều phối viên mới nhận lượt chuyển giao")
    rec = recs[0]
    ctx.check("lượt cũ bị dừng (interrupted) trước lượt chuyển giao", any(
        r.get("event") == "turn_end" and r.get("outcome") == "interrupted" and r.get("envelope") for r in srv.fake_log_records()))
    ctx.check("prompt chuyển giao mang planId", rec["planId"] == pid, rec)
    ctx.check("prompt mang parentConversationId = root", rec["parent"] == pm, rec)
    ctx.check("prompt liệt kê đủ task T1, T2", set(rec["taskIds"]) >= {"T1", "T2"}, rec["taskIds"])
    ctx.check("prompt mang mốc ack hiện tại và from/to", rec["afterSeq"] == acked and rec["to"] == PM2
              and rec["from"].endswith("fake-pm"), (rec["afterSeq"], acked, rec["from"], rec["to"]))
    ctx.check("prompt đánh dấu task_completed là CHƯA ack", completed_seq in rec["unackedListed"], rec["unackedListed"])
    ctx.check("pm_next_event của điều phối viên mới (đúng parent, afterSeq=mốc ack) trả 200", rec["status"] == 200, rec)
    # Sự kiện chưa ack đến điều phối viên mới đúng MỘT lần: qua chính pm_next_event của lượt chuyển giao, hoặc qua
    # phong bì đánh thức nếu vòng đánh thức giao trước (hai đường chạy đua nhau, kết quả nào cũng hợp lệ).
    via_takeover = rec["seqs"].count(completed_seq)
    via_wake = sum(r["seqs"].count(completed_seq) for r in wake_envelopes(srv))
    ctx.info("task_completed của T1 đến điều phối viên mới qua", f"pm_next_event={via_takeover}, phong bì đánh thức={via_wake}")
    ctx.check("điều phối viên mới nhận sự kiện chưa ack đúng một lần, không nhận lại sự kiện đã ack",
              via_takeover + via_wake == 1 and all(seq > acked for seq in rec["seqs"]),
              (rec["seqs"], [r["seqs"] for r in wake_envelopes(srv)]))

    # model mới có hiệu lực trên tiến trình thật (cùng provider: đổi model dựng lại tiến trình)
    turns = fake_turns(srv, pm)
    last = [t for t in turns if t.get("takeover")]
    ctx.info("model của lượt chuyển giao theo log fake", [t.get("model") for t in last])
    ctx.known("lượt chuyển giao chạy bằng model mới (fake-pm2) khi điều phối viên cũ đang bận",
              bool(last) and last[-1].get("model") == "fake-pm2",
              "LỖI THẬT (server): điều phối viên cũ đang bận, sau khi dừng lượt thì lượt chuyển giao bị chèn (steer) vào "
              "chính tiến trình cũ (claude_session::lookup thấy session.is_busy() = true) nên chạy bằng model CŨ "
              f"{[t.get('model') for t in last]}, không respawn với model mới; sự kiện của lượt bị log là 'ngoài lượt'. "
              "Khi điều phối viên rảnh thì đổi model respawn đúng (xem phần 2 của ca này).")
    starts = [r for r in srv.fake_log_records() if r.get("event") == "start" and r.get("sid") == pm]
    ctx.info("số lần spawn tiến trình PM (trước/sau)", (starts_before, len(starts)))

    # nhật ký: coordinator_changed đúng một lần, không đánh thức
    changed = ctx.until(lambda: evs(srv, "coordinator_changed"), 10, "sự kiện coordinator_changed")
    ctx.check("đúng một coordinator_changed với from/to/reason", len(changed) == 1
              and changed[0]["payload"].get("to") == PM2 and changed[0]["payload"].get("reason") == "PM cũ hết quota"
              and changed[0]["payload"].get("from", "").endswith("fake-pm"), changed)
    ctx.check("coordinator_changed không đi vào phong bì đánh thức nào",
              all("coordinator_changed" not in r["kinds"] for r in wake_envelopes(srv)), wake_envelopes(srv))
    ctx.check("điều phối viên được lưu là model mới", srv.get(f"/api/conversation/model?id={pm}")[1].get("model") == PM2,
              srv.get(f"/api/conversation/model?id={pm}")[1])

    # lặp cùng clientMessageId: không dừng, không gửi lại
    n_tk = len(takeovers(srv))
    st, again = srv.post("/api/delegation/coordinator/switch", body, timeout=60)
    ctx.check("gửi lại cùng clientMessageId: duplicate=true, stopped=false", st == 200 and again.get("duplicate") is True
              and again.get("stopped") is False, (st, again))
    time.sleep(1)
    ctx.check("không có lượt chuyển giao thứ hai", len(takeovers(srv)) == n_tk and n_ev(srv, "coordinator_changed") == 1)

    # phần 2: điều phối viên đang rảnh -> đổi sang model thứ ba phải dựng lại tiến trình với model mới
    ctx.until(lambda: not srv.streams().get(pm, {}).get("isRunning"), 20, "điều phối viên rảnh sau lượt chuyển giao")
    starts_idle = len([r for r in srv.fake_log_records() if r.get("event") == "start" and r.get("sid") == pm])
    st, res3 = srv.post("/api/delegation/coordinator/switch",
                        {"conversationId": pm, "model": PM3, "clientMessageId": "ab-sw-2"}, timeout=60)
    ctx.check("điều phối viên rảnh: switch 200, stopped=false", st == 200 and res3.get("ok") is True
              and res3.get("stopped") is False and res3.get("model") == PM3, (st, res3))
    ctx.until(lambda: len(takeovers(srv)) == n_tk + 1, 20, "lượt chuyển giao thứ hai")
    second = takeovers(srv)[-1]
    ctx.check("lượt chuyển giao thứ hai: from=model trước, to=model mới, cùng planId/parent",
              second["from"].endswith("fake-pm2") and second["to"] == PM3 and second["planId"] == pid
              and second["parent"] == pm, second)
    ctx.check("điều phối viên rảnh: dựng lại tiến trình với model mới (fake-pm3)", any(
        r.get("event") == "turn" and r.get("takeover") and r.get("model") == "fake-pm3" for r in srv.fake_log_records())
        and len([r for r in srv.fake_log_records() if r.get("event") == "start" and r.get("sid") == pm]) == starts_idle + 1,
        (starts_idle, [t.get("model") for t in fake_turns(srv, pm) if t.get("takeover")]))
    ctx.check("hai coordinator_changed trong nhật ký, vẫn không đánh thức",
              n_ev(srv, "coordinator_changed") == 2
              and all("coordinator_changed" not in r["kinds"] for r in wake_envelopes(srv)))

    # worker con KHÔNG bị dừng
    ctx.check("worker T2 không bị dừng (vẫn running)", pstatus(srv, pid, "T2") == "running")
    child = ptask(plan_of(srv, pid), "T2").get("taskId")
    st, _ = srv.post("/api/delegation/cancel", {"taskId": child})
    ctx.check("dọn: hủy T2", st == 200)
    sequential(srv, ctx)


def s_ac(ctx):
    """Đổi điều phối viên: không có plan -> 409; model sai -> 400; plan đã đóng -> 409. Ca khác provider là KNOWN_GAP."""
    srv = ctx.server()
    pm = srv.pm_conversation
    ctx.need("seed danh sách model", seed_models(srv))
    url = "/api/delegation/coordinator/switch"
    st, res = srv.post(url, {"conversationId": pm, "model": PM2})
    ctx.check("không có kế hoạch: 409, ok=false, lời báo tiếng Việt",
              st == 409 and res.get("ok") is False and "kế hoạch PM" in str(res.get("error")), (st, res))
    st, res = srv.post(url, {"conversationId": f"khong-co-{pm}", "model": PM2})
    ctx.check("conversation lạ (không có plan): 409", st == 409, (st, res))
    for body, label in [({"conversationId": "", "model": PM2}, "conversationId rỗng"),
                        ({"conversationId": pm, "model": "  "}, "model rỗng")]:
        st, res = srv.post(url, body)
        ctx.check(f"{label}: 400", st == 400 and res.get("ok") is False, (st, res))

    pid = new_plan(srv, [T(srv, "T1", fk("ok"))], approve=False)
    for model, label in [("claude-cli:khong-ton-tai", "model không có trong danh sách"),
                         ("agy:gemini-x", "model agy không có trong danh sách")]:
        st, res = srv.post(url, {"conversationId": pm, "model": model})
        ctx.check(f"{label}: 400 và không đổi gì", st == 400 and res.get("ok") is False
                  and "danh sách model" in str(res.get("error")), (st, res))
    ctx.check("không có coordinator_changed sau các lần bị từ chối", n_ev(srv, "coordinator_changed") == 0)
    ctx.check("không có lượt chuyển giao nào", not takeovers(srv))

    srv.approve(pid)
    run_to_verify(srv, ctx, pid, timeout=60)
    ctx.check("PM pass", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: plan_of(srv, pid).get("status") == "completed", 20, "plan completed")
    st, res = srv.post(url, {"conversationId": pm, "model": PM2})
    ctx.check("plan đã kết thúc: 409", st == 409 and res.get("ok") is False, (st, res))
    ctx._add("KNOWN_GAP", "đổi điều phối viên sang provider khác (agy/codex)",
             "Không kiểm chứng được bằng CLI claude giả: nhánh handoff khác provider (thành viên chuỗi mới, "
             "parentConversationId của khối PM) chỉ có unit test trong delegation::coordinator và delegation::tests.")


# ================================================================ NHÓM 5b: trần quota 5h và delegate_quota

CODEX_WORKER = "codex:fake-codex"
QUOTA_MODELS = [
    {"model": WORKER, "enabled": True, "roleHint": "general", "maxConcurrent": 4},
    {"model": CODEX_WORKER, "enabled": True, "roleHint": "general", "maxConcurrent": 4},
]


def seed_claude_quota(srv, five_hour_used=None, weekly_used=40.0):
    """Ghi quota Claude giả vào `app_settings.claude_usage_state` của DB thử rồi khởi động lại server.
    Trạng thái limit nạp từ DB một lần khi dùng lần đầu (`limits_state`), nên phải dừng, ghi, chạy lại.
    `five_hour_used=None` = không có dữ liệu quota (cửa sổ rỗng). Server cô lập không có watcher quota nên số giả
    không bị ghi đè."""
    windows = []
    future = lambda hours: (datetime.utcfromtimestamp(time.time() + hours * 3600).replace(microsecond=0)
                            .isoformat() + "+00:00")
    if five_hour_used is not None:
        windows.append({"key": "five_hour", "label": "Phiên 5 giờ", "window": "5h",
                        "utilization": float(five_hour_used), "resetsAt": future(2),
                        "updatedAtMs": int(time.time() * 1000)})
        windows.append({"key": "seven_day", "label": "Tuần (tất cả model)", "window": "weekly",
                        "utilization": float(weekly_used), "resetsAt": future(72),
                        "updatedAtMs": int(time.time() * 1000)})
    state = {"windows": windows, "backoffUntilMs": 0, "lastError": "", "lastErrorAtMs": 0}
    srv.stop()
    path = db_path(srv)
    with closing(sqlite3.connect(path, timeout=10)) as db:
        db.execute("INSERT OR REPLACE INTO app_settings(key, value, updated_at) VALUES (?, ?, ?)",
                   ("claude_usage_state", json.dumps(state), "2026-12-24T00:00:00Z"))
        db.commit()
    srv.start()


def delegated_task_count(srv):
    with closing(sqlite3.connect(f"file:{db_path(srv)}?mode=ro", uri=True, timeout=5)) as db:
        return db.execute("SELECT COUNT(*) FROM delegated_tasks").fetchone()[0]


def delegated_task_rows(srv):
    with closing(sqlite3.connect(f"file:{db_path(srv)}?mode=ro", uri=True, timeout=5)) as db:
        return [{"taskId": r[0], "title": r[1], "assignedModel": r[2], "status": r[3]}
                for r in db.execute("SELECT task_id, title, assigned_model, status FROM delegated_tasks")]


def reject_plan(srv, plan_id):
    return srv.post("/api/delegation/plan/reject", {"planId": plan_id, "reason": "dọn"})


def quota_server(ctx, ceiling, **kw):
    srv = ctx.server(models=QUOTA_MODELS, coordinatorQuotaCeilingPct=ceiling, **kw)
    ctx.check("cài đặt lưu trần quota",
              srv.get("/api/delegation/models")[1].get("coordinatorQuotaCeilingPct") == ceiling,
              srv.get("/api/delegation/models")[1])
    return srv


def set_ceiling(srv, ceiling):
    srv.configure_delegation(models=QUOTA_MODELS, coordinatorQuotaCeilingPct=ceiling)


def s_ad(ctx):
    """Quota 5h còn lại tối thiểu: 0 = tắt; mức 20 + còn lại < 20% chặn model cùng CLI điều phối (409, không tạo task);
    còn 72% hoặc đúng 20% hoặc không có dữ liệu thì không chặn; CLI khác không bị chặn; task đang chạy không bị dừng."""
    srv = quota_server(ctx, 0)
    pm = srv.pm_conversation

    # ---- 1. mức 0 (tắt), còn lại 15%: giao việc cho Claude cùng CLI vẫn chạy bình thường
    seed_claude_quota(srv, 85)
    ctx.check("điều kiện: quota giả 5h còn lại 15% (đã dùng 85%) đọc được qua API",
              bool(srv.get("/api/quota/claude")[1].get("groups")), srv.get("/api/quota/claude")[1])
    pid1 = new_plan(srv, [T(srv, "T1", fk("sleep=6", "ok"))])
    ctx.check("mức 0 (tắt): task gán đúng model Claude cùng CLI điều phối",
              ptask(plan_of(srv, pid1), "T1").get("assignedModel") == WORKER, ptask(plan_of(srv, pid1), "T1"))
    ctx.until(lambda: pstatus(srv, pid1, "T1") == "running", 20, "T1 chạy dù quota còn 15% (mức tối thiểu 0 = tắt)")

    # ---- 2. bật mức tối thiểu 20 khi quota còn 15% và task đang chạy: chặn việc MỚI, không đụng việc đang chạy
    set_ceiling(srv, 20)
    ctx.check("mức tối thiểu 20 lưu được, không cần restart",
              srv.get("/api/delegation/models")[1].get("coordinatorQuotaCeilingPct") == 20)
    n_plan_tasks = len(plan_of(srv, pid1).get("tasks", []))
    st, res = add_task(srv, pid1, T(srv, "T2", fk("ok")))
    err = str(res.get("error", ""))
    ctx.check("pm_add_task chỉ định Claude bị từ chối 409, lỗi tiếng Việt nêu model, quota còn lại và mức tối thiểu",
              st == 409 and res.get("ok") is False and "bị chặn" in err and "quota 5h còn lại 15% < mức tối thiểu 20%" in err and WORKER in err,
              (st, res))
    ctx.check("add-task bị chặn không thêm task vào kế hoạch",
              len(plan_of(srv, pid1).get("tasks", [])) == n_plan_tasks and not ptask(plan_of(srv, pid1), "T2"))
    tasks_before = delegated_task_count(srv)
    st, res = srv.post("/api/delegation/start", {"parentConversationId": pm, "projectPath": srv.project,
                                                 "title": "t", "prompt": fk("ok"), "model": WORKER})
    ctx.check("delegate_start chỉ định Claude bị từ chối 409 (lỗi tiếng Việt), không tạo task",
              st == 409 and "bị chặn" in str(res.get("error", "")) and delegated_task_count(srv) == tasks_before, (st, res))
    ctx.check("task T1 đang chạy không bị trần dừng", pstatus(srv, pid1, "T1") in ("running", "completed")
              and n_ev(srv, "task_failed") == 0 and n_ev(srv, "task_cancelled") == 0, kinds_counter(srv))
    run_to_verify(srv, ctx, pid1, timeout=60)
    ctx.check("T1 (giao khi trần 0) hoàn tất bình thường dù quota còn 15%", n_ev(srv, "task_completed", "T1") == 1,
              kinds_counter(srv))
    ctx.check("PM pass", pm_report(srv, pid1, "pass")[0] == 200)
    ctx.until(lambda: plan_of(srv, pid1).get("status") == "completed", 20, "plan 1 completed")
    ctx.until(lambda: not srv.streams().get(pm, {}).get("isRunning"), 30, "PM nhả lượt", fatal=False)

    # ---- 3. mức 20, còn lại 15%: nộp kế hoạch chỉ định Claude bị chặn, không tạo gì
    seed_claude_quota(srv, 85)
    ctx.check("điều kiện: mức tối thiểu 20 giữ qua restart",
              srv.get("/api/delegation/models")[1].get("coordinatorQuotaCeilingPct") == 20)
    tasks_before = delegated_task_count(srv)
    st, res = srv.post("/api/delegation/plan", {
        "parentConversationId": pm, "projectPath": srv.project, "goal": "bị chặn", "assumptions": [],
        "verificationSteps": ["x"], "tasks": [T(srv, "T1", fk("ok"))]})
    err = str(res.get("error", ""))
    ctx.check("nộp kế hoạch chỉ định Claude bị từ chối 409, ok=false", st == 409 and res.get("ok") is False, (st, res))
    ctx.check("lỗi tiếng Việt nêu model, quota còn lại 15% và mức tối thiểu 20%",
              "bị chặn" in err and "quota 5h còn lại 15% < mức tối thiểu 20%" in err and WORKER in err, err)
    ctx.check("không tạo kế hoạch mới", (srv.plan() or {}).get("planId") == pid1, srv.plan())
    ctx.check("không tạo task nào", delegated_task_count(srv) == tasks_before, (tasks_before, delegated_task_count(srv)))
    # model để trống: điều phối viên bắt buộc tự chọn, server từ chối 400 và không tạo gì
    plan_before = (srv.plan() or {}).get("planId")
    st, res = srv.post("/api/delegation/plan", {
        "parentConversationId": pm, "projectPath": srv.project, "goal": "thiếu model", "assumptions": [],
        "verificationSteps": ["x"], "tasks": [T(srv, "T1", fk("ok"), model="")]})
    err = str(res.get("error") or res.get("message") or res)
    ctx.check("model để trống: nộp kế hoạch bị từ chối 400 (không tự chọn hộ)",
              st == 400 and res.get("ok") is False and "thiếu `model`" in err, (st, res))
    ctx.check("không tạo kế hoạch mới khi thiếu model", (srv.plan() or {}).get("planId") == plan_before, srv.plan())
    # model của CLI khác (codex) chỉ định rõ thì không bị chặn
    pid2 = new_plan(srv, [T(srv, "T1", fk("ok"), model=CODEX_WORKER)], approve=False)
    ctx.check("model Codex chỉ định rõ: giữ đúng model, không bị chặn",
              ptask(plan_of(srv, pid2), "T1").get("assignedModel") == CODEX_WORKER, ptask(plan_of(srv, pid2), "T1"))
    ctx.check("dọn: reject plan chờ duyệt", reject_plan(srv, pid2)[0] == 200)

    # ---- 4a. mức 20, còn đúng 20%: không chặn (chỉ chặn khi còn lại thấp hơn mức)
    seed_claude_quota(srv, 80)
    st, res = srv.post("/api/delegation/plan", {
        "parentConversationId": pm, "projectPath": srv.project, "goal": "đúng mức", "assumptions": [],
        "verificationSteps": ["x"], "tasks": [T(srv, "T1", fk("ok"))]})
    ctx.check("còn đúng 20% = mức tối thiểu 20%: không chặn (200)", st == 200 and res.get("ok"), (st, res))
    pid5 = res.get("planId")
    ctx.check("dọn: reject plan 5", reject_plan(srv, pid5)[0] == 200)

    # ---- 4b. mức 20, còn lại 72%: không chặn
    seed_claude_quota(srv, 28)
    st, res = srv.post("/api/delegation/plan", {
        "parentConversationId": pm, "projectPath": srv.project, "goal": "còn nhiều quota", "assumptions": [],
        "verificationSteps": ["x"], "tasks": [T(srv, "T1", fk("ok"))]})
    ctx.check("còn lại 72% >= mức tối thiểu 20%: nộp kế hoạch với Claude được (200)", st == 200 and res.get("ok"), (st, res))
    pid3 = res.get("planId")
    ctx.check("task gán đúng model Claude", ptask(plan_of(srv, pid3), "T1").get("assignedModel") == WORKER, plan_of(srv, pid3))
    ctx.check("dọn: reject plan 3", reject_plan(srv, pid3)[0] == 200)

    # ---- 5. mức 20, không có dữ liệu quota: không chặn
    seed_claude_quota(srv, None)
    st, res = srv.post("/api/delegation/plan", {
        "parentConversationId": pm, "projectPath": srv.project, "goal": "không có số", "assumptions": [],
        "verificationSteps": ["x"], "tasks": [T(srv, "T1", fk("ok"))]})
    ctx.check("không có dữ liệu quota: không chặn (200)", st == 200 and res.get("ok"), (st, res))
    pid4 = res.get("planId")
    ctx.check("task gán đúng model Claude", ptask(plan_of(srv, pid4), "T1").get("assignedModel") == WORKER)
    ctx.check("dọn: reject plan 4", reject_plan(srv, pid4)[0] == 200)
    sequential(srv, ctx)
    ctx._add("KNOWN_GAP", "trần quota với agy và Codex thật",
             "Chỉ seed được quota Claude (claude_usage_state) bằng CLI claude giả. Nhánh agy (bucket 5h theo họ model) "
             "và Codex (five_hour) của trần chỉ có unit test trong delegation::quota_guard; model codex: ở ca này chỉ "
             "là model thuộc CLI khác để chứng minh không bị chặn, không chạy worker thật.")


def mcp_stdio(srv, calls):
    """Chạy `muop-agent-server mcp` (stdio) với môi trường của server thử và trả danh sách phản hồi theo id."""
    import subprocess
    messages = [{"id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "pmtest", "version": "1"}}},
        {"method": "notifications/initialized"}, {"id": 2, "method": "tools/list"}]
    for n, (name, args) in enumerate(calls, start=3):
        messages.append({"id": n, "method": "tools/call", "params": {"name": name, "arguments": args}})
    stdin = "".join(json.dumps({"jsonrpc": "2.0", **m}) + "\n" for m in messages)
    run = subprocess.run([harness.server_binary(), "mcp"], env=srv.env(), cwd=srv.root, input=stdin,
                         capture_output=True, encoding="utf-8", timeout=60)
    out = {}
    for line in run.stdout.splitlines():
        try:
            r = json.loads(line)
        except ValueError:
            continue
        out[r.get("id")] = r
    return run.returncode, out


def s_ae(ctx):
    """GET /api/delegation/quota, tool MCP delegate_quota và khối <muop-pm-context> nhắc delegate_quota."""
    srv = quota_server(ctx, 20)
    pm = srv.pm_conversation
    seed_claude_quota(srv, 85, weekly_used=40.0)
    st, q = srv.get(f"/api/delegation/quota?conversationId={pm}")
    ctx.need("GET /api/delegation/quota trả 200, ok", st == 200 and q.get("ok") is True, (st, q))
    ctx.check("coordinatorModel và ceilingPct (mức tối thiểu) đúng", q.get("coordinatorModel") == "claude-cli:fake-pm"
              and q.get("ceilingPct") == 20, (q.get("coordinatorModel"), q.get("ceilingPct")))
    prov = {p["provider"]: p for p in q.get("providers", [])}
    cl = prov.get("claude-cli", {})
    ctx.check("provider claude-cli: remainingPct=15, fiveHour.usedPct=85/remainingPct=15, weekly.usedPct=40",
              (cl.get("fiveHour") or {}).get("usedPct") == 85 and (cl.get("fiveHour") or {}).get("remainingPct") == 15
              and cl.get("remainingPct") == 15 and (cl.get("weekly") or {}).get("usedPct") == 40, cl)
    ctx.check("claude-cli: dùng chung quota với điều phối viên và bị chặn vì còn lại < mức tối thiểu",
              cl.get("sharedWithCoordinator") is True and cl.get("blockedByCeiling") is True
              and "quota 5h còn lại 15% < mức tối thiểu 20%" in str(cl.get("reason")), cl)
    cx = prov.get("codex", {})
    ctx.check("provider codex: không dùng chung quota, không bị chặn, chưa có số 5h",
              cx.get("sharedWithCoordinator") is False and cx.get("blockedByCeiling") is False
              and cx.get("fiveHour") is None, cx)
    models = {m["model"]: m for m in q.get("models", [])}
    w, c = models.get(WORKER, {}), models.get(CODEX_WORKER, {})
    ctx.check("models: Claude không khả dụng kèm lý do quota còn lại", w.get("available") is False
              and "quota 5h còn lại 15%" in str(w.get("reason")) and "mức tối thiểu 20%" in str(w.get("reason")), w)
    ctx.check("models: Codex khả dụng, không có lý do", c.get("available") is True and not c.get("reason"), c)
    ctx.check("advice là danh sách có lời khuyên theo quota còn lại và cân bằng tải",
              any("còn lại 15% < mức tối thiểu 20%" in a for a in q.get("advice", [])) and any("cổng chặn" in a for a in q.get("advice", [])),
              q.get("advice"))
    ctx.check("không đọc từ CLI: server không gọi CLI claude để lấy quota",
              not [r for r in srv.fake_log_records() if r.get("event") == "turn" and "usage" in (r.get("prompt") or "")])

    # còn lại 72%: không chặn
    seed_claude_quota(srv, 28, weekly_used=40.0)
    q = srv.get(f"/api/delegation/quota?conversationId={pm}")[1]
    cl = {p["provider"]: p for p in q.get("providers", [])}.get("claude-cli", {})
    w = {m["model"]: m for m in q.get("models", [])}.get(WORKER, {})
    ctx.check("còn 72% >= mức tối thiểu: fiveHour.usedPct=28, remainingPct=72, không bị chặn, model khả dụng",
              (cl.get("fiveHour") or {}).get("usedPct") == 28 and cl.get("remainingPct") == 72
              and cl.get("blockedByCeiling") is False
              and w.get("available") is True, (cl, w))

    # conversation lạ không làm server lỗi
    st, q2 = srv.get("/api/delegation/quota?conversationId=khong-co")
    ctx.check("conversation lạ: vẫn 200 ok, coordinatorModel rỗng, không chặn", st == 200 and q2.get("ok") is True
              and not q2.get("coordinatorModel") and not any(p.get("blockedByCeiling") for p in q2.get("providers", [])),
              (st, q2))

    # MCP stdio: tools/list có delegate_quota, tools/call trả đúng số seed
    seed_claude_quota(srv, 85, weekly_used=40.0)
    rc, out = mcp_stdio(srv, [("delegate_quota", {"parentConversationId": pm})])
    ctx.check("MCP stdio thoát mã 0", rc == 0, rc)
    names = [t["name"] for t in (out.get(2, {}).get("result", {}).get("tools") or [])]
    ctx.check("tools/list có delegate_quota", "delegate_quota" in names, names)
    tool = next((t for t in out.get(2, {}).get("result", {}).get("tools", []) if t["name"] == "delegate_quota"), {})
    ctx.check("delegate_quota mô tả tiếng Việt, có tham số parentConversationId",
              bool(tool.get("description")) and "parentConversationId" in json.dumps(tool.get("inputSchema", {})), tool)
    call = out.get(3, {}).get("result", {})
    body = {}
    try:
        body = json.loads(((call.get("content") or [{}])[0]).get("text", "{}"))
    except ValueError:
        pass
    ctx.check("tools/call delegate_quota không lỗi và trả remainingPct=15 của claude-cli", call.get("isError") is False
              and next((p for p in body.get("providers", []) if p.get("provider") == "claude-cli"), {})
              .get("fiveHour", {}).get("remainingPct") == 15, call)

    # khối <muop-pm-context> gửi tới CLI giả nhắc delegate_quota và bảng priority ghi mức còn lại tối thiểu
    before = len(fake_turns(srv, pm))
    st, res = srv.post("/api/chat/send", {"prompt": "hỏi tiến độ [[FAKE ok]]", "projectPath": srv.project,
                                          "conversationId": pm, "agentName": "", "model": "claude-cli:fake-pm",
                                          "images": [], "pmMode": True, "clientMessageId": "ae-ctx"})
    ctx.need("gửi lượt PM mode", st == 200 and res.get("ok"), (st, res))
    srv.wait_turn_done(pm, timeout=30)
    turns = fake_turns(srv, pm)[before:]
    full = "\n".join(t.get("prompt_full", "") for t in turns)
    ctx.check("prompt tới CLI có khối <muop-pm-context>", "<muop-pm-context" in full, full[:300])
    ctx.check("khối PM nhắc tool delegate_quota", "delegate_quota" in full)
    ctx.check("khối PM là bản đầy đủ protocol 11", 'version="11"' in full, re.findall(r'<muop-pm-context[^>]*>', full))
    ctx.check("khối PM hướng dẫn xử lý quota_ceiling", "quota_ceiling" in full)
    ctx.check("khối PM bắt buộc tự chọn model cho từng task", "BẮT BUỘC: Model ID" in full and "để trống sẽ bị từ chối" in full)
    ctx.check("khối PM yêu cầu giải trình `Không dùng PM Mode vì:` trước khi tự làm", "Không dùng PM Mode vì:" in full)
    ctx.info("bảng priority trong khối PM có dòng quota còn lại", "quota 5h còn lại 15%" in full)
    ctx.check("bảng priority ghi model bị chặn do quota còn lại thấp", "quota 5h còn lại 15% < mức tối thiểu 20%" in full)
    ctx._add("KNOWN_GAP", "quota và lời khuyên khi chạy agy/Codex thật",
             "agy/Codex thật không chạy trong bộ cô lập; nhánh agy (bucket theo họ model) và Codex của delegate_quota "
             "chỉ có unit test trong delegation::quota_guard (quotaHint của rate_limit đã kiểm ở ca h, quota_ceiling ở ca af).")


def s_af(ctx):
    """Task kế hoạch bị chặn bởi mức quota 5h còn lại tối thiểu lúc khởi chạy: failed quota_ceiling, không tạo worker,
    không tự đổi model, T3 blocked, decision_required; hạ mức + replaces -> plan_closed pass; pha đối chứng mức 0."""
    srv = quota_server(ctx, 0)
    pm = srv.pm_conversation

    # Seed ĐẦU ca (mức 0): đã dùng 90% -> còn lại 10% (không restart giữa lúc worker đang chạy).
    seed_claude_quota(srv, 90, weekly_used=40.0)
    st, q = srv.get(f"/api/delegation/quota?conversationId={pm}")
    cl = next((p for p in q.get("providers", []) if p.get("provider") == "claude-cli"), {})
    ctx.need("điều kiện: quota giả 5h còn lại 10% (đã dùng 90%), mức tối thiểu 0",
             st == 200 and q.get("ceilingPct") == 0 and (cl.get("fiveHour") or {}).get("remainingPct") == 10, (st, q))

    # ---- Pha 1: T1 chạy sleep, bật mức 20 khi T1 đang running -> T2 bị chặn lúc khởi chạy
    pid = new_plan(srv, [
        T(srv, "T1", fk("sleep=5", "ok"), model=WORKER),
        T(srv, "T2", fk("ok"), deps=["T1"], model=WORKER),
        T(srv, "T3", fk("ok"), deps=["T2"], model=WORKER),
    ])
    ctx.check("điều kiện: T1, T2, T3 đều gán model Claude",
              all(ptask(plan_of(srv, pid), tid).get("assignedModel") == WORKER for tid in ("T1", "T2", "T3")),
              plan_of(srv, pid).get("tasks"))
    ctx.until(lambda: pstatus(srv, pid, "T1") == "running" and n_ev(srv, "task_started", "T1") >= 1
              and bool(ptask(plan_of(srv, pid), "T1").get("taskId")), 20, "T1 đang running và đã tạo worker")
    tasks_after_t1 = delegated_task_count(srv)
    ctx.check("điều kiện: mới có đúng 1 dòng delegated_tasks (T1)", tasks_after_t1 == 1, delegated_task_rows(srv))

    # Bật mức tối thiểu 20 bằng PUT settings (không restart) trong lúc T1 đang chạy
    set_ceiling(srv, 20)
    ctx.check("bật mức tối thiểu 20 khi T1 đang chạy (không restart)",
              srv.get("/api/delegation/models")[1].get("coordinatorQuotaCeilingPct") == 20
              and n_ev(srv, "task_completed", "T1") == 0,
              (srv.get("/api/delegation/models")[1].get("coordinatorQuotaCeilingPct"), kinds_counter(srv)))

    # Chờ T1 xong -> T2 dispatch bị chặn quota_ceiling -> T3 blocked -> decision_required
    ctx.until(lambda: n_ev(srv, "task_completed", "T1") >= 1 and n_ev(srv, "task_failed", "T2") >= 1
              and n_ev(srv, "decision_required") >= 1, 60, "T1 xong, T2 failed quota_ceiling và có decision_required")

    plan = plan_of(srv, pid)
    t1, t2, t3 = ptask(plan, "T1"), ptask(plan, "T2"), ptask(plan, "T3")
    ctx.check("T1 hoàn tất bình thường", t1.get("status") == "completed" and n_ev(srv, "task_failed", "T1") == 0, t1)
    t2_err = str(t2.get("error") or "")
    ctx.check("T2 failed với failureKind=quota_ceiling và lỗi tiếng Việt nêu còn lại 10% < mức tối thiểu 20%",
              t2.get("status") == "failed" and t2.get("failureKind") == "quota_ceiling"
              and "còn lại 10%" in t2_err and "mức tối thiểu 20%" in t2_err and WORKER in t2_err, t2)
    ctx.check("T2 không bị tự đổi model (giữ nguyên assignedModel đã gán)",
              t2.get("assignedModel") == WORKER and n_ev(srv, "task_fallback", "T2") == 0, t2)

    tf_list = evs(srv, "task_failed", "T2")
    ctx.need("đúng một sự kiện task_failed cho T2", len(tf_list) == 1, tf_list)
    tf_ev = tf_list[0]
    tf = tf_ev.get("payload") or {}
    tf_err = str(tf.get("error") or "")
    tf_hint = str(tf.get("quotaHint") or "")
    tf_opts = tf.get("options") or []
    tf_sugg = tf.get("suggestedModels") or []
    ctx.check("sự kiện task_failed: failureKind=quota_ceiling, lỗi nêu còn lại 10% và mức tối thiểu 20%",
              tf.get("failureKind") == "quota_ceiling" and "còn lại 10%" in tf_err and "mức tối thiểu 20%" in tf_err, tf)
    ctx.check("sự kiện task_failed: có quotaHint nêu còn lại 10% < mức tối thiểu 20% và hướng xử lý",
              "còn lại 10% < mức tối thiểu 20%" in tf_hint and "delegate_quota" in tf_hint and "pm_add_task" in tf_hint,
              tf_hint)
    ctx.check("sự kiện task_failed: options KHÔNG chứa resume và đủ replace/skip/cancel",
              "resume" not in tf_opts and {"replace", "skip", "cancel"} <= set(tf_opts), tf_opts)
    ctx.check("sự kiện task_failed: suggestedModels loại hết model claude-cli: và gợi ý CLI khác",
              all(not m.startswith("claude-cli:") for m in tf_sugg) and CODEX_WORKER in tf_sugg, tf_sugg)

    rows = delegated_task_rows(srv)
    ctx.check("không tạo worker cho T2: bảng delegated_tasks không có dòng cho T2, taskId/childConversationId rỗng, không task_started",
              delegated_task_count(srv) == tasks_after_t1
              and all(not r["title"].startswith("T2 ") for r in rows)
              and not t2.get("taskId") and not t2.get("childConversationId")
              and not tf_ev.get("taskId") and n_ev(srv, "task_started", "T2") == 0,
              (rows, t2, tf_ev.get("taskId")))

    ctx.check("T3 chuyển blocked và có sự kiện task_blocked",
              t3.get("status") == "blocked" and n_ev(srv, "task_blocked", "T3") >= 1, (t3, kinds_counter(srv)))
    dr_list = [e for e in evs(srv, "decision_required") if e.get("planId") == pid]
    dr_pending = (dr_list[-1].get("payload") or {}).get("pending") or [] if dr_list else []
    ctx.check("có decision_required liệt kê T2 (quota_ceiling) trong pending",
              len(dr_list) == 1
              and any(x.get("planTaskId") == "T2" and x.get("failureKind") == "quota_ceiling" for x in dr_pending),
              dr_list)
    ctx.check("kế hoạch không unresolved trước hạn",
              plan.get("status") == "executing" and n_ev(srv, "plan_closed") == 0,
              (plan.get("status"), kinds_counter(srv)))

    # Khi mức vẫn là 20, cố replaces bằng cùng CLI vẫn bị từ chối 409
    st_blk, res_blk = add_task(srv, pid, T(srv, "T2x", fk("ok"), model=WORKER), replaces="T2")
    ctx.check("mức vẫn 20: pm_add_task replaces cùng CLI Claude bị từ chối 409",
              st_blk == 409 and res_blk.get("ok") is False and "bị chặn" in str(res_blk.get("error")), (st_blk, res_blk))

    # Mô phỏng điều phối viên: hạ mức về 0 rồi thay T2 bằng T2b qua pm_add_task(replaces)
    set_ceiling(srv, 0)
    st_rep, res_rep = add_task(srv, pid, T(srv, "T2b", fk("ok"), model=WORKER), replaces="T2")
    ctx.check("hạ mức về 0 và pm_add_task(replaces=T2) trả 200", st_rep == 200 and res_rep.get("ok"), (st_rep, res_rep))
    run_to_verify(srv, ctx, pid, timeout=60)
    plan = plan_of(srv, pid)
    ctx.check("T2 cũ thành superseded, phụ thuộc T3 chuyển sang T2b",
              ptask(plan, "T2").get("status") == "superseded"
              and "T2b" in ptask(plan, "T3").get("dependsOn", [])
              and "T2" not in ptask(plan, "T3").get("dependsOn", []),
              (ptask(plan, "T2"), ptask(plan, "T3")))
    sup = evs(srv, "task_superseded", "T2")
    ctx.check("có task_superseded cho T2 trỏ sang T2b",
              len(sup) == 1 and (sup[0].get("payload") or {}).get("replacementPlanTaskId") == "T2b", sup)
    ctx.check("T2b và T3 đều completed",
              ptask(plan, "T2b").get("status") == "completed" and ptask(plan, "T3").get("status") == "completed",
              (ptask(plan, "T2b").get("status"), ptask(plan, "T3").get("status")))
    ctx.check("PM báo pass đóng kế hoạch 1", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: any(e.get("planId") == pid for e in evs(srv, "plan_closed")), 20, "plan 1 closed")
    closed1 = [e for e in evs(srv, "plan_closed") if e.get("planId") == pid][-1]
    ctx.check("plan 1 đóng plan_closed verdict=pass, status=completed",
              (closed1.get("payload") or {}).get("verdict") == "pass" and plan_of(srv, pid).get("status") == "completed",
              (closed1, plan_of(srv, pid).get("status")))
    ctx.until(lambda: not srv.streams().get(pm, {}).get("isRunning"), 30, "PM nhả lượt sau plan 1", fatal=False)

    # ---- Pha 2 (đối chứng): mức 0 từ đầu, quota vẫn còn 10% -> T2 chạy đúng model đã gán (không bị đổi)
    q2 = srv.get(f"/api/delegation/quota?conversationId={pm}")[1]
    cl2 = next((p for p in q2.get("providers", []) if p.get("provider") == "claude-cli"), {})
    ctx.check("đối chứng: quota vẫn còn 10%, mức tối thiểu 0, không bị chặn",
              q2.get("ceilingPct") == 0 and (cl2.get("fiveHour") or {}).get("remainingPct") == 10
              and cl2.get("blockedByCeiling") is False, (q2.get("ceilingPct"), cl2))
    pid2 = new_plan(srv, [
        T(srv, "T1", fk("ok"), model=WORKER),
        T(srv, "T2", fk("ok"), deps=["T1"], model=WORKER),
        T(srv, "T3", fk("ok"), deps=["T2"], model=WORKER),
    ])
    run_to_verify(srv, ctx, pid2, timeout=60)
    plan2 = plan_of(srv, pid2)
    t2_ctrl = ptask(plan2, "T2")
    rows2 = {r["taskId"]: r for r in delegated_task_rows(srv)}
    ctx.check("đối chứng mức 0: T1, T2, T3 đều completed",
              all(ptask(plan2, tid).get("status") == "completed" for tid in ("T1", "T2", "T3")),
              [(t["id"], t["status"]) for t in plan2.get("tasks", [])])
    ctx.check("đối chứng mức 0: T2 chạy bằng đúng model đã gán (không bị đổi), có dòng delegated_tasks thật",
              t2_ctrl.get("assignedModel") == WORKER and bool(t2_ctrl.get("taskId"))
              and rows2.get(t2_ctrl.get("taskId"), {}).get("assignedModel") == WORKER,
              (t2_ctrl, rows2.get(t2_ctrl.get("taskId"))))
    pid2_errs = [e for e in srv.events() if e.get("planId") == pid2 and e["kind"] in ("task_failed", "task_fallback")]
    ctx.check("đối chứng mức 0: không có task_failed hay task_fallback", not pid2_errs, pid2_errs)
    ctx.check("đối chứng mức 0: PM báo pass đóng kế hoạch 2", pm_report(srv, pid2, "pass")[0] == 200)
    ctx.until(lambda: any(e.get("planId") == pid2 for e in evs(srv, "plan_closed")), 20, "plan 2 closed")
    closed2 = [e for e in evs(srv, "plan_closed") if e.get("planId") == pid2][-1]
    ctx.check("đối chứng mức 0: plan_closed verdict=pass",
              (closed2.get("payload") or {}).get("verdict") == "pass" and plan_of(srv, pid2).get("status") == "completed",
              (closed2, plan_of(srv, pid2).get("status")))
    sequential(srv, ctx)
    ctx.info("phạm vi cô lập",
             "Ca af dùng CLI claude giả nên pha phục hồi hạ mức về 0 rồi replaces; thay sang worker thật của CLI khác "
             "(agy/codex) không chạy được trong bộ cô lập (xem KNOWN_GAP ở ad/ae).")


def s_ag(ctx):
    """Vòng tester báo lỗi rồi test lại: tester failed (test_failed, recommendations, fixHint, options có resume),
    prompt worker tester chứa quy tắc không sửa mã nguồn sản xuất, T-doc blocked, decision_required;
    PM thêm T-fix rồi T-retest (dependsOn T-fix, replaces T-test) -> T-retest sau T-fix, T-doc sau T-retest,
    plan_closed pass; pha đối chứng delegate_reply tester cũ chạy lại tới task_completed."""
    srv = ctx.server()
    pm = srv.pm_conversation
    issue = "src/calc.rs:12 expected 4 got 5"
    rec1 = "Sửa hàm add trong src/calc.rs"
    rec2 = "Giao coder sửa rồi chạy lại test"
    checks_ok = "cargo test: 12 passed"

    # ---- Pha 1: T-impl (coder) -> T-test (tester, testfail) -> T-doc (dependsOn T-test)
    pid = new_plan(srv, [
        T(srv, "T-impl", fk("files=src/calc.rs", "ok"), role="coder", scopeFiles=["src/calc.rs"]),
        T(srv, "T-test", fk(f"testfail issue={issue} recommend={rec1}|{rec2}"),
          deps=["T-impl"], role="tester", scopeFiles=["tests/calc_test.rs"]),
        T(srv, "T-doc", fk("ok"), deps=["T-test"], role="docs", scopeFiles=["README.md"]),
    ])
    ctx.until(lambda: n_ev(srv, "task_completed", "T-impl") >= 1
              and n_ev(srv, "task_failed", "T-test") >= 1
              and any(e.get("planId") == pid for e in evs(srv, "decision_required")),
              90, "T-impl xong, T-test failed test_failed và có decision_required")

    plan = plan_of(srv, pid)
    t_impl, t_test, t_doc = ptask(plan, "T-impl"), ptask(plan, "T-test"), ptask(plan, "T-doc")
    ctx.check("T-impl completed và đã ghi file src/calc.rs",
              t_impl.get("status") == "completed"
              and os.path.isfile(os.path.join(srv.project, "src", "calc.rs")), t_impl)
    ctx.check("T-test failed với failureKind=test_failed",
              t_test.get("status") == "failed" and t_test.get("failureKind") == "test_failed", t_test)

    tf_list = evs(srv, "task_failed", "T-test")
    ctx.need("đúng một sự kiện task_failed cho T-test", len(tf_list) == 1, tf_list)
    tf = tf_list[0].get("payload") or {}
    tf_recs = tf.get("recommendations") or []
    tf_hint = str(tf.get("fixHint") or "")
    tf_opts = tf.get("options") or []
    ctx.check("task_failed: failureKind=test_failed, reportParsed=true, lỗi mang nội dung issue",
              tf.get("failureKind") == "test_failed" and tf.get("reportParsed") is True
              and (tf.get("report") or {}).get("status") == "failed"
              and issue in str(tf.get("error") or ""), tf)
    ctx.check("task_failed: recommendations khớp đúng nội dung tester báo",
              tf_recs == [rec1, rec2] and (tf.get("report") or {}).get("recommendations") == [rec1, rec2],
              (tf_recs, (tf.get("report") or {}).get("recommendations")))
    ctx.check("task_failed: có fixHint hướng dẫn tạo task sửa và giao lại test",
              bool(tf_hint) and "pm_add_task" in tf_hint and "replaces" in tf_hint and "delegate_reply" in tf_hint,
              tf_hint)
    ctx.check("task_failed: options CÓ resume và đủ replace/skip/cancel",
              "resume" in tf_opts and {"resume", "replace", "skip", "cancel"} <= set(tf_opts), tf_opts)

    test_turns = fake_turns(srv, t_test.get("childConversationId"))
    impl_turns = fake_turns(srv, t_impl.get("childConversationId"))
    test_prompt = "\n".join(r.get("prompt_full") or "" for r in test_turns)
    impl_prompt = "\n".join(r.get("prompt_full") or "" for r in impl_turns)
    ctx.check("prompt gửi tới worker T-test chứa quy tắc 'KHÔNG sửa mã nguồn sản xuất' và recommendations",
              "KHÔNG sửa mã nguồn sản xuất" in test_prompt and "recommendations" in test_prompt, test_prompt[:400])
    ctx.check("prompt gửi tới worker T-impl (coder) KHÔNG chèn quy tắc tester",
              bool(impl_prompt) and "KHÔNG sửa mã nguồn sản xuất" not in impl_prompt, impl_prompt[:300])

    ctx.check("T-doc blocked vì phụ thuộc T-test và chưa từng khởi chạy",
              t_doc.get("status") == "blocked" and n_ev(srv, "task_blocked", "T-doc") >= 1
              and n_ev(srv, "task_started", "T-doc") == 0, (t_doc, kinds_counter(srv)))
    dr_list = [e for e in evs(srv, "decision_required") if e.get("planId") == pid]
    dr_pending = (dr_list[-1].get("payload") or {}).get("pending") or [] if dr_list else []
    ctx.check("có decision_required liệt kê T-test (test_failed) trong pending",
              len(dr_list) == 1
              and any(x.get("planTaskId") == "T-test" and x.get("failureKind") == "test_failed" for x in dr_pending),
              dr_list)

    # Mô phỏng PM: tạo T-fix (coder, sleep để T-retest phải chờ phụ thuộc) rồi T-retest (tester, dependsOn T-fix, replaces T-test)
    st_fix, res_fix = add_task(srv, pid, T(srv, "T-fix", fk("sleep=1.5", "files=src/calc.rs", "ok"),
                                           role="coder", scopeFiles=["src/calc.rs"]))
    ctx.check("pm_add_task T-fix (coder) trả 200", st_fix == 200 and res_fix.get("ok"), (st_fix, res_fix))
    st_ret, res_ret = add_task(srv, pid, T(srv, "T-retest", fk(f"testok checks={checks_ok}"),
                                           deps=["T-fix"], role="tester", scopeFiles=["tests/calc_test.rs"]),
                               replaces="T-test")
    ctx.check("pm_add_task T-retest (tester, dependsOn T-fix, replaces T-test) trả 200",
              st_ret == 200 and res_ret.get("ok"), (st_ret, res_ret))

    run_to_verify(srv, ctx, pid, timeout=90)
    plan = plan_of(srv, pid)
    t_fix, t_retest = ptask(plan, "T-fix"), ptask(plan, "T-retest")
    ctx.check("T-test chuyển superseded, task_superseded trỏ sang T-retest",
              ptask(plan, "T-test").get("status") == "superseded"
              and len(evs(srv, "task_superseded", "T-test")) == 1
              and (evs(srv, "task_superseded", "T-test")[0].get("payload") or {}).get("replacementPlanTaskId") == "T-retest",
              (ptask(plan, "T-test"), evs(srv, "task_superseded", "T-test")))
    ctx.check("T-doc chuyển dependsOn sang T-retest (không còn T-test)",
              "T-retest" in ptask(plan, "T-doc").get("dependsOn", [])
              and "T-test" not in ptask(plan, "T-doc").get("dependsOn", []),
              ptask(plan, "T-doc").get("dependsOn"))
    ctx.check("T-fix, T-retest và T-doc đều completed",
              t_fix.get("status") == "completed" and t_retest.get("status") == "completed"
              and ptask(plan, "T-doc").get("status") == "completed",
              [(t["id"], t["status"]) for t in plan.get("tasks", [])])

    retest_prompt = "\n".join(r.get("prompt_full") or "" for r in fake_turns(srv, t_retest.get("childConversationId")))
    ctx.check("prompt gửi tới worker T-retest cũng chứa quy tắc 'KHÔNG sửa mã nguồn sản xuất'",
              "KHÔNG sửa mã nguồn sản xuất" in retest_prompt, retest_prompt[:300])
    retest_done_evs = evs(srv, "task_completed", "T-retest")
    retest_rep = ((retest_done_evs[0].get("payload") or {}).get("report") or {}) if retest_done_evs else {}
    ctx.check("T-retest báo done kèm checks trong task_completed",
              len(retest_done_evs) == 1 and retest_rep.get("status") == "done"
              and checks_ok in (retest_rep.get("checks") or []), retest_rep)

    fix_done_ev = evs(srv, "task_completed", "T-fix")[0]
    retest_start_ev = evs(srv, "task_started", "T-retest")[0]
    retest_done_ev = retest_done_evs[0]
    doc_start_ev = evs(srv, "task_started", "T-doc")[0]
    ctx.check("T-retest chỉ bắt đầu SAU khi T-fix completed (theo seq và thời điểm sự kiện)",
              fix_done_ev["seq"] < retest_start_ev["seq"]
              and parse_ts(fix_done_ev["createdAt"]) <= parse_ts(retest_start_ev["createdAt"]),
              (fix_done_ev["seq"], fix_done_ev["createdAt"], retest_start_ev["seq"], retest_start_ev["createdAt"]))
    ctx.check("T-doc chỉ bắt đầu SAU khi T-retest completed (theo seq và thời điểm sự kiện)",
              retest_done_ev["seq"] < doc_start_ev["seq"]
              and parse_ts(retest_done_ev["createdAt"]) <= parse_ts(doc_start_ev["createdAt"]),
              (retest_done_ev["seq"], retest_done_ev["createdAt"], doc_start_ev["seq"], doc_start_ev["createdAt"]))

    iv_fix = worker_intervals(srv, {t_fix.get("childConversationId")})
    iv_retest = worker_intervals(srv, {t_retest.get("childConversationId")})
    iv_doc = worker_intervals(srv, {ptask(plan, "T-doc").get("childConversationId")})
    ctx.check("khoảng chạy thật trong fake_claude: T-retest sau T-fix, T-doc sau T-retest",
              len(iv_fix) == len(iv_retest) == len(iv_doc) == 1
              and iv_fix[0]["end"] is not None and iv_retest[0]["end"] is not None
              and iv_retest[0]["start"] >= iv_fix[0]["end"]
              and iv_doc[0]["start"] >= iv_retest[0]["end"],
              (iv_fix, iv_retest, iv_doc))

    st_rep, res_rep = pm_report(srv, pid, "pass", "đã sửa và kiểm tra lại đạt")
    ctx.check("PM báo pass đóng kế hoạch 1", st_rep == 200 and res_rep.get("ok"), (st_rep, res_rep))
    ctx.until(lambda: any(e.get("planId") == pid for e in evs(srv, "plan_closed")), 20, "plan 1 closed")
    closed1 = [e for e in evs(srv, "plan_closed") if e.get("planId") == pid][-1]
    ctx.check("kế hoạch 1 đóng plan_closed verdict=pass, status=completed",
              (closed1.get("payload") or {}).get("verdict") == "pass" and plan_of(srv, pid).get("status") == "completed",
              (closed1, plan_of(srv, pid).get("status")))
    ctx.until(lambda: not srv.streams().get(pm, {}).get("isRunning"), 30, "PM nhả lượt sau plan 1", fatal=False)
    pm_prompts = [r.get("prompt_full") or "" for r in fake_turns(srv, pm)]
    ctx.check("khối <muop-pm-context> gửi tới PM hướng dẫn xử lý test_failed",
              any("<muop-pm-context" in p and "test_failed" in p and "recommendations" in p for p in pm_prompts),
              [p[:200] for p in pm_prompts])

    # ---- Pha 2 (đối chứng): delegate_reply chạy lại chính tester cũ với [[FAKE testok]] -> task_completed
    pid2 = new_plan(srv, [
        T(srv, "T-test2", fk(f"testfail issue={issue} recommend={rec1}"),
          role="tester", scopeFiles=["tests/calc_test.rs"]),
        T(srv, "T-doc2", fk("ok"), deps=["T-test2"], role="docs"),
    ])
    ctx.until(lambda: n_ev(srv, "task_failed", "T-test2") >= 1
              and any(e.get("planId") == pid2 for e in evs(srv, "decision_required")),
              90, "pha đối chứng: T-test2 failed test_failed và decision_required")
    t_test2 = ptask(plan_of(srv, pid2), "T-test2")
    tf2 = evs(srv, "task_failed", "T-test2")[0].get("payload") or {}
    ctx.check("đối chứng delegate_reply: T-test2 failed test_failed, có recommendations/fixHint và options có resume",
              t_test2.get("status") == "failed" and t_test2.get("failureKind") == "test_failed"
              and tf2.get("recommendations") == [rec1] and bool(tf2.get("fixHint"))
              and "resume" in (tf2.get("options") or [])
              and pstatus(srv, pid2, "T-doc2") == "blocked", (t_test2, tf2))

    st_r, res_r = reply(srv, t_test2["taskId"], fk(f"testok checks={checks_ok}"))
    ctx.check("đối chứng delegate_reply: gọi lại tester cũ với [[FAKE testok]] trả 200",
              st_r == 200 and res_r.get("ok"), (st_r, res_r))
    run_to_verify(srv, ctx, pid2, timeout=60)
    ts2 = evs(srv, "task_started", "T-test2")
    tc2 = evs(srv, "task_completed", "T-test2")
    tc2_rep = ((tc2[0].get("payload") or {}).get("report") or {}) if tc2 else {}
    ctx.check("đối chứng delegate_reply: T-test2 có task_started lần hai (retriesUsed=1) và task_completed status=done kèm checks",
              len(ts2) == 2 and (ts2[-1].get("payload") or {}).get("retriesUsed") == 1
              and len(tc2) == 1 and tc2_rep.get("status") == "done" and checks_ok in (tc2_rep.get("checks") or []),
              (ts2, tc2_rep))
    ctx.check("đối chứng delegate_reply: T-test2 và T-doc2 đều completed",
              pstatus(srv, pid2, "T-test2") == "completed" and pstatus(srv, pid2, "T-doc2") == "completed",
              (pstatus(srv, pid2, "T-test2"), pstatus(srv, pid2, "T-doc2")))
    ctx.check("đối chứng delegate_reply: PM pass đóng kế hoạch 2", pm_report(srv, pid2, "pass")[0] == 200)
    ctx.until(lambda: any(e.get("planId") == pid2 for e in evs(srv, "plan_closed")), 20, "plan 2 closed")
    closed2 = [e for e in evs(srv, "plan_closed") if e.get("planId") == pid2][-1]
    ctx.check("đối chứng delegate_reply: plan_closed verdict=pass",
              (closed2.get("payload") or {}).get("verdict") == "pass" and plan_of(srv, pid2).get("status") == "completed",
              (closed2, plan_of(srv, pid2).get("status")))
    sequential(srv, ctx)
    ctx._add("KNOWN_GAP", "vòng tester với agy/Codex/model thật và giao diện Flutter",
             "Bộ cô lập dùng CLI claude giả và kịch bản mô phỏng PM gọi REST (pm_add_task/delegate_reply); "
             "không kiểm chứng được agy/Codex thật, việc model tester thật tuân thủ quy tắc không sửa mã sản xuất và "
             "điền recommendations chất lượng, việc model PM thật tự tạo task sửa rồi test lại, hay hiển thị "
             "recommendations/fixHint trên giao diện Flutter.")


# ================================================================ danh sách

# ================================================================ NHÓM 5c: sửa kế hoạch đang chờ duyệt


def edit_file(srv):
    return os.path.join(srv.home, ".fake_claude", "plan_edit.json")


def plan_view(plan):
    """Ảnh chụp các trường người dùng/điều phối viên có thể đổi: dùng để so sánh trước/sau lệnh bị từ chối."""
    return json.dumps({k: plan.get(k) for k in ("status", "goal", "assumptions", "verificationSteps", "revision",
                                                "revisionRequested")}
                      | {"tasks": [{k: t.get(k) for k in ("id", "title", "prompt", "dependsOn", "status", "assignedModel",
                                                          "requestedModel", "userNote", "noteStatus", "coordinatorReply")}
                                   for t in plan.get("tasks", [])]}, sort_keys=True, ensure_ascii=False)


def worker_turn_count(srv):
    pm = srv.pm_conversation
    return len([r for r in fake_turns(srv) if r.get("sid") != pm])


def s_ah(ctx):
    """Sửa kế hoạch chờ duyệt: ghi chú theo bước + yêu cầu sửa -> điều phối viên giả được đánh thức và sửa tại chỗ
    (sửa/thêm/xóa task + replies); plan giữ pending_approval, revision tăng, không plan mới, không task chạy trước khi duyệt;
    các nhánh lỗi không đổi dữ liệu; duyệt xong chạy các task đã sửa đến plan_closed pass."""
    srv = quota_server(ctx, 0, pm_flag="editplan", pm_env={"MUOP_PM_WAKE_DEBOUNCE_MS": "300"})
    pm = srv.pm_conversation
    os.makedirs(os.path.dirname(edit_file(srv)), exist_ok=True)
    note_url, rev_url, edit_url = ("/api/delegation/plan/task-note", "/api/delegation/plan/request-revision",
                                   "/api/delegation/plan/edit")

    # ---- 1. nộp plan 3 task, giữ pending_approval
    pid = new_plan(srv, [T(srv, "T1", fk("ok")), T(srv, "T2", fk("ok"), deps=["T1"]),
                         T(srv, "T4", fk("ok"), deps=["T1"])], approve=False)
    plan = plan_of(srv, pid)
    ctx.check("điều kiện: plan pending_approval, revision 0, 3 task, chưa ghi chú",
              plan.get("status") == "pending_approval" and plan.get("revision") == 0
              and [t["id"] for t in plan["tasks"]] == ["T1", "T2", "T4"]
              and all(not t.get("userNote") and not t.get("noteStatus") for t in plan["tasks"]), plan)
    workers_before = worker_turn_count(srv)

    # ---- 2. ghi chú và yêu cầu sửa
    st, res = srv.post(rev_url, {"planId": pid})
    ctx.check("request-revision không có ghi chú và không có generalNote: 400, ok=false, không có sự kiện",
              st == 400 and res.get("ok") is False and "ghi chú" in str(res.get("error")) and n_ev(srv, "plan_revision_requested") == 0,
              (st, res))
    st, res = srv.post(note_url, {"planId": pid, "planTaskId": "T9", "note": "x"})
    ctx.check("task-note cho task không có: 404", st == 404 and res.get("ok") is False, (st, res))
    NOTE = "Thêm bước kiểm tra lại đầu ra"
    st, res = srv.post(note_url, {"planId": pid, "planTaskId": "T2", "note": NOTE})
    t2 = ptask(res.get("plan") or {}, "T2")
    ctx.check("task-note T2: 200, userNote lưu đúng, noteStatus=open, chưa có sự kiện",
              st == 200 and t2.get("userNote") == NOTE and t2.get("noteStatus") == "open"
              and n_ev(srv, "plan_revision_requested") == 0, (st, t2))
    ctx.check("ghi chú được lưu bền (GET plan)", ptask(plan_of(srv, pid), "T2").get("userNote") == NOTE)

    GENERAL = "Nhớ kiểm tra lại toàn bộ"
    body = {"planId": pid, "tasks": [
        {"id": "T2", "title": "T2 đã sửa", "prompt": fk("ok"), "dependsOn": ["T1"]},
        {"id": "T3", "title": "T3 mới", "prompt": fk("ok"), "dependsOn": ["T2"]}],
        "removeTaskIds": ["T4"], "goal": "Mục tiêu đã sửa",
        "replies": [{"planTaskId": "T2", "reply": "Đã thêm T3 kiểm tra lại đầu ra của T2"}]}
    with open(edit_file(srv), "w", encoding="utf-8") as f:
        json.dump(body, f)
    st, res = srv.post(rev_url, {"planId": pid, "generalNote": GENERAL})
    ctx.check("request-revision: 200 và revisionRequested=true", st == 200 and (res.get("plan") or {}).get("revisionRequested") is True,
              (st, res))
    req_ev = evs(srv, "plan_revision_requested")
    ctx.check("đúng một sự kiện plan_revision_requested", len(req_ev) == 1, kinds_counter(srv))
    pl = (req_ev[0].get("payload") if req_ev else {}) or {}
    ctx.check("payload mang đúng ghi chú của T2, ghi chú chung và revision hiện tại",
              pl.get("generalNote") == GENERAL and pl.get("revision") == 0
              and [(n.get("planTaskId"), n.get("note")) for n in pl.get("notes", [])] == [("T2", NOTE)], pl)

    # ---- 3. điều phối viên giả được đánh thức và sửa
    rec = ctx.until(lambda: next((r for r in wake_envelopes(srv) if "plan_revision_requested" in r["kinds"]), None),
                    30, "điều phối viên giả nhận phong bì plan_revision_requested")
    ctx.check("phong bì đánh thức mang plan_revision_requested", "plan_revision_requested" in rec["kinds"], rec)
    edit = ctx.until(lambda: next((r for r in wake_envelopes(srv) if r.get("edit")), None), 30,
                     "điều phối viên giả gọi edit")["edit"]
    wake_prompts = [r.get("prompt_full") or "" for r in fake_turns(srv, pm) if r.get("envelope")]
    ctx.check("lượt đánh thức tới CLI mang khối <muop-pm-context> nhắc tool pm_edit_plan và sự kiện plan_revision_requested",
              any("<muop-pm-context" in p and "pm_edit_plan" in p and "plan_revision_requested" in p for p in wake_prompts),
              [p[:200] for p in wake_prompts])
    ctx.check("điều phối viên giả nhận đúng ghi chú và ghi chú chung (từ phong bì)",
              edit.get("generalNote") == GENERAL and (edit.get("requestedNotes") or [{}])[0].get("note") == NOTE, edit)
    ctx.check("edit trả 200, ok, revision=1", edit.get("status") == 200 and edit.get("ok") is True and edit.get("revision") == 1, edit)
    ctx.until(lambda: n_ev(srv, "plan_revised") == 1, 15, "có sự kiện plan_revised")
    ctx.until(lambda: not srv.streams().get(pm, {}).get("isRunning"), 30, "PM nhả lượt", fatal=False)

    plan = plan_of(srv, pid)
    t = {x["id"]: x for x in plan["tasks"]}
    ctx.check("plan vẫn pending_approval, revision=1, revisionRequested=false",
              plan.get("status") == "pending_approval" and plan.get("revision") == 1
              and plan.get("revisionRequested") is False, plan_view(plan))
    ctx.check("mục tiêu được sửa; task: T2 sửa, T3 thêm, T4 xóa",
              plan.get("goal") == "Mục tiêu đã sửa" and sorted(t) == ["T1", "T2", "T3"]
              and t["T2"]["title"] == "T2 đã sửa" and t["T3"]["dependsOn"] == ["T2"], plan_view(plan))
    ctx.check("ghi chú T2: noteStatus=addressed, coordinatorReply đúng, userNote giữ nguyên",
              t["T2"].get("noteStatus") == "addressed" and "Đã thêm T3" in t["T2"].get("coordinatorReply", "")
              and t["T2"].get("userNote") == NOTE, t["T2"])
    ctx.check("không tạo plan mới (plan hiện tại vẫn là plan cũ)", (srv.plan() or {}).get("planId") == pid, srv.plan())
    ctx.check("không task nào chạy trước khi duyệt: trạng thái planned/queued, không lượt worker, không task_started",
              all(x["status"] in ("planned", "queued") for x in plan["tasks"])
              and worker_turn_count(srv) == workers_before and n_ev(srv, "task_started") == 0,
              (workers_before, worker_turn_count(srv), kinds_counter(srv)))
    revised = (evs(srv, "plan_revised")[0].get("payload") or {}) if evs(srv, "plan_revised") else {}
    ctx.check("plan_revised ghi revision=1 và danh sách thay đổi (goal, task:T2, task+:T3, task-:T4, reply:T2)",
              revised.get("revision") == 1 and {"goal", "task:T2", "task+:T3", "task-:T4", "reply:T2"} <= set(revised.get("changed", [])),
              revised)
    ctx.check("điều phối viên không bị khóa chat khi plan chờ duyệt (lock rỗng)", lock_of(srv) is None, lock_of(srv))

    # ---- 4. nhánh lỗi: dữ liệu không đổi
    def rejected(label, body, codes, expect=""):
        before, ev_before = plan_view(plan_of(srv, pid)), len(srv.events())
        st, res = srv.post(edit_url, body)
        after = plan_view(plan_of(srv, pid))
        ctx.check(f"{label}: bị từ chối ({'/'.join(map(str, codes))}), ok=false"
                  + (f", lỗi nêu '{expect}'" if expect else ""),
                  st in codes and res.get("ok") is False and expect in str(res.get("error")), (st, res))
        ctx.check(f"{label}: GET plan trước/sau giống hệt, không thêm sự kiện",
                  before == after and len(srv.events()) == ev_before, (before, after))

    rejected("edit tạo vòng dependsOn", {"planId": pid, "tasks": [{"id": "T1", "dependsOn": ["T3"]}]}, (400, 409))
    rejected("edit không có thay đổi nào", {"planId": pid}, (400,))
    rejected("edit xóa task không có", {"planId": pid, "removeTaskIds": ["T9"]}, (404,))
    rejected("edit xóa task còn có task khác phụ thuộc", {"planId": pid, "removeTaskIds": ["T2"]}, (400,), "T2")
    rejected("edit trả lời cho task không có", {"planId": pid, "replies": [{"planTaskId": "T9", "reply": "x"}]}, (404,))
    rejected("edit thêm task thiếu prompt", {"planId": pid, "tasks": [{"id": "T7", "title": "x"}]}, (400, 409))
    st, res = srv.post(rev_url, {"planId": pid})
    ctx.check("request-revision khi ghi chú đã addressed và không có generalNote: 400, plan không đổi",
              st == 400 and res.get("ok") is False and plan_of(srv, pid).get("revision") == 1
              and plan_of(srv, pid).get("revisionRequested") is False, (st, res))

    # model bị chặn bởi mức quota 5h còn lại tối thiểu (ngưỡng còn lại)
    set_ceiling(srv, 20)
    seed_claude_quota(srv, 85)  # còn lại 15% < 20% (khởi động lại server; plan nằm trong DB)
    ctx.until(lambda: plan_of(srv, pid).get("status") == "pending_approval", 20, "plan còn nguyên sau restart")
    rejected("edit chỉ định model Claude khi quota còn 15% < mức tối thiểu 20%",
             {"planId": pid, "tasks": [{"id": "T3", "model": WORKER}]}, (409,), "quota 5h còn lại 15% < mức tối thiểu 20%")
    rejected("edit THÊM task chỉ định model Claude bị chặn",
             {"planId": pid, "tasks": [{"id": "T8", "title": "t8", "prompt": fk("ok"), "model": WORKER}]}, (409,), "bị chặn")
    set_ceiling(srv, 0)  # tắt mức tối thiểu để các task đã sửa chạy được
    ctx.check("điều kiện: mức tối thiểu 0 đã tắt", srv.get("/api/delegation/models")[1].get("coordinatorQuotaCeilingPct") == 0)
    ctx.check("không worker nào chạy trong các bước lỗi", worker_turn_count(srv) == workers_before, worker_turn_count(srv))

    # ---- 5. duyệt, chạy các task đã sửa, plan_closed pass
    srv.approve(pid)
    ctx.until(lambda: plan_of(srv, pid).get("status") in ("executing", "verifying"), 15, "plan chạy sau khi duyệt")
    st, res = srv.post(edit_url, {"planId": pid, "goal": "sau khi duyệt"})
    ctx.check("edit sau khi duyệt: 409, ok=false, lỗi nêu trạng thái hiện tại",
              st == 409 and res.get("ok") is False and "chờ duyệt" in str(res.get("error")), (st, res))
    ctx.check("edit sau khi duyệt không đổi mục tiêu và revision", plan_of(srv, pid).get("goal") == "Mục tiêu đã sửa"
              and plan_of(srv, pid).get("revision") == 1, plan_of(srv, pid))
    st, res = srv.post(note_url, {"planId": pid, "planTaskId": "T1", "note": "muộn"})
    ctx.check("task-note sau khi duyệt: 409", st == 409 and res.get("ok") is False, (st, res))
    run_to_verify(srv, ctx, pid, timeout=90)
    ctx.check("T1, T2, T3 completed; T4 không từng chạy",
              all(n_ev(srv, "task_completed", x) == 1 for x in ("T1", "T2", "T3")) and n_ev(srv, "task_started", "T4") == 0
              and n_ev(srv, "task_completed", "T4") == 0, kinds_counter(srv))
    ctx.check("T3 (task thêm khi sửa) completed và bắt đầu sau khi T2 completed",
              ptask(plan_of(srv, pid), "T3").get("status") == "completed"
              and evs(srv, "task_completed", "T2")[0]["seq"] < evs(srv, "task_started", "T3")[0]["seq"],
              kinds_counter(srv))
    ctx.check("PM pass", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: plan_of(srv, pid).get("status") == "completed", 20, "plan completed")
    closed = evs(srv, "plan_closed")
    ctx.check("plan_closed verdict=pass", bool(closed) and (closed[-1].get("payload") or {}).get("verdict") == "pass", closed)
    ctx.check("chỉ có một plan_revised và một plan_revision_requested trong cả vòng đời",
              n_ev(srv, "plan_revised") == 1 and n_ev(srv, "plan_revision_requested") == 1, kinds_counter(srv))
    sequential(srv, ctx)
    ctx._add("KNOWN_GAP", "model thật gọi pm_edit_plan đúng và trả lời từng ghi chú; giao diện ghi chú/yêu cầu sửa",
             "Điều phối viên là CLI giả: fake_claude.py gọi POST /api/delegation/plan/edit với body kịch bản ghi sẵn "
             "(tương đương tool MCP pm_edit_plan). Chất lượng sửa của model thật, tool MCP pm_edit_plan qua stdio và "
             "giao diện Flutter (ghi chú theo bước, nút yêu cầu sửa) không nằm trong ca này.")


def s_ai(ctx):
    """Chat mới bật PM Mode ngay lượt đầu: `pmMode: true` không có conversationId -> prompt tới CLI có khối
    <muop-pm-context>, conversation vừa tạo có `enabled: true` ở GET pm-mode; đối chứng không gửi pmMode thì không PM."""
    srv = ctx.server()
    ctx.need("điều kiện: tính năng PM bật", (srv.get("/api/delegation/pm-mode?conversationId=")[1].get("status") or {}).get("featureEnabled") is True)

    def new_chat(text, mid, pm):
        body = {"prompt": text, "projectPath": srv.project, "conversationId": "", "agentName": "",
                "model": "claude-cli:fake-pm", "images": [], "clientMessageId": mid}
        if pm:
            body["pmMode"] = True
        before = len(fake_turns(srv))
        st, res = srv.post("/api/chat/send", body)
        ctx.check(f"{mid}: gửi chat mới được (200, ok)", st == 200 and res.get("ok") is True, (st, res))
        new = ctx.until(lambda: fake_turns(srv)[before:], 30, f"{mid}: CLI giả nhận lượt")
        rec = new[0]
        sid = res.get("conversationId") or rec.get("sid")
        return sid, rec

    sid, rec = new_chat("tạo kế hoạch cho tôi [[FAKE ok]]", "ai-pm", True)
    full = rec.get("prompt_full") or ""
    ctx.check("chat mới bật PM: prompt tới CLI có khối <muop-pm-context>", "<muop-pm-context" in full, full[:300])
    ctx.check("khối PM dùng conversation thật chứ không phải mã tạm", "__MUOP_NEW_CONV__" not in full, full[:300])
    st = ctx.until(lambda: (srv.get(f"/api/delegation/pm-mode?conversationId={sid}")[1].get("status") or {}).get("enabled") is True,
                   20, "conversation vừa tạo có PM Mode bật", fatal=False)
    ctx.check("GET pm-mode của conversation vừa tạo: enabled=true", bool(st), srv.get(f"/api/delegation/pm-mode?conversationId={sid}"))
    srv.wait_turn_done(sid, timeout=30)

    sid2, rec2 = new_chat("chat thường [[FAKE ok]]", "ai-plain", False)
    ctx.check("đối chứng không pmMode: prompt không có khối PM", "<muop-pm-context" not in (rec2.get("prompt_full") or ""), (rec2.get("prompt_full") or "")[:200])
    time.sleep(1)
    status2 = srv.get(f"/api/delegation/pm-mode?conversationId={sid2}")[1].get("status") or {}
    ctx.check("đối chứng: conversation thường enabled=false", status2.get("enabled") is False, status2)
    srv.wait_turn_done(sid2, timeout=30)
    sequential(srv, ctx)


def s_aj(ctx):
    """Nhịp kiểm tra sức khỏe: khi còn worker running, server ghi `health_check` định kỳ (chu kỳ rút ngắn bằng
    MUOP_PM_HEALTH_INTERVAL_SECS) và đánh thức điều phối viên; payload mô tả từng task đang chạy; không tự hủy task;
    không có worker running (plan chờ duyệt, plan đã đóng) thì không ghi."""
    srv = ctx.server(pm_env={"MUOP_PM_WAKE_DEBOUNCE_MS": "200", "MUOP_PM_HEALTH_INTERVAL_SECS": "3",
                             "MUOP_PM_STALL_SECS": "1"})
    pid = new_plan(srv, [T(srv, "T1", fk("sleep=14", "ok"))], approve=False)
    time.sleep(5)
    ctx.check("plan chờ duyệt (chưa có worker): không có health_check", n_ev(srv, "health_check") == 0, kinds_counter(srv))
    srv.approve(pid)
    ctx.until(lambda: pstatus(srv, pid, "T1") == "running", 15, "T1 đang chạy")
    ev = ctx.until(lambda: evs(srv, "health_check"), 20, "có sự kiện health_check")[0]
    p = ev.get("payload") or {}
    ctx.check("payload: planId, runningCount=1, intervalSecs=3, stallAfterSecs=1",
              p.get("planId") == pid and p.get("runningCount") == 1 and p.get("intervalSecs") == 3
              and p.get("stallAfterSecs") == 1, p)
    t = (p.get("tasks") or [{}])[0]
    ctx.check("mô tả task: planTaskId, taskId, model, runningSecs/idleSecs là số không âm, có cờ stalled",
              t.get("planTaskId") == "T1" and t.get("taskId") and t.get("model")
              and isinstance(t.get("runningSecs"), int) and t["runningSecs"] >= 0
              and isinstance(t.get("idleSecs"), int) and t["idleSecs"] >= 0 and "stalled" in t, t)
    ctx.check("hint hướng dẫn điều phối viên", bool(p.get("hint")), p)
    inbox = ctx.until(lambda: [r for r in wake_envelopes(srv) if "health_check" in r["kinds"]], 20,
                      "điều phối viên được đánh thức bằng phong bì có health_check")
    ctx.check("phong bì health_check giao tới điều phối viên", bool(inbox), inbox)
    ctx.check("server không tự hủy task: T1 vẫn running hoặc completed, không task_cancelled/task_failed",
              pstatus(srv, pid, "T1") in ("running", "completed")
              and n_ev(srv, "task_cancelled") == 0 and n_ev(srv, "task_failed") == 0, kinds_counter(srv))
    run_to_verify(srv, ctx, pid, timeout=60)
    ctx.check("PM pass", pm_report(srv, pid, "pass")[0] == 200)
    ctx.until(lambda: plan_of(srv, pid).get("status") == "completed", 20, "plan completed")
    before = n_ev(srv, "health_check")
    time.sleep(7)
    ctx.check("plan đã đóng: không ghi thêm health_check", n_ev(srv, "health_check") == before, (before, n_ev(srv, "health_check")))
    sequential(srv, ctx)


SCENARIOS = [
    # (chữ, nhóm, tên, tiêu đề, timeout giây, hàm)
    ("a", 1, "happy_path", "3 task thành công -> verify -> pass, không sự kiện dư", 240, s_a),
    ("b", 1, "slots", "8 task, maxSubagents=3: không quá 3 chạy cùng lúc, slot trả dần", 300, s_b),
    ("c", 1, "waves", "độc lập song song, phụ thuộc đúng thứ tự wave", 240, s_c),
    ("d", 2, "resume", "failed -> resume -> completed", 240, s_d),
    ("e", 2, "replace", "failed -> replace (superseded)", 240, s_e),
    ("f", 2, "skip", "failed -> skip (unblock true/false)", 360, s_f),
    ("g", 2, "worker_blocked", "worker tự báo blocked", 240, s_g),
    ("h", 2, "ratelimit_fallback", "rate limit -> fallback_exhausted / rate_limit", 300, s_h),
    ("i", 2, "retry_cap", "chạm maxTaskRetries -> resume 409", 240, s_i),
    ("j", 2, "verify_rounds", "verify fail -> needs_fix -> pass; hết vòng -> unresolved", 360, s_j),
    ("k", 3, "kill9_worker_running", "kill -9 khi worker [[FAKE sleep]] đang chạy", 360, s_k),
    ("l", 3, "kill9_decision_pending", "kill -9 khi decision_required, hạn chưa tới", 300, s_l),
    ("m", 3, "kill9_deadline_passed", "kill -9, hạn quyết định đã qua lúc server chết", 300, s_m),
    ("n", 3, "kill9_wake_unacked", "kill -9 khi sự kiện chưa giao/ack: giao lại đúng một lần", 360, s_n),
    ("o", 3, "kill9_verifying", "kill -9 khi plan đang verifying", 300, s_o),
    ("p", 3, "kill9_twice", "kill -9 hai lần liên tiếp giữa lúc khởi động", 480, s_p),
    ("q", 3, "sigterm_restart", "SIGTERM sạch rồi restart: trạng thái như ban đầu", 300, s_q),
    ("r", 4, "worker_crash", "worker crash đột ngột", 240, s_r),
    ("s", 4, "cancel_task", "người dùng dừng task giữa chừng (delegate_cancel)", 300, s_s),
    ("t", 4, "reject_plan", "reject plan / reject giữa chừng", 300, s_t),
    ("u", 4, "delete_parent", "xóa conversation cha khi plan đang chạy", 300, s_u),
    ("v", 4, "wake_no_waiter", "PM không poll: đường đánh thức, không giao khi bận", 300, s_v),
    ("w", 4, "idle_yield", "idle polling -> yield đúng lần N, rồi đánh thức", 300, s_w),
    ("x", 4, "wake_retry", "A7 gửi lỗi, thử lại cùng client_message_id", 60, s_x),
    ("y", 4, "wake_race", "A8 hai worker xong gần đồng thời, không trùng hoặc mất sự kiện", 60, s_y),
    ("z", 4, "pm_ratelimit", "PM lỗi 429 sau ack, hết hạn quyết định (KNOWN_GAP)", 60, s_z),
    ("aa", 5, "chat_lock", "khóa chat khi plan chạy; pm-event vẫn giao; xong thì gửi được", 240, s_aa),
    ("ab", 5, "coordinator_switch", "đổi điều phối viên khi PM cũ đang chạy: chuyển giao + nhật ký", 240, s_ab),
    ("ac", 5, "coordinator_errors", "đổi điều phối viên: 409 không plan/đã đóng, 400 model sai", 240, s_ac),
    ("ad", 5, "quota_ceiling", "quota 5h còn lại tối thiểu: 0 tắt; mức 20 chặn khi còn 15%; còn 20%/72% hoặc không có dữ liệu thì không chặn", 300, s_ad),
    ("ae", 5, "quota_tool", "GET /api/delegation/quota, MCP delegate_quota, khối PM nhắc delegate_quota", 240, s_ae),
    ("af", 5, "quota_ceiling_dispatch", "task kế hoạch bị chặn quota lúc khởi chạy: failed quota_ceiling, không worker, không tự đổi model; replaces -> pass; đối chứng mức 0", 300, s_af),
    ("ag", 5, "tester_failure_loop", "tester báo lỗi kèm khuyến nghị -> T-fix + T-retest (replaces) -> pass; đối chứng delegate_reply", 300, s_ag),
    ("ai", 5, "pm_new_chat", "chat mới bật PM Mode từ lượt đầu (pmMode=true không conversationId): có khối PM, conversation mới enabled=true; đối chứng không PM", 120, s_ai),
    ("aj", 5, "health_check", "nhịp kiểm tra sức khỏe task: health_check định kỳ khi có worker running, đánh thức PM, không tự hủy task, dừng khi plan đóng", 180, s_aj),
    ("ah", 5, "plan_edit_pending", "sửa plan chờ duyệt: ghi chú + yêu cầu sửa, điều phối viên giả sửa; lỗi không đổi dữ liệu; duyệt chạy đến pass", 300, s_ah),
]
