#!/usr/bin/env python3
"""Kiểm thử đính kèm tệp (không phải ảnh) qua POST /api/chat/send (AGENTS.md mục 8.6k).

Chạy trên server CÔ LẬP (mục 8.23): cổng khác 8787/8788, HOME/TMPDIR tạm, CLI `claude` GIẢ
(`server/scripts/pm_isolated/fake_claude.py`, ghi nguyên prompt vào FAKE_LOG). Không gọi model thật,
không đụng daemon 8787 hay hub agy.

    python3 -I server/scripts/test_attachments_files.py            # tất cả
    python3 -I server/scripts/test_attachments_files.py --list
    python3 -I server/scripts/test_attachments_files.py --only a,limits

Cần `MUOP_TEST_SERVER_BIN` (vd. server/target-pmtest/debug/muop-agent-server, tạo bằng
`make build-pm-test-server`), nếu không harness tự build vào server/target-pmtest.

Ca: a (txt+pdf), b (ảnh+tệp hỗn hợp), c (tên nguy hiểm), d (giới hạn), e (lịch sử/fileNames), f (chỉ tệp).
"""

import argparse
import base64
import os
import re
import stat
import struct
import sys
import time
import traceback
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "pm_isolated"))

from harness import HarnessError, IsolatedServer, guard_main_server  # noqa: E402

FILE_HEADER = "[Tệp đính kèm]"
FILE_FOOTER = "Hãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời."
DEFAULT_FILE_PROMPT = "Hãy đọc các tệp đính kèm."
DEFAULT_MIXED_PROMPT = "Hãy mô tả các ảnh và đọc các tệp đính kèm."
ENTRY = re.compile(r"^- (?P<name>.*) \((?P<size>[^()]*)\) -> (?P<path>/.*)$")


def check(cond, message):
    if not cond:
        raise AssertionError(message)


# ---------------------------------------------------------------- dữ liệu thử


def png_bytes(w=8, h=8):
    """PNG hợp lệ tối thiểu (RGB, một màu) chỉ bằng thư viện chuẩn."""
    def chunk(tag, data):
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    raw = b"".join(b"\x00" + bytes([200, 30, 30]) * w for _ in range(h))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def att(name, raw, mime="application/octet-stream"):
    return {"name": name, "mimeType": mime, "dataBase64": base64.b64encode(raw).decode()}


def png_att(name="anh.png"):
    return att(name, png_bytes(), "image/png")


# ---------------------------------------------------------------- helper server


def uploads_root(srv):
    return os.path.realpath(os.path.join(srv.home, ".local", "share", "muop-agent", "uploads"))


def files_root(srv):
    return os.path.join(uploads_root(srv), "files")


def stored_files(srv):
    """Mọi tệp thường dưới uploads/files (đường dẫn thật)."""
    out = []
    root = files_root(srv)
    for base, _dirs, names in os.walk(root):
        out += [os.path.join(base, n) for n in names]
    return sorted(out)


def turn_records(srv):
    return [r for r in srv.fake_log_records() if r.get("event") == "turn"]


def turns_started(srv):
    return len(turn_records(srv))


def send(srv, prompt, attachments, cid="", client_id=None, timeout=90):
    body = {"prompt": prompt, "projectPath": srv.project, "conversationId": cid, "agentName": "",
            "model": "claude-cli:fake-pm", "images": attachments}
    if client_id:
        body["clientMessageId"] = client_id
    return srv.post("/api/chat/send", body, timeout=timeout)


def send_ok(srv, prompt, attachments):
    st, res = send(srv, prompt, attachments)
    check(st == 200 and res.get("ok") and res.get("conversationId"), f"gửi lỗi: {st} {res}")
    cid = res["conversationId"]
    session = srv.wait_turn_done(cid, timeout=60)
    return cid, session


def turn_with(srv, token):
    """Bản ghi `turn` của fake mà phần chữ chứa `token` (đúng một lượt)."""
    hits = [r for r in turn_records(srv) if token in (r.get("prompt_full") or "")]
    check(len(hits) == 1, f"mong đợi đúng 1 lượt chứa {token!r}, có {len(hits)}")
    return hits[0]


def parse_block(prompt):
    """Tách khối `[Tệp đính kèm]` thành (phần chữ trước khối, [(tên, kích thước, đường dẫn)], có footer)."""
    marker = "\n\n" + FILE_HEADER + "\n"
    check(marker in prompt, f"prompt không có khối {FILE_HEADER}: {prompt[-300:]!r}")
    head, tail = prompt.split(marker, 1)
    entries, footer = [], False
    for line in tail.split("\n"):
        m = ENTRY.match(line)
        if m:
            entries.append((m["name"], m["size"], m["path"]))
        elif line == FILE_FOOTER:
            footer = True
    return head, entries, footer


def assert_safe_file(srv, path, content=None):
    """Tệp nằm trong uploads/files/<id>/<tên>, quyền không có bit thực thi (0600), nội dung đúng."""
    real = os.path.realpath(path)
    root = os.path.realpath(files_root(srv))
    check(os.path.isabs(path), f"đường dẫn không tuyệt đối: {path}")
    check(real == path or os.path.realpath(os.path.dirname(path)) + "/" + os.path.basename(path) == real,
          f"đường dẫn đi qua liên kết: {path} -> {real}")
    check(real.startswith(root + os.sep), f"{real} nằm ngoài {root}")
    check(os.path.dirname(os.path.dirname(real)) == root, f"không ở dạng files/<id>/<tên>: {real}")
    mode = stat.S_IMODE(os.stat(real).st_mode)
    check(mode & 0o111 == 0, f"tệp có bit thực thi: {oct(mode)}")
    check(mode == 0o600, f"quyền khác 0600: {oct(mode)}")
    if content is not None:
        with open(real, "rb") as f:
            check(f.read() == content, f"nội dung {real} không khớp")


def user_steps(session):
    return [s for s in session.get("steps", []) if s.get("type") == "USER_INPUT"]


# ---------------------------------------------------------------- các ca


def case_txt_pdf(srv):
    """a: .txt và .pdf giả: lưu dưới uploads/files, không bit thực thi, prompt có khối đúng đường dẫn và tên gốc."""
    txt = "xin chào, đây là ghi chú\n".encode()
    pdf = b"%PDF-1.4\n%fake pdf\n1 0 obj<<>>endobj\n"
    cid, _ = send_ok(srv, "ATT-A đọc giúp hai tệp", [att("ghi chú.txt", txt, "text/plain"),
                                                  att("báo cáo.pdf", pdf, "application/pdf")])
    rec = turn_with(srv, "ATT-A")
    head, entries, footer = parse_block(rec["prompt_full"])
    check(head == "ATT-A đọc giúp hai tệp", f"phần chữ trước khối bị đổi: {head!r}")
    check(footer, "thiếu dòng chỉ dẫn cuối khối")
    check([e[0] for e in entries] == ["ghi chú.txt", "báo cáo.pdf"], f"tên gốc trong khối: {entries}")
    assert_safe_file(srv, entries[0][2], txt)
    assert_safe_file(srv, entries[1][2], pdf)
    check(os.path.basename(entries[0][2]) == "ghi chú.txt", "tên tệp đã lưu không giữ tên gốc hợp lệ")
    check(entries[0][2] != entries[1][2], "hai tệp trùng đường dẫn")
    check(rec["image_blocks"] == 0, f"tệp không phải ảnh bị đưa thành block image: {rec['image_blocks']}")
    return cid


def case_mixed(srv):
    """b: ảnh + tệp: ảnh vẫn là block image gửi cho CLI, tệp nằm trong khối, ảnh không nằm trong khối."""
    txt = b"abc\n"
    # Tệp tên .png nhưng nội dung không phải ảnh: server phân loại theo nội dung, nên là tệp
    fake_png = b"day khong phai anh"
    send_ok(srv, "ATT-B hỗn hợp", [png_att("that.png"), att("ghi.txt", txt, "text/plain"),
                                 att("gia-anh.png", fake_png, "image/png")])
    rec = turn_with(srv, "ATT-B")
    check(rec["image_blocks"] == 1, f"mong đợi đúng 1 block image, có {rec['image_blocks']}")
    _, entries, footer = parse_block(rec["prompt_full"])
    check(footer, "thiếu footer")
    check([e[0] for e in entries] == ["ghi.txt", "gia-anh.png"], f"khối tệp phải có 2 tệp, không có ảnh thật: {entries}")
    assert_safe_file(srv, entries[0][2], txt)
    assert_safe_file(srv, entries[1][2], fake_png)
    check("that.png" not in rec["prompt_full"], "ảnh thật bị liệt kê trong khối tệp")


def case_dangerous_names(srv):
    """c: tên chứa `..`, dấu `/`, `\\`, rỗng, ký tự điều khiển: tệp vẫn nằm trong uploads/files/<id>/."""
    names = ["../../x", "", "../../../etc/passwd", "..\\..\\y.dll", "..", "a/b/c.txt", "t\u0007ab\n.txt"]
    items = [att(n, f"nội dung {i}".encode()) for i, n in enumerate(names)]
    before = set(stored_files(srv))
    send_ok(srv, "ATT-C tên nguy hiểm", items)
    rec = turn_with(srv, "ATT-C")
    _, entries, _ = parse_block(rec["prompt_full"])
    check(len(entries) == len(names), f"số tệp trong khối {len(entries)} != {len(names)}: {entries}")
    for i, (shown, _size, path) in enumerate(entries):
        assert_safe_file(srv, path, f"nội dung {i}".encode())
        base = os.path.basename(path)
        check(base and not any(ch in base for ch in "/\\:*?\"<>|"), f"tên tệp lưu còn ký tự cấm: {base!r}")
        check(".." not in base and not base.startswith("."), f"tên tệp lưu còn `..`: {base!r}")
        check(shown.strip() != "", f"tên hiển thị trong khối rỗng cho mục {i}")
    check(os.path.basename(entries[0][2]) == "x", f"../../x phải còn `x`: {entries[0][2]}")
    check(os.path.basename(entries[2][2]) == "passwd", f"{entries[2][2]}")
    check(os.path.basename(entries[1][2]).startswith("tep-"), f"tên rỗng phải thành tep-<n>: {entries[1][2]}")
    # Không tệp nào được tạo ngoài uploads/files (kể cả `../../x` tính từ thư mục lưu)
    new = set(stored_files(srv)) - before
    check(len(new) == len(names), f"số tệp mới dưới files/ {len(new)} != {len(names)}")
    for base_dir in (uploads_root(srv), os.path.dirname(uploads_root(srv)), srv.home, srv.project):
        for stray in ("x", "passwd", "y.dll"):
            p = os.path.join(base_dir, stray)
            check(not os.path.exists(p), f"tệp lọt ra ngoài: {p}")
    leaked = [n for n in os.listdir(uploads_root(srv)) if n != "files" and not n.endswith((".png", ".jpg"))]
    check(not leaked, f"uploads có mục lạ: {leaked}")


def case_limits(srv):
    """d: 11 đính kèm, 7 ảnh, tệp > 20 MB: lỗi tiếng Việt, không tạo lượt provider, không để lại tệp."""
    turns0 = turns_started(srv)
    files0 = stored_files(srv)

    def reject(label, items, needles, prompt="ATT-D giới hạn"):
        st, res = send(srv, prompt, items)
        check(not (st == 200 and res.get("ok")), f"{label}: server không từ chối: {st} {res}")
        err = res.get("error") or ""
        check(err, f"{label}: không có thông báo lỗi: {res}")
        for n in needles:
            check(n in err, f"{label}: lỗi {err!r} thiếu {n!r}")
        check(err != err.encode("ascii", "ignore").decode(), f"{label}: lỗi không phải tiếng Việt: {err!r}")
        check(turns_started(srv) == turns0, f"{label}: vẫn khởi chạy provider")
        check(stored_files(srv) == files0, f"{label}: tin bị từ chối vẫn để lại tệp")
        return res

    reject("11 đính kèm", [att(f"f{i}.txt", b"x") for i in range(11)], ["Tối đa 10"])
    reject("7 ảnh", [png_att(f"i{i}.png") for i in range(7)], ["Tối đa 6 ảnh"])
    big = b"\x07" * (20 * 1024 * 1024 + 1)
    reject("tệp > 20 MB", [att("nho.txt", b"ok"), att("to.bin", big)], ["to.bin", "20 MB"])
    # Sát giới hạn thì được: đúng 10 đính kèm
    ten = [att(f"v{i}.txt", f"{i}".encode()) for i in range(10)]
    send_ok(srv, "ATT-D đủ 10", ten)
    _, entries, _ = parse_block(turn_with(srv, "ATT-D đủ 10")["prompt_full"])
    check(len(entries) == 10, f"đúng 10 tệp phải được nhận, có {len(entries)}")
    # Đúng 6 ảnh + 4 tệp = 10 cũng được
    send_ok(srv, "ATT-D 6 ảnh 4 tệp", [png_att(f"p{i}.png") for i in range(6)]
            + [att(f"w{i}.txt", b"w") for i in range(4)])
    rec = turn_with(srv, "ATT-D 6 ảnh 4 tệp")
    check(rec["image_blocks"] == 6, f"6 ảnh phải thành 6 block image: {rec['image_blocks']}")
    check(len(parse_block(rec["prompt_full"])[1]) == 4, "4 tệp phải nằm trong khối")


def case_history(srv):
    """e: GET /api/session: bước người dùng không còn chữ `[Tệp đính kèm]`, có fileNames đúng, giữ chữ gốc."""
    cid, session = send_ok(srv, "ATT-E xem lại lịch sử", [att("một.txt", b"1", "text/plain"),
                                                         att("hai bản.pdf", b"%PDF-1.4\n", "application/pdf")])
    for label, s in (("sau lượt", session), ("tải lại", srv.session(cid))):
        users = user_steps(s)
        check(len(users) == 1, f"{label}: cần đúng 1 bước người dùng, có {len(users)}")
        step = users[0]
        text = step.get("content") or ""
        check(FILE_HEADER not in text and "->" not in text and "uploads" not in text,
              f"{label}: nội dung còn lộ khối tệp/đường dẫn: {text!r}")
        check(text.strip() == "ATT-E xem lại lịch sử", f"{label}: chữ gốc bị đổi: {text!r}")
        check(step.get("fileNames") == ["một.txt", "hai bản.pdf"], f"{label}: fileNames = {step.get('fileNames')}")
    # Prompt gửi cho CLI vẫn có khối (chỉ lịch sử hiển thị bị gỡ)
    check(FILE_HEADER in turn_with(srv, "ATT-E")["prompt_full"], "CLI không nhận khối tệp")
    # Lượt nối tiếp không đính kèm: không có fileNames
    st, res = send(srv, "ATT-E lượt hai", [], cid)
    check(st == 200 and res.get("ok"), f"lượt nối tiếp lỗi: {st} {res}")
    s2 = srv.wait_turn_done(cid, timeout=60)
    steps = [u for u in user_steps(s2) if "lượt hai" in (u.get("content") or "")]
    check(len(steps) == 1 and not steps[0].get("fileNames"), f"lượt không đính kèm có fileNames: {steps}")


def case_file_only(srv):
    """f: tin chỉ có tệp, không chữ: chạy với câu mặc định; lịch sử không còn khối, có fileNames."""
    # Không dùng token trong prompt (prompt rỗng): nhận diện lượt qua tên tệp duy nhất
    cid, session = send_ok(srv, "", [att("chi-tep-f.txt", b"noi dung\n", "text/plain")])
    hits = [r for r in turn_records(srv) if "chi-tep-f.txt" in (r.get("prompt_full") or "")]
    check(len(hits) == 1, f"mong đợi 1 lượt, có {len(hits)}")
    head, entries, footer = parse_block(hits[0]["prompt_full"])
    check(head == DEFAULT_FILE_PROMPT, f"câu mặc định sai: {head!r}")
    check(footer and [e[0] for e in entries] == ["chi-tep-f.txt"], f"khối: {entries}")
    assert_safe_file(srv, entries[0][2], b"noi dung\n")
    users = user_steps(srv.session(cid))
    check(len(users) == 1, f"cần 1 bước người dùng, có {len(users)}")
    check((users[0].get("content") or "").strip() == DEFAULT_FILE_PROMPT, f"nội dung lịch sử: {users[0].get('content')!r}")
    check(users[0].get("fileNames") == ["chi-tep-f.txt"], f"fileNames: {users[0].get('fileNames')}")
    # Chỉ ảnh + tệp (không chữ): câu mặc định hỗn hợp
    send_ok(srv, "", [png_att("anh-f.png"), att("tep-hon-hop-f.txt", b"h")])
    mixed = [r for r in turn_records(srv) if "tep-hon-hop-f.txt" in (r.get("prompt_full") or "")]
    check(len(mixed) == 1 and mixed[0]["prompt_full"].startswith(DEFAULT_MIXED_PROMPT),
          f"câu mặc định hỗn hợp sai: {[m['prompt_full'][:80] for m in mixed]}")
    check(mixed[0]["image_blocks"] == 1, "ảnh phải thành block image")


CASES = [
    ("a", case_txt_pdf),
    ("b", case_mixed),
    ("c", case_dangerous_names),
    ("limits", case_limits),
    ("history", case_history),
    ("fileonly", case_file_only),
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
    srv = IsolatedServer(name="attfiles")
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
    print(f"PASS={sum(r[1] == 'PASS' for r in results)} FAIL={len(failed)}")
    return 1 if failed or not ok else 0


if __name__ == "__main__":
    sys.exit(main())
