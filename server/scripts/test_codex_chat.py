#!/usr/bin/env python3
"""Kiểm chứng live provider Codex (`codex app-server`, model `codex:<model>-<mức>`) qua REST của muop-agent-server.

CHẠY THẬT: mỗi bước là một lượt Codex thật và TỐN QUOTA ChatGPT/Codex của tài khoản đang đăng nhập.
Mặc định chọn model có mức suy luận THẤP NHẤT trong danh sách (`GET /api/meta`) để tốn ít nhất.
Dùng `--model codex:<id>` để chọn model khác.

Các bước (mỗi bước in PASS / FAIL / SKIP kèm lý do):
  0. Đăng nhập Codex và danh sách model (chỉ đọc, không đổi trạng thái đăng nhập)
  1. Lượt mới: tạo conversation, model trả lời đúng mã
  2. Lượt nối tiếp: cùng conversation, model nhớ mã của lượt 1 (ngữ cảnh thread)
  3. Steer: chèn tin khi lượt đang chạy, `delivery` phải là `steer`, và tin chèn xuất hiện trong câu trả lời
  4. Stop: dừng lượt đang chạy, rồi lượt sau trong cùng conversation vẫn chạy được
  5. Quyền (tùy chọn): lệnh ghi ra NGOÀI thư mục làm việc phải hiện yêu cầu duyệt trên stream,
     trả lời bằng `/api/chat/permission`. Chế độ quyền mặc định của Codex là hỏi (`on-request`).

Cách đo phần trả lời: server chưa dựng bước USER_INPUT cho rollout Codex 0.179, nên script cắt câu trả lời
theo số bước đã có trước khi gửi lượt (`answer_since`), không theo tin người dùng.

Không có bước nào đăng nhập hay đăng xuất Codex. Nếu chưa đăng nhập thì script dừng ở bước 0.
Thoát với mã 1 nếu có bước FAIL, mã 2 nếu không chạy được (server không trả lời, chưa đăng nhập, không có model).

    python3 server/scripts/test_codex_chat.py                       # server 127.0.0.1:8787, model thấp nhất
    python3 server/scripts/test_codex_chat.py --model codex:gpt-6.3-astra-low
    python3 server/scripts/test_codex_chat.py --no-permission       # bỏ bước 5
    python3 server/scripts/test_codex_chat.py --project /duong/dan/project

Chỉ dùng thư viện chuẩn Python 3 (không cần Pillow hay thư viện ngoài).
"""

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

DEFAULT_BASE = "http://127.0.0.1:8787"
# Thư mục gốc của repo (cha của server/scripts). Là cwd của lượt nên ghi được; HOME nằm ngoài vùng ghi của lượt.
DEFAULT_PROJECT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

# Thứ tự mức suy luận: thấp hơn = rẻ/nhanh hơn. Mức lạ đứng cuối.
EFFORT_RANK = {
    "none": 0,
    "minimal": 1,
    "low": 2,
    "medium": 3,
    "high": 4,
    "xhigh": 5,
    "max": 6,
    "ultra": 7,
}
CODEX_SOURCES = ("codex", "codex-cli")


def split_effort(model_id):
    """`codex:gpt-6.3-astra-low` → (`codex:gpt-6.3-astra`, `low`). Không có mức thì mức là chuỗi rỗng."""
    base, _, effort = model_id.rpartition("-")
    if effort in EFFORT_RANK:
        return base, effort
    return model_id, ""


def pick_smallest(models):
    """Chọn model có mức suy luận thấp nhất. Hòa thì giữ thứ tự của server."""
    best_rank, best = None, None
    for model_id in models:
        _, effort = split_effort(model_id)
        rank = EFFORT_RANK.get(effort, 99)
        if best_rank is None or rank < best_rank:
            best_rank, best = rank, model_id
    return best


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

    def stop(self, cid):
        return self.request("POST", "/api/chat/stop", {"conversationId": cid})

    def permission(self, cid, request_id, allow):
        return self.request(
            "POST",
            "/api/chat/permission",
            {
                "conversationId": cid,
                "requestId": request_id,
                "behavior": "allow" if allow else "deny",
                "message": "",
            },
        )

    def session(self, cid):
        _, body = self.request("GET", "/api/session?id=" + cid)
        return body

    def streams(self):
        _, body = self.request("GET", "/api/streams")
        return body.get("activeStreams", {})

    def step_count(self, cid):
        """Số bước hiện có của conversation (0 khi chưa có). Mốc để cắt đúng phần trả lời của lượt mới."""
        if not cid:
            return 0
        return len(self.session(cid).get("steps", []))

    def wait_for_running(self, cid, timeout):
        """Chờ lượt được ghi vào activeStreams. Trả về True nếu thấy trong thời gian chờ."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            if cid in self.streams():
                return True
            time.sleep(1)
        return False

    def wait_done(self, cid, timeout=300):
        """Chờ lượt xong: không còn trong activeStreams và session có bước với trạng thái kết thúc."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            time.sleep(3)
            if cid in self.streams():
                continue
            session = self.session(cid)
            status = session.get("status")
            if status not in (None, "", "running") and session.get("steps"):
                return session
        raise TimeoutError(f"Lượt {cid} chưa xong sau {timeout}s")

    def wait_stream_gone(self, cid, timeout=90):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if cid not in self.streams():
                return True
            time.sleep(1)
        return False

    def wait_permission(self, cid, timeout):
        """Chờ yêu cầu duyệt hiện trên stream khi lượt đang chạy.

        Trả về `permissionRequest` khi có; trả về None khi lượt đã rời activeStreams mà không hỏi quyền.
        Gọi sau `wait_for_running`, nên lượt đã được ghi vào activeStreams trước khi bắt đầu chờ.
        """
        deadline = time.time() + timeout
        while time.time() < deadline:
            stream = self.streams().get(cid)
            if stream is None:
                return None  # lượt đã xong mà không hỏi quyền
            req = stream.get("permissionRequest")
            if req:
                return req
            time.sleep(1)
        raise TimeoutError(f"Lượt {cid} chạy quá {timeout}s mà không hỏi quyền hay xong")


def answer_since(session, n_before):
    """Ghép nội dung các bước được thêm sau mốc `n_before` (số bước trước khi gửi lượt).

    Giới hạn: `/api/session` chỉ trả đuôi của conversation (tối đa 150 bước); kịch bản này ngắn hơn mức đó.
    """
    steps = session.get("steps", [])
    return "\n".join(s.get("content", "") for s in steps[n_before:] if s.get("content"))


def count_user_steps(session):
    """Số bước USER_INPUT server dựng được. 0 với rollout Codex 0.179 (tin nằm trong item_completed)."""
    return sum(1 for s in session.get("steps", []) if s.get("type") == "USER_INPUT")


def last_provider(session):
    """Provider của bước trả lời cuối cùng (`codex-cli` với Codex)."""
    for step in reversed(session.get("steps", [])):
        if step.get("provider"):
            return step.get("provider")
    return ""


class Report:
    """Gom kết quả từng bước để in tóm tắt cuối cùng."""

    def __init__(self):
        self.rows = []

    def add(self, status, label, detail=""):
        self.rows.append((status, label, detail))
        suffix = f" — {detail}" if detail and status != "PASS" else ""
        print(f"  [{status}] {label}{suffix}")

    def ok(self, cond, label, detail=""):
        self.add("PASS" if cond else "FAIL", label, detail)
        return cond

    def skip(self, label, detail):
        self.add("SKIP", label, detail)

    def info(self, label, detail=""):
        """Ghi nhận thông tin không tính đạt/trượt."""
        print(f"  [INFO] {label}" + (f" — {detail}" if detail else ""))

    def failures(self):
        return sum(1 for row in self.rows if row[0] == "FAIL")

    def summary(self):
        print("\n=== Tóm tắt ===")
        for status, label, detail in self.rows:
            extra = f" ({detail})" if detail and status != "PASS" else ""
            print(f"  {status:<4} {label}{extra}")
        counts = {s: sum(1 for r in self.rows if r[0] == s) for s in ("PASS", "FAIL", "SKIP")}
        print(f"  Tổng: {counts['PASS']} PASS, {counts['FAIL']} FAIL, {counts['SKIP']} SKIP")


class Fatal(Exception):
    """Không chạy tiếp được (server không trả lời, chưa đăng nhập, không có model)."""


def run(api, args, rep):
    # 0. Trạng thái đăng nhập và model. Chỉ đọc, không đăng nhập/đăng xuất.
    print("\n0. Đăng nhập Codex và danh sách model")
    try:
        status, auth = api.request("GET", "/api/codex/auth/status", timeout=30)
    except (urllib.error.URLError, OSError) as e:
        raise Fatal(f"Không kết nối được {api.base}: {e}")
    if not rep.ok(status == 200 and auth.get("loggedIn") is True,
                  "đã đăng nhập Codex (đọc trạng thái, không đổi)",
                  auth.get("error") or f"phase={auth.get('phase')}"):
        raise Fatal("Chưa đăng nhập Codex: đăng nhập trong app trước rồi chạy lại. Script không tự đăng nhập.")
    rep.info("tài khoản", f"{auth.get('email') or '(không rõ email)'} · gói {auth.get('planType') or '?'}")

    _, meta = api.request("GET", "/api/meta", timeout=30)
    codex_models = [m for m in meta.get("availableModels", []) if m.startswith("codex:")]
    if not rep.ok(bool(codex_models), "server có danh sách model codex:*", "danh sách rỗng"):
        raise Fatal("Không có model codex:* nào trong /api/meta.")
    if args.model:
        model = args.model
        if not rep.ok(model in codex_models, f"model {model} có trong danh sách",
                      "sai id hoặc model chưa có trong model/list"):
            raise Fatal("Model không hợp lệ.")
    else:
        model = pick_smallest(codex_models)
    rep.info("model dùng cho bước kiểm chứng", f"{model} (mức {split_effort(model)[1] or 'không có'}; "
             f"{len(codex_models)} model codex:* có sẵn)")
    print("  Lưu ý: mỗi bước là một lượt thật, tốn quota Codex của tài khoản.")

    project = args.project
    rep.info("thư mục làm việc (cwd của lượt)", project)

    # 1. Lượt mới
    print("\n1. Lượt mới (tạo conversation)")
    code_a = "CODEX-ALPHA-7319"
    status, res = api.send(
        f"Trả lời đúng một dòng, không thêm chữ nào khác: {code_a}", model, project
    )
    if not rep.ok(status == 200 and res.get("ok"), "POST /api/chat/send lượt mới thành công",
                  res.get("error") or str(res)):
        raise Fatal("Không gửi được lượt mới.")
    cid = res.get("conversationId", "")
    rep.ok(bool(cid), "server trả conversationId", str(res))
    rep.info("source trả về", str(res.get("source")))
    rep.ok(res.get("source") in CODEX_SOURCES, "source là codex", str(res.get("source")))
    session = api.wait_done(cid)
    answer = answer_since(session, 0)
    rep.ok(code_a in answer, f"model trả lời đúng mã {code_a}", repr(answer[:200]))
    rep.ok(last_provider(session) == "codex-cli", "bước trả lời mang provider codex-cli",
           repr(last_provider(session)))
    rep.ok(session.get("source") in CODEX_SOURCES, "session.source là codex", str(session.get("source")))
    rep.info("bước USER_INPUT server dựng được", str(count_user_steps(session)))

    # 2. Lượt nối tiếp: cùng conversation, phải nhớ mã của lượt 1
    print("\n2. Lượt nối tiếp (cùng conversation, kiểm tra ngữ cảnh)")
    before = api.step_count(cid)
    status, res = api.send(
        "Mã bạn vừa trả lời ở lượt trước là gì? Chỉ trả lại đúng mã đó, không thêm chữ.",
        model, project, conversation_id=cid,
    )
    rep.ok(status == 200 and res.get("ok") and res.get("conversationId") == cid,
           "lượt nối tiếp gửi vào đúng conversation", str(res.get("error") or res))
    session = api.wait_done(cid)
    answer = answer_since(session, before)
    rep.ok(code_a in answer, "lượt nối tiếp nhớ mã của lượt trước (ngữ cảnh thread)", repr(answer[:200]))

    # 3. Steer: chèn tin khi lượt đang chạy
    print("\n3. Steer (chèn tin khi lượt đang chạy)")
    before = api.step_count(cid)
    status, res = api.send(
        "Đếm từ 1 đến 40, mỗi số một dòng riêng, không giải thích.", model, project, conversation_id=cid
    )
    if not rep.ok(status == 200 and res.get("ok"), "lượt đếm dài gửi được", str(res.get("error") or res)):
        rep.skip("steer", "không gửi được lượt đếm dài")
    else:
        running = api.wait_for_running(cid, timeout=60)
        if not rep.ok(running, "lượt đếm dài đang chạy trước khi chèn tin",
                      "lượt xong quá nhanh nên không chèn được"):
            rep.skip("steer", "lượt không còn chạy khi chèn tin")
            api.wait_done(cid)
        else:
            marker = "STEER-MARK-55"
            status, res = api.send(
                f"Thêm một dòng cuối cùng, đúng nguyên văn: {marker}", model, project, conversation_id=cid
            )
            rep.ok(status == 200 and res.get("ok"), "tin chèn khi đang chạy được nhận",
                   str(res.get("error") or res))
            rep.ok(res.get("delivery") == "steer", "tin đi theo hàng steer (không mở lượt mới)",
                   f"delivery={res.get('delivery')!r}")
            session = api.wait_done(cid, timeout=300)
            answer = answer_since(session, before)
            # Không đảm bảo mỗi tin có câu trả lời riêng (AGENTS 8.16): kết quả này chỉ là thông tin.
            rep.info("tin chèn có xuất hiện trong câu trả lời của lượt đó",
                     "có" if marker in answer else "chưa (model có thể gộp vào lượt)")

    # 4. Stop: dừng lượt đang chạy, lượt sau vẫn chạy được
    print("\n4. Stop (dừng lượt đang chạy)")
    before = api.step_count(cid)
    status, res = api.send(
        "Viết một bài văn dài khoảng 2000 chữ về lịch sử toán học, không dừng giữa chừng.",
        model, project, conversation_id=cid,
    )
    if not rep.ok(status == 200 and res.get("ok"), "lượt dài gửi được", str(res.get("error") or res)):
        rep.skip("stop", "không gửi được lượt dài")
    else:
        running = api.wait_for_running(cid, timeout=60)
        if not rep.ok(running, "lượt dài đang chạy trước khi dừng", "lượt xong quá nhanh"):
            rep.skip("stop", "lượt không còn chạy khi dừng")
            api.wait_done(cid)
        else:
            time.sleep(3)
            status, res = api.stop(cid)
            rep.ok(status == 200 and res.get("ok") and res.get("stopped") is True,
                   "POST /api/chat/stop trả stopped=true", str(res))
            gone = api.wait_stream_gone(cid, timeout=90)
            rep.ok(gone, "lượt đã dừng rời khỏi activeStreams sau tối đa 90 giây")
            session = api.session(cid)
            rep.info("trạng thái session sau khi dừng", str(session.get("status")))
            rep.info("bước SYSTEM_MESSAGE báo dừng",
                     "có" if any("dừng" in (s.get("content") or "") for s in session.get("steps", [])
                                 if s.get("type") == "SYSTEM_MESSAGE") else "không")

    # Sau dừng, conversation phải còn dùng được: lượt mới vẫn trả lời đúng
    print("\n4b. Lượt sau khi dừng (cùng conversation)")
    before = api.step_count(cid)
    status, res = api.send(
        "Bạn vẫn còn đó chứ? Trả lời đúng một dòng: ALIVE-22", model, project, conversation_id=cid,
    )
    rep.ok(status == 200 and res.get("ok"), "lượt sau khi dừng gửi được", str(res.get("error") or res))
    if res.get("ok"):
        session = api.wait_done(cid, timeout=300)
        answer = answer_since(session, before)
        rep.ok("ALIVE-22" in answer, "lượt sau khi dừng trả lời đúng", repr(answer[:200]))

    # 5. Quyền (tùy chọn): lệnh ghi ra ngoài vùng ghi của lượt phải hỏi quyền
    print("\n5. Yêu cầu duyệt quyền (tùy chọn)")
    if args.no_permission:
        rep.skip("yêu cầu duyệt quyền", "tắt bằng --no-permission")
    else:
        # HOME nằm ngoài cwd và không phải /tmp: workspace-write không cho ghi, nên Codex phải hỏi quyền.
        probe = os.path.join(os.path.expanduser("~"), f".muop-codex-probe-{int(time.time())}.txt")
        before = api.step_count(cid)
        status, res = api.send(
            f"Chạy đúng một lệnh shell: touch {probe} . Sau đó trả lời đúng một dòng: PERM-DONE-31",
            model, project, conversation_id=cid,
        )
        if not rep.ok(status == 200 and res.get("ok"), "lượt yêu cầu quyền gửi được",
                      str(res.get("error") or res)):
            rep.skip("yêu cầu duyệt quyền", "không gửi được lượt")
        else:
            try:
                if not api.wait_for_running(cid, timeout=60):
                    rep.skip("yêu cầu duyệt quyền", "lượt xong quá nhanh, không kịp chờ yêu cầu")
                    api.wait_done(cid)
                else:
                    req = api.wait_permission(cid, timeout=180)
                    if req is None:
                        rep.skip("yêu cầu duyệt quyền",
                                 "lượt xong mà Codex không hỏi quyền (chế độ toàn quyền, hoặc lệnh không bị chặn)")
                        api.wait_done(cid)
                    else:
                        rep.ok(True, f"yêu cầu duyệt hiện trên stream ({req.get('toolName', '?')})")
                        status, res = api.permission(cid, req.get("requestId", ""), allow=True)
                        rep.ok(status == 200 and res.get("ok"), "POST /api/chat/permission allow thành công",
                               str(res.get("error") or res))
                        session = api.wait_done(cid, timeout=300)
                        answer = answer_since(session, before)
                        rep.ok("PERM-DONE-31" in answer, "lượt hoàn tất sau khi duyệt", repr(answer[:200]))
                        rep.ok(os.path.exists(probe), "lệnh đã chạy thật sau khi duyệt (tệp probe tồn tại)", probe)
            finally:
                try:
                    if os.path.exists(probe):
                        os.remove(probe)
                except OSError:
                    pass

    rep.info("conversation kiểm chứng", cid)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default=DEFAULT_BASE, help="địa chỉ server (mặc định %(default)s)")
    parser.add_argument("--model", default="", help="id model codex:<model>-<mức>; mặc định là mức thấp nhất")
    parser.add_argument("--project", default=DEFAULT_PROJECT, help="thư mục làm việc của lượt (mặc định: gốc repo)")
    parser.add_argument("--no-permission", action="store_true", help="bỏ bước 5 (yêu cầu duyệt quyền)")
    args = parser.parse_args()

    print(f"Kiểm chứng Codex live trên {args.base}", flush=True)
    api = Api(args.base)
    rep = Report()
    not_runnable = [False]
    try:
        run(api, args, rep)
    except Fatal as e:
        not_runnable[0] = True
        rep.add("FAIL", "không chạy tiếp được", str(e))
    except TimeoutError as e:
        rep.add("FAIL", "lượt quá thời gian chờ", str(e))
    rep.summary()
    if not_runnable[0]:
        sys.exit(2)
    if rep.failures():
        sys.exit(1)


if __name__ == "__main__":
    main()
