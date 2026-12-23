#!/usr/bin/env python3
"""Kiểm thử giao thức đồng bộ ChatView theo room (docs/CHAT_VIEW_SYNC_PLAN.md, mục 4, 5, 7).

Chạy trên server CÔ LẬP (AGENTS.md mục 8.23): cổng khác 8787/8788, HOME/TMPDIR tạm, CLI `claude` GIẢ
(`server/scripts/pm_isolated/fake_claude.py`). Không gọi provider thật, không đụng daemon 8787.

    python3 -I server/scripts/test_conversation_sync.py            # tất cả
    python3 -I server/scripts/test_conversation_sync.py --list
    python3 -I server/scripts/test_conversation_sync.py --only rooms,delta

Cần `MUOP_TEST_SERVER_BIN` (hoặc để harness tự `cargo build` vào server/target-pmtest). Chỉ dùng thư viện
chuẩn Python và `websockets` (client Socket.IO tối giản ở dưới, giao thức engine.io v4).

Trạng thái ca: PASS, FAIL, KNOWN_BUG (lỗi thật đã tái hiện, ghi rõ ở `detail`).
"""

import argparse
import json
import os
import socket
import sys
import threading
import time
import traceback
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "pm_isolated"))

from harness import HarnessError, IsolatedServer, guard_main_server  # noqa: E402
from websockets.sync.client import connect as ws_connect  # noqa: E402

DETAIL_EVENTS = ("conversation:update", "conversation:stream", "chat:stream", "session:update", "streams:update")


# ---------------------------------------------------------------- client Socket.IO tối giản


class Sio:
    """Một kết nối Socket.IO v4 (chỉ WebSocket) có luồng đọc nền; thu mọi event vào `events`."""

    def __init__(self, base, protocol2=True):
        url = base.replace("http://", "ws://") + "/socket.io/?EIO=4&transport=websocket"
        self.ws = ws_connect(url, open_timeout=10, max_size=64 * 1024 * 1024)
        self.events = []  # (monotonic, name, data)
        self.cond = threading.Condition()
        self.acks = {}
        self.next_id = 1
        self.closed = False
        first = self.ws.recv(timeout=10)
        if not str(first).startswith("0"):
            raise HarnessError(f"engine.io open lạ: {first!r}")
        self.ws.send("40")
        got = str(self.ws.recv(timeout=10))
        while not got.startswith("40"):
            got = str(self.ws.recv(timeout=10))
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()
        if protocol2:
            self.call("conversation:client", {"protocol": 2}, timeout=10)

    def _read(self):
        try:
            while not self.closed:
                raw = self.ws.recv()
                raw = raw if isinstance(raw, str) else raw.decode("utf-8", "replace")
                if raw == "2":
                    self.ws.send("3")
                elif raw.startswith("43"):
                    i = 2
                    while i < len(raw) and raw[i].isdigit():
                        i += 1
                    ack_id = int(raw[2:i])
                    payload = json.loads(raw[i:])
                    with self.cond:
                        self.acks[ack_id] = payload[0] if payload else None
                        self.cond.notify_all()
                elif raw.startswith("42"):
                    i = 2
                    while i < len(raw) and raw[i].isdigit():
                        i += 1
                    item = json.loads(raw[i:])
                    with self.cond:
                        self.events.append((time.monotonic(), item[0], item[1] if len(item) > 1 else None))
                        self.cond.notify_all()
        except Exception:  # noqa: BLE001 - đóng kết nối là kết thúc bình thường
            pass
        finally:
            with self.cond:
                self.closed = True
                self.cond.notify_all()

    def emit(self, name, data):
        """Gửi event, trả ack id (không chờ)."""
        with self.cond:
            ack_id = self.next_id
            self.next_id += 1
        self.ws.send(f"42{ack_id}{json.dumps([name, data])}")
        return ack_id

    def wait_ack(self, ack_id, timeout=30):
        deadline = time.monotonic() + timeout
        with self.cond:
            while ack_id not in self.acks:
                left = deadline - time.monotonic()
                if left <= 0 or self.closed:
                    raise HarnessError(f"không có ack #{ack_id} sau {timeout}s (đóng={self.closed})")
                self.cond.wait(left)
            return self.acks.pop(ack_id)

    def call(self, name, data, timeout=30):
        return self.wait_ack(self.emit(name, data), timeout)

    def count(self, *names, since=0):
        with self.cond:
            return sum(1 for t, n, _ in self.events if n in names and t >= since)

    def find(self, name, pred=lambda d: True, since=0):
        with self.cond:
            return [d for t, n, d in self.events if n == name and t >= since and pred(d)]

    def wait_event(self, name, pred=lambda d: True, timeout=20, since=0):
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                hit = [d for t, n, d in self.events if n == name and t >= since and pred(d)]
                if hit:
                    return hit[0]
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


# ---------------------------------------------------------------- helper giao thức


class View:
    """Trạng thái một ChatView phía client: gộp trang cuối/delta/update theo stepId, theo dõi cursor liên tục."""

    def __init__(self):
        self.steps = {}
        self.cursor = None
        self.mode = None
        self.syncs = 0  # số lần GET /api/conversation/sync
        self.resets = 0

    def apply(self, upserts, removed):
        for s in upserts:
            self.steps[s["stepId"]] = s
        for sid in removed:
            self.steps.pop(sid, None)

    def apply_update(self, ev):
        """Gói conversation:update: chỉ áp dụng khi nối tiếp cursor. Trả False nếu thiếu (cần bù)."""
        if ev["fromCursor"] != self.cursor:
            return False
        self.apply(ev["upserts"], ev["removedStepIds"])
        self.cursor = ev["toCursor"]
        return True


def sync_pages(srv, ack):
    """Tải mọi trang của một ACK watch. Trả (upserts, removed, trang cuối)."""
    ups, removed, token, last, pages = [], [], "", None, 0
    while True:
        q = {"syncId": ack["syncId"]}
        if token:
            q["pageToken"] = token
        st, page = srv.get("/api/conversation/sync?" + urllib.parse.urlencode(q))
        if st != 200 or not page.get("ok"):
            raise HarnessError(f"sync lỗi {st}: {page}")
        pages += 1
        ups += page["upserts"]
        removed += page["removedStepIds"]
        last = page
        if not page.get("hasMore"):
            break
        token = page["nextPageToken"]
    last["_pages"] = pages
    return ups, removed, last


def watch(srv, sio, cid, view_id, cursor=None, view=None):
    body = {"conversationId": cid, "viewId": view_id}
    if cursor:
        body["cursor"] = cursor
    ack = sio.call("conversation:watch", body)
    if not ack.get("ok"):
        return ack, None
    ups, removed, last = sync_pages(srv, ack)
    v = view or View()
    if ack["mode"] == "latest":
        v.steps = {}
    v.apply(ups, removed)
    v.cursor = ack["throughCursor"]
    v.mode = ack["mode"]
    v.syncs += last["_pages"]
    if ack.get("resetRequired"):
        v.resets += 1
    return ack, v


def send(srv, prompt, cid="", client_id=None, model="claude-cli:fake-pm", timeout=60, **extra):
    body = {"prompt": prompt, "projectPath": srv.project, "conversationId": cid, "agentName": "",
            "model": model, "images": []}
    if client_id:
        body["clientMessageId"] = client_id
    body.update(extra)
    return srv.post("/api/chat/send", body, timeout=timeout)


def settle(srv, cid):
    return srv.wait_turn_done(cid, timeout=60)


def turns_started(srv):
    return sum(1 for r in srv.fake_log_records() if r.get("event") == "turn")


def new_conversation(srv, text="[[FAKE ok]] khởi tạo"):
    st, res = send(srv, text)
    if st != 200 or not res.get("ok") or not res.get("conversationId"):
        raise HarnessError(f"không tạo được conversation: {st} {res}")
    settle(srv, res["conversationId"])
    return res["conversationId"]


def user_steps(view, text=None):
    out = [s for s in view.steps.values() if s.get("type") == "USER_INPUT"]
    return [s for s in out if text is None or text in (s.get("content") or "")]


def check(cond, message):
    if not cond:
        raise AssertionError(message)


def expect_quiet(sio, since, names=DETAIL_EVENTS):
    n = sio.count(*names, since=since)
    check(n == 0, f"socket không đăng ký room nhưng nhận {n} sự kiện chi tiết {names}")


# ---------------------------------------------------------------- các ca


def case_rooms(srv):
    """Hai socket khác room, rồi cùng room, đóng một socket, chat trắng: chỉ socket đúng room nhận nội dung."""
    a, b = new_conversation(srv), new_conversation(srv)
    s1, s2 = Sio(srv.base), Sio(srv.base)
    try:
        check(watch(srv, s1, a, "v-a")[0]["ok"], "s1 watch A")
        check(watch(srv, s2, b, "v-b")[0]["ok"], "s2 watch B")
        t0 = time.monotonic()
        res = send(srv, "[[FAKE ok]] cho A", a)[1]
        settle(srv, res["conversationId"])
        check(s1.wait_event("conversation:update", lambda d: d["rootId"] == a, since=t0),
              "s1 (room A) không nhận conversation:update")
        expect_quiet(s2, t0)
        check(all(d["rootId"] == a for d in s1.find("conversation:update", since=t0)),
              "s1 nhận update của room khác")

        # s2 chuyển sang xem A: cả hai nhận
        ack, _ = watch(srv, s2, a, "v-a2")
        check(ack["ok"] and ack["rootId"] == a, "s2 watch A")
        t1 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] hai máy cùng xem", a)[1]["conversationId"])
        check(s1.wait_event("conversation:update", since=t1), "s1 không nhận khi hai máy cùng xem A")
        check(s2.wait_event("conversation:update", since=t1), "s2 không nhận khi hai máy cùng xem A")

        # s1 đóng đăng ký (unwatch) thì s2 vẫn nhận
        check(s1.call("conversation:unwatch", {"conversationId": a, "viewId": "v-a"})["ok"], "unwatch")
        t2 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] sau khi s1 rời", a)[1]["conversationId"])
        check(s2.wait_event("conversation:update", since=t2), "s2 mất nội dung sau khi s1 rời")
        expect_quiet(s1, t2)

        # Đóng hẳn socket s1: s2 không bị ảnh hưởng
        s1.close()
        t3 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] sau khi s1 đóng", a)[1]["conversationId"])
        check(s2.wait_event("conversation:update", since=t3), "s2 mất nội dung sau khi s1 đóng socket")

        # Chat trắng: s2 rời room → 0 sự kiện chi tiết
        check(s2.call("conversation:unwatch", {"conversationId": a, "viewId": "v-a2"})["ok"], "unwatch s2")
        t4 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] chat trắng", a)[1]["conversationId"])
        time.sleep(1.0)
        expect_quiet(s2, t4)
        # Sidebar vẫn cập nhật khi chat trắng: chỉ bản tóm tắt, không có bước chi tiết
        summary = s2.wait_event("session:summary", lambda d: d.get("id") == a, since=t4)
        check(summary is not None, "chat trắng không nhận session:summary của sidebar")
        check("steps" not in summary, "session:summary mang bước chi tiết")
    finally:
        s1.close()
        s2.close()


def case_stream_isolation(srv):
    """Stream đang chạy chỉ đến room của nó, streamSeq tăng, kết thúc chốt isRunning=false."""
    a, b = new_conversation(srv), new_conversation(srv)
    s1, s2 = Sio(srv.base), Sio(srv.base)
    try:
        watch(srv, s1, a, "sa")
        watch(srv, s2, b, "sb")
        t0 = time.monotonic()
        st, res = send(srv, "[[FAKE sleep=2]] [[FAKE ok]] stream", a)
        check(res.get("ok"), f"send: {res}")
        settle(srv, a)
        time.sleep(0.5)
        frames = s1.find("conversation:stream", since=t0)
        check(frames, "room A không nhận conversation:stream")
        seqs = [f["streamSeq"] for f in frames]
        check(seqs == sorted(seqs) and len(set(seqs)) == len(seqs), f"streamSeq không tăng ngặt: {seqs}")
        check(all(f["rootId"] == a for f in frames), "stream của room khác lọt vào room A")
        check(frames[-1]["stream"]["isRunning"] is False, "frame cuối không chốt isRunning=false")
        expect_quiet(s2, t0)
    finally:
        s1.close()
        s2.close()


def case_first_message(srv):
    """Tin đầu: một lượt provider cho dù bấm đúp / gửi lại cùng mã; mã khác nội dung bị từ chối; tra cứu trạng thái."""
    before = turns_started(srv)
    cid_msg = "first-" + str(int(time.time() * 1000))
    results = []

    def go():
        results.append(send(srv, "[[FAKE sleep=1]] tin đầu", "", cid_msg))

    threads = [threading.Thread(target=go) for _ in range(3)]  # Enter + nút gửi + phím tắt cùng khung hình
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    check(all(st == 200 for st, _ in results), f"HTTP lạ: {[st for st, _ in results]}")
    ids = {r.get("conversationId") for _, r in results if r.get("conversationId")}
    statuses = [r.get("status") for _, r in results]
    check(all(s in ("accepted", "pending") for s in statuses), f"status lạ: {statuses}")
    # Chưa chắc có id ngay: tra cứu một lần có chờ
    st, ms = srv.get(f"/api/chat/message-status?clientMessageId={cid_msg}&wait=8000", timeout=20)
    check(ms.get("found") and ms.get("conversationId"), f"message-status không ra id: {ms}")
    ids.add(ms["conversationId"])
    check(len(ids) == 1, f"bấm đúp tạo nhiều conversation: {ids}")
    cid = ids.pop()
    check(ms.get("rootId"), "message-status thiếu rootId")
    settle(srv, cid)
    check(turns_started(srv) - before == 1, f"bấm đúp khởi chạy {turns_started(srv) - before} lượt provider, cần 1")

    # Gửi lại cùng mã sau khi xong: trả kết quả cũ, không chạy lượt mới
    st, again = send(srv, "[[FAKE sleep=1]] tin đầu", "", cid_msg)
    check(again.get("conversationId") == cid, f"gửi lại cùng mã ra id khác: {again}")
    check(turns_started(srv) - before == 1, "gửi lại cùng mã chạy thêm lượt")
    # Cùng mã khác nội dung: xung đột, không chạy
    st, clash = send(srv, "nội dung khác hẳn", "", cid_msg)
    check(clash.get("ok") is False and clash.get("errorCode") == "clientMessageConflict",
          f"cùng mã khác nội dung phải xung đột: {clash}")
    check(clash.get("retryable") is False, "xung đột không được retryable")
    check(turns_started(srv) - before == 1, "xung đột vẫn chạy lượt")
    # Hai bản nháp giống hệt chủ động gửi = hai mã khác nhau = hai lượt
    for i in range(2):
        send(srv, "[[FAKE ok]] giống hệt", cid, f"twin-{i}-{cid_msg}")
        settle(srv, cid)
    check(turns_started(srv) - before == 3, f"hai tin giống nhau phải thành hai lượt, có {turns_started(srv) - before - 1}")
    # Mã lạ
    st, unk = srv.get("/api/chat/message-status?clientMessageId=khong-co-ma-nay")
    check(unk.get("found") is False and unk.get("status") == "unknown", f"mã lạ: {unk}")

    # Vào room theo id server trả: trang cuối có đúng một bước người dùng mang clientMessageId, không trùng
    s = Sio(srv.base)
    try:
        ack, view = watch(srv, s, cid, "first")
        check(ack["ok"] and ack["mode"] == "latest", f"watch tin đầu: {ack}")
        mine = user_steps(view, "tin đầu")
        check(len(mine) == 1, f"có {len(mine)} bước người dùng cho tin đầu, cần 1")
        check(mine[0].get("clientMessageId") == cid_msg, f"bước thật thiếu clientMessageId: {mine[0].get('clientMessageId')!r}")
        check(len({s_['stepId'] for s_ in view.steps.values()}) == len(view.steps), "stepId trùng")
    finally:
        s.close()


def raw_post_and_drop(srv, payload, hold):
    """POST /api/chat/send thô rồi đóng kết nối sau `hold` giây mà KHÔNG đọc phản hồi (mô phỏng mất ACK)."""
    body = json.dumps(payload).encode()
    raw = socket.create_connection(("127.0.0.1", srv.port), timeout=5)
    head = (f"POST /api/chat/send HTTP/1.1\r\nHost: 127.0.0.1:{srv.port}\r\n"
            f"Content-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n")
    raw.sendall(head.encode() + body)
    time.sleep(hold)
    raw.close()


def case_lost_ack(srv):
    """Mất ACK: client bỏ phản hồi rồi hỏi lại; gửi lại cùng mã không chạy lượt thứ hai (kể cả khi bỏ kết nối quá sớm)."""
    cid = new_conversation(srv)

    def payload(mid):
        return {"prompt": "[[FAKE sleep=1]] mất ack", "projectPath": srv.project, "conversationId": cid,
                "model": "claude-cli:fake-pm", "agentName": "", "images": [], "clientMessageId": mid}

    # (1) Server đã nhận (giữ kết nối 0,3 s) nhưng client không bao giờ thấy ACK.
    before = turns_started(srv)
    mid = "lost-" + str(int(time.time() * 1000))
    raw_post_and_drop(srv, payload(mid), 0.3)
    ms = srv.wait_for(lambda: (lambda r: r if r.get("found") else None)(
        srv.get(f"/api/chat/message-status?clientMessageId={mid}&wait=2000", timeout=10)[1]),
        timeout=10, interval=0.1, what="server ghi nhận mã sau khi client bỏ kết nối")
    check(ms.get("status") in ("accepted", "pending"), f"sau mất ack: {ms}")
    st, again = send(srv, "[[FAKE sleep=1]] mất ack", cid, mid)
    check(again.get("conversationId") == cid and again.get("status") in ("accepted", "pending"),
          f"gửi lại cùng mã: {again}")
    settle(srv, cid)
    check(turns_started(srv) - before == 1, f"mất ack rồi gửi lại chạy {turns_started(srv) - before} lượt, cần 1")

    # (2) Client bỏ kết nối ngay khi vừa gửi: hyper hủy handler. Server hoặc đã ghi nhận (rồi chạy đúng 1 lượt), hoặc chưa
    # làm gì (found=false); dù thế nào, gửi lại cùng mã cũng cho đúng MỘT lượt provider trong tổng cộng.
    before = turns_started(srv)
    mid2 = "lost-early-" + str(int(time.time() * 1000))
    raw_post_and_drop(srv, payload(mid2), 0.0)
    time.sleep(0.5)
    st, again = send(srv, "[[FAKE sleep=1]] mất ack", cid, mid2)
    check(again.get("ok") and again.get("status") in ("accepted", "pending"), f"gửi lại sau bỏ sớm: {again}")
    settle(srv, cid)
    time.sleep(0.5)
    check(turns_started(srv) - before == 1, f"bỏ kết nối sớm rồi gửi lại chạy {turns_started(srv) - before} lượt, cần 1")


def case_delta(srv):
    """Mất mạng: nối lại bằng cursor đúng thì chế độ delta (0 lần tải trang cuối); kết quả khớp trang cuối chuẩn."""
    a = new_conversation(srv)
    s = Sio(srv.base)
    ack, view = watch(srv, s, a, "d1")
    check(ack["mode"] == "latest" and view.steps, "watch đầu phải là latest và có bước")
    cursor0 = view.cursor
    s.close()  # mất mạng

    # 1) Không có bước mới
    s = Sio(srv.base)
    ack, v2 = watch(srv, s, a, "d2", cursor=cursor0, view=view)
    check(ack["mode"] == "delta" and not ack.get("resetRequired"), f"nối lại không bước mới phải là delta: {ack}")
    check(v2.resets == 0, "bị tải lại trang cuối dù cursor hợp lệ")
    s.close()

    # 2) Có bước mới trong lúc offline
    settle(srv, send(srv, "[[FAKE ok]] trong lúc offline", a)[1]["conversationId"])
    s = Sio(srv.base)
    ack, v3 = watch(srv, s, a, "d3", cursor=view.cursor, view=view)
    check(ack["mode"] == "delta", f"phải là delta: {ack}")
    check(any("trong lúc offline" in (x.get("content") or "") for x in v3.steps.values()),
          "delta không mang bước mới")
    s2 = Sio(srv.base)
    ack2, fresh = watch(srv, s2, a, "d3-fresh")
    check(ack2["mode"] == "latest", "watch không cursor phải là latest")
    for k in fresh.steps:
        check(k in v3.steps, f"delta thiếu bước {k} so với trang cuối chuẩn")
        for f in ("type", "content", "status"):
            check(v3.steps[k].get(f) == fresh.steps[k].get(f), f"bước {k} khác nhau ở {f}")
    s2.close()
    check(v3.cursor == fresh.cursor, f"cursor sau delta {v3.cursor} khác trang cuối chuẩn {fresh.cursor}")
    s.close()

    # 3) Cursor hỏng / khác thế hệ → resetRequired + trang cuối, không lỗi
    s = Sio(srv.base)
    for bad in ("khong-hop-le", "00000000-0000-0000-0000-000000000000:1", view.cursor.split(":")[0] + ":999999"):
        ack, v = watch(srv, s, a, "d-bad", cursor=bad)
        check(ack["ok"] and ack["mode"] == "latest" and ack.get("resetRequired") is True,
              f"cursor hỏng {bad!r}: {ack}")
        check(ack.get("reason"), "resetRequired phải kèm lý do")
    s.close()


def case_live_update_chain(srv):
    """Cursor của gói conversation:update nối tiếp nhau và khớp trang cuối chuẩn sau khi áp dụng."""
    a = new_conversation(srv)
    s = Sio(srv.base)
    try:
        ack, view = watch(srv, s, a, "chain")
        t0 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] chuỗi 1", a)[1]["conversationId"])
        settle(srv, send(srv, "[[FAKE ok]] chuỗi 2", a)[1]["conversationId"])
        time.sleep(0.8)
        updates = s.find("conversation:update", since=t0)
        check(updates, "không có conversation:update")
        for ev in updates:
            check(set(ev) >= {"rootId", "fromCursor", "toCursor", "upserts", "removedStepIds"}, f"thiếu trường: {list(ev)}")
            if not view.apply_update(ev):
                raise AssertionError(f"gói không nối tiếp: cursor={view.cursor} from={ev['fromCursor']}")
        ack2, fresh = watch(srv, Sio(srv.base), a, "chain-fresh")
        check(set(view.steps) == set(fresh.steps), "tập bước theo update khác trang cuối chuẩn")
        # gói lặp lại (event trùng) phải bị từ chối bởi quy tắc nối cursor
        check(view.apply_update(updates[0]) is False, "gói trùng lại được áp dụng lần hai")
    finally:
        s.close()


def case_view_switch(srv):
    """A → B → A trên cùng socket khi ACK còn chờ: chỉ view cuối có hiệu lực, không room thừa, unwatch muộn vô hại."""
    a, b = new_conversation(srv), new_conversation(srv)
    s = Sio(srv.base)
    try:
        ids = [s.emit("conversation:watch", {"conversationId": a, "viewId": "x1"}),
               s.emit("conversation:watch", {"conversationId": b, "viewId": "x2"}),
               s.emit("conversation:watch", {"conversationId": a, "viewId": "x3"})]
        acks = [s.wait_ack(i) for i in ids]
        check([x["viewId"] for x in acks] == ["x1", "x2", "x3"], f"viewId ack lẫn: {[x.get('viewId') for x in acks]}")
        check(acks[2]["ok"] and acks[2]["rootId"] == a, f"view cuối: {acks[2]}")
        check(not acks[0]["ok"] and not acks[1]["ok"], f"view cũ vẫn ok: {acks[:2]}")
        t0 = time.monotonic()
        # Unwatch muộn của đăng ký cũ (x1) không được hủy x3
        s.call("conversation:unwatch", {"conversationId": a, "viewId": "x1"})
        settle(srv, send(srv, "[[FAKE ok]] cho B", b)[1]["conversationId"])
        time.sleep(0.8)
        expect_quiet(s, t0)
        t1 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] cho A", a)[1]["conversationId"])
        check(s.wait_event("conversation:update", lambda d: d["rootId"] == a, since=t1),
              "unwatch muộn đã hủy đăng ký mới của A")
        check(all(d["rootId"] == a for d in s.find("conversation:update", since=t0)), "nhận update của B")
    finally:
        s.close()


def case_errors(srv):
    """Các đường lỗi của watch và sync: mã lỗi ổn định, không kẹt."""
    s = Sio(srv.base)
    try:
        r = s.call("conversation:watch", {"conversationId": "", "viewId": "e"})
        check(r["ok"] is False, f"thiếu conversationId: {r}")
        r = s.call("conversation:watch", {"conversationId": "no-such-conversation", "viewId": "e1"})
        check(r["ok"] is False and r.get("errorCode") == "not_found", f"không tồn tại: {r}")
        r = s.call("conversation:head", {"conversationId": "no-such-conversation", "viewId": "e1"})
        check(r["ok"] is False, f"head khi chưa đăng ký: {r}")
        a = new_conversation(srv)
        ack, _ = watch(srv, s, a, "ok1")
        h = s.call("conversation:head", {"conversationId": a, "viewId": "ok1"})
        check(h["ok"] and h["throughCursor"] == ack["throughCursor"], f"head: {h}")
        # head với view không khớp
        r = s.call("conversation:head", {"conversationId": a, "viewId": "view-khac"})
        check(r["ok"] is False, f"head với viewId khác: {r}")
    finally:
        s.close()
    st, r = srv.get("/api/conversation/sync")
    check(r.get("ok") is False and r.get("errorCode") == "sync_expired", f"thiếu syncId: {r}")
    st, r = srv.get("/api/conversation/sync?syncId=khong-ton-tai")
    check(r.get("errorCode") == "sync_expired", f"syncId lạ: {r}")
    a = new_conversation(srv)
    s = Sio(srv.base)
    try:
        ack = s.call("conversation:watch", {"conversationId": a, "viewId": "pg"})
        for bad in ("abc", "7", "-100"):
            st, r = srv.get("/api/conversation/sync?" + urllib.parse.urlencode({"syncId": ack["syncId"], "pageToken": bad}))
            check(r.get("errorCode") == "invalid_page", f"pageToken {bad!r}: {r}")
        # Trang đầu vẫn tải được sau các lỗi
        st, r = srv.get("/api/conversation/sync?" + urllib.parse.urlencode({"syncId": ack["syncId"]}))
        check(r.get("ok") and r.get("session") is not None, "trang đầu hỏng sau lỗi pageToken")
        check(isinstance(r.get("stream"), dict) or r.get("stream") is None, "stream trong trang cuối sai kiểu")
    finally:
        s.close()


def case_multi_page(srv):
    """Hơn một trang (PAGE=100) bù trong lúc offline: gộp đủ qua nextPageToken, cursor chỉ tiến sau khi áp dụng trọn."""
    a = new_conversation(srv)
    s = Sio(srv.base)
    ack, view = watch(srv, s, a, "mp")
    base_cursor = view.cursor
    s.close()
    # Mỗi lượt giả cho ~2 bước (người dùng + trả lời). Gửi đủ để vượt 100 bước mới.
    total = 0
    n = 0
    while total <= 105 and n < 80:
        n += 1
        settle(srv, send(srv, f"[[FAKE ok]] bù {n}", a)[1]["conversationId"])
        _, probe = srv.get("/api/session?id=" + a)
        total = len(probe.get("steps", []))
    s = Sio(srv.base)
    try:
        ack = s.call("conversation:watch", {"conversationId": a, "viewId": "mp2", "cursor": base_cursor})
        check(ack["mode"] == "delta", f"phải là delta: {ack}")
        ups, removed, last = sync_pages(srv, ack)
        new_ids = {u["stepId"] for u in ups}
        check(last["_pages"] >= 2, f"chỉ {last['_pages']} trang cho {len(ups)} bước (cần > 100 bước mới)")
        check(len(ups) > 100, f"số bước delta {len(ups)} không vượt một trang")
        check(len(new_ids) == len(ups), "delta có stepId trùng")
        check(last["throughCursor"] == ack["throughCursor"], "throughCursor đổi giữa các trang")
        check("session" in last, "trang cuối delta thiếu trạng thái")
        ack2, fresh = watch(srv, Sio(srv.base), a, "mp-fresh")
        for k in fresh.steps:
            check(k in view.steps or k in new_ids, f"bước {k} của trang cuối chuẩn không có trong delta")
    finally:
        s.close()


def case_restart(srv):
    """Server bị kill -9 rồi chạy lại: cursor bền (SQLite), nối lại vẫn là delta, bước mới tới đủ."""
    a = new_conversation(srv)
    s = Sio(srv.base)
    ack, view = watch(srv, s, a, "r1")
    token = ack["syncId"]
    cursor = view.cursor
    s.close()
    srv.kill9()
    srv.start()
    st, r = srv.get("/api/conversation/sync?" + urllib.parse.urlencode({"syncId": token}))
    check(r.get("ok") or r.get("errorCode") == "sync_expired", f"sync sau restart phải ok hoặc sync_expired: {r}")
    settle(srv, send(srv, "[[FAKE ok]] sau restart", a)[1]["conversationId"])
    s = Sio(srv.base)
    try:
        ack, v = watch(srv, s, a, "r2", cursor=cursor, view=view)
        check(ack["mode"] == "delta" and not ack.get("resetRequired"),
              f"cursor không sống qua restart server: {ack}")
        check(any("sau restart" in (x.get("content") or "") for x in v.steps.values()), "delta thiếu bước sau restart")
        check(v.resets == 0, "tải lại trang cuối dù cursor bền")
    finally:
        s.close()


def case_old_client(srv):
    """Client chưa báo conversation:client (protocol 2) không nhận chi tiết qua room mới ngoài watch và vẫn kết nối được."""
    a = new_conversation(srv)
    s = Sio(srv.base, protocol2=False)
    try:
        t0 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] client cũ", a)[1]["conversationId"])
        time.sleep(0.8)
        expect_quiet(s, t0)
    finally:
        s.close()


def case_interactions(srv):
    """Lịch hẹn/retry/quyết định chỉ đến socket đã vào đúng room; socket trắng và room khác không nhận."""
    a, b = new_conversation(srv), new_conversation(srv)
    sa, sb, blank = Sio(srv.base), Sio(srv.base), Sio(srv.base)
    names = ("schedule:update", "retry:update", "retry:decision:update", "pm:event")
    try:
        watch(srv, sa, a, "ia")
        watch(srv, sb, b, "ib")
        time.sleep(0.5)
        t0 = time.monotonic()
        st, res = srv.post("/api/chat/schedule", {"conversationId": a, "projectPath": srv.project,
                                                  "model": "claude-cli:fake-pm", "agentName": "",
                                                  "prompt": "[[FAKE ok]] hẹn giờ", "delaySeconds": 3600})
        check(st == 200 and res.get("ok"), f"hẹn giờ: {st} {res}")
        got = sa.wait_event("schedule:update", lambda d: any(i.get("conversationId") for i in d), since=t0)
        check(got is not None, "room A không nhận schedule:update")
        check(all(i.get("conversationId") == a for i in got), f"schedule:update của A mang lịch khác: {got}")
        time.sleep(0.5)
        check(sb.count(*names, since=t0) == 0, "room B nhận tương tác của A")
        check(blank.count(*names, since=t0) == 0, "chat trắng nhận tương tác")
        # Dọn lịch
        sid = got[0].get("id")
        if sid:
            srv.post("/api/chat/schedule/cancel", {"id": sid})
        # Vào room A muộn: nhận trạng thái hiện tại đúng một lần cho socket đó (đối soát không có step mới)
        t1 = time.monotonic()
        late = Sio(srv.base)
        try:
            watch(srv, late, a, "ilate")
            check(late.wait_event("schedule:update", since=t1, timeout=5) is not None,
                  "vào room muộn không nhận trạng thái lịch hiện tại")
            check(late.wait_event("retry:update", since=t1, timeout=5) is not None,
                  "vào room muộn không nhận retry:update")
        finally:
            late.close()
    finally:
        sa.close()
        sb.close()
        blank.close()


def case_delete(srv):
    """Xóa hội thoại: room bị gỡ, watch lại báo not_found, head của view cũ lỗi."""
    a, keep = new_conversation(srv), new_conversation(srv)
    s, other = Sio(srv.base), Sio(srv.base)
    try:
        watch(srv, s, a, "da")
        watch(srv, other, keep, "dk")
        t0 = time.monotonic()
        st, res = srv.post("/api/conversation/delete", {"conversationId": a})
        check(st == 200, f"xóa: {st} {res}")
        check(s.wait_event("session:removed", lambda d: d.get("id") == a, since=t0) is not None,
              "không có session:removed")
        r = s.call("conversation:watch", {"conversationId": a, "viewId": "da2"})
        check(r["ok"] is False and r.get("errorCode") == "not_found", f"watch sau xóa: {r}")
        r = s.call("conversation:head", {"conversationId": a, "viewId": "da"})
        check(r["ok"] is False, f"head sau xóa: {r}")
        # Room khác không bị ảnh hưởng
        t1 = time.monotonic()
        settle(srv, send(srv, "[[FAKE ok]] vẫn sống", keep)[1]["conversationId"])
        check(other.wait_event("conversation:update", since=t1) is not None, "xóa A làm hỏng room B")
    finally:
        s.close()
        other.close()


def case_failed_send(srv):
    """Gửi lỗi chắc chắn: status=failed, retryable đúng, không chạy provider, thử lại cùng mã không thành xung đột."""
    before = turns_started(srv)
    mid = "fail-" + str(int(time.time() * 1000))
    st, r = send(srv, "[[FAKE ok]] x", "", mid, projectPath="/nonexistent/zzz")
    check(st == 400 and r.get("ok") is False and r.get("status") == "failed", f"gửi lỗi: {st} {r}")
    check(r.get("retryable") is True and r.get("errorCode") == "", f"retryable/errorCode: {r}")
    st, r2 = send(srv, "[[FAKE ok]] x", "", mid, projectPath="/nonexistent/zzz")
    check(r2.get("status") == "failed" and r2.get("errorCode") != "clientMessageConflict",
          f"thử lại cùng mã phải vẫn là lỗi cũ, không xung đột: {r2}")
    st, ms = srv.get(f"/api/chat/message-status?clientMessageId={mid}")
    check(ms.get("status") == "failed" and ms.get("retryable") is True, f"message-status sau lỗi: {ms}")
    check(turns_started(srv) == before, "gửi lỗi vẫn khởi chạy provider")
    st, empty = send(srv, "   ", "", mid + "-e")
    check(empty.get("status") == "failed" and empty.get("retryable") is True, f"prompt rỗng: {empty}")
    # Xung đột: HTTP 400, status failed nhưng retryable=false (client phải dùng mã mới)
    cid = new_conversation(srv)
    st, r = send(srv, "[[FAKE ok]] gốc", cid, mid + "-c")
    settle(srv, cid)
    st, clash = send(srv, "nội dung khác", cid, mid + "-c")
    check(st == 400 and clash.get("errorCode") == "clientMessageConflict" and clash.get("retryable") is False,
          f"xung đột: {st} {clash}")


CASES = [
    ("rooms", case_rooms),
    ("stream", case_stream_isolation),
    ("first", case_first_message),
    ("lostack", case_lost_ack),
    ("delta", case_delta),
    ("chain", case_live_update_chain),
    ("switch", case_view_switch),
    ("errors", case_errors),
    ("interactions", case_interactions),
    ("delete", case_delete),
    ("failedsend", case_failed_send),
    ("oldclient", case_old_client),
    ("multipage", case_multi_page),
    ("restart", case_restart),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--only", default="")
    args = ap.parse_args()
    if args.list:
        for name, fn in CASES:
            print(f"{name}: {(fn.__doc__ or '').strip().splitlines()[0]}")
        return 0
    want = {x.strip() for x in args.only.split(",") if x.strip()}
    cases = [(n, f) for n, f in CASES if not want or n in want]
    guard = guard_main_server()
    results = []
    srv = IsolatedServer(name="convsync")
    try:
        srv.start()
        srv.setup()
        for name, fn in cases:
            t0 = time.monotonic()
            try:
                fn(srv)
                status, detail = "PASS", ""
            except AssertionError as e:
                status, detail = "FAIL", str(e)
            except Exception as e:  # noqa: BLE001
                status, detail = "FAIL", f"{type(e).__name__}: {e}\n{traceback.format_exc(limit=3)}"
            results.append((name, status, detail))
            print(f"[{status}] {name} ({time.monotonic() - t0:.1f}s) {detail}", flush=True)
    finally:
        srv.cleanup()
    ok, report = guard.check()
    print("server gốc:", "không đổi" if ok else f"BỊ ẢNH HƯỞNG {report['problems']}")
    failed = [r for r in results if r[1] == "FAIL"]
    print(f"PASS={sum(r[1] == 'PASS' for r in results)} FAIL={len(failed)} "
          f"KNOWN_BUG={sum(r[1] == 'KNOWN_BUG' for r in results)}")
    return 1 if failed or not ok else 0


if __name__ == "__main__":
    sys.exit(main())
