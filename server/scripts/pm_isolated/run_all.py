#!/usr/bin/env python3
"""python3 -I server/scripts/pm_isolated/run_all.py [--list] [--only a,slots,3]"""

import argparse
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import traceback
from collections import Counter

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import harness
from scenarios import Abort, Ctx, SCENARIOS, SetupError

CODES = {"PASS": 0, "FAIL": 1, "KNOWN_GAP": 3, "KNOWN_BUG": 4}


def child(case):
    ctx = Ctx(case[0])
    setup_failed = False
    try:
        case[-1](ctx)
    except Abort:
        pass
    except SetupError as exc:
        setup_failed = True
        ctx.check("khởi tạo", False, exc)
    except Exception:
        traceback.print_exc()
        ctx.check("ngoại lệ", False)
    finally:
        ctx.finish()
    return 2 if setup_failed else CODES[ctx.verdict()]


def run_case(case, binary, timeout):
    letter, _, name, title, limit, _ = case
    print(f"\n[{letter}] {name} — {title}", flush=True)
    # Mỗi tiến trình con tạo toàn bộ server trong một TMPDIR riêng. Cha dọn được
    # cả khi con hết giờ giữa lúc Popen, trước khi kịp lưu PID hay chạy atexit.
    with tempfile.TemporaryDirectory(prefix=f"muop-live-{letter}-") as tmp:
        env = dict(os.environ, TMPDIR=tmp, MUOP_TEST_SERVER_BIN=binary)
        env.pop("MUOP_TEST_KEEP_ROOT", None)
        proc = subprocess.Popen([sys.executable, "-I", __file__, "--child", letter], env=env)
        code = 1
        try:
            code = proc.wait(timeout=timeout or limit)
        except subprocess.TimeoutExpired:
            print(f"  [FAIL] Hết {timeout or limit}s", flush=True)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            for root in Path(tmp).glob(f"muop-pmtest-{letter}-*"):
                if root.is_symlink() or not root.is_dir():
                    continue
                pids = harness.procs_of_root(str(root))
                harness.terminate(pids, grace=0.5)
                left = harness.procs_of_root(str(root))
                if left or code in (0, 3, 4):
                    print(f"  [FAIL] Dọn sót {root}, PID {pids}, còn sống {left}")
                    code = 1
        return code


DEFAULT_RESULTS = os.path.join(tempfile.gettempdir(), "pm_isolated_results.jsonl")


def private_binary():
    """Chép binary server thử sang thư mục tạm riêng: cargo của người khác có thể ghi đè target-pmtest giữa chừng."""
    src = os.environ.get("MUOP_TEST_SERVER_BIN") or harness.server_binary()
    holder = tempfile.mkdtemp(prefix="muop-pmbin-")
    dst = os.path.join(holder, "muop-agent-server")
    shutil.copy2(src, dst)
    os.chmod(dst, 0o755)
    return holder, dst


def main_check(guard, wait=60):
    """Đối chiếu server gốc. Daemon có thể bị restart ngoài ý muốn: PID đổi chỉ GHI CHÚ khi cổng 8787 vẫn trả 200.
    FAIL chỉ khi 8787 không trả 200 sau khi chờ tối đa `wait` giây (đủ cho một lần restart)."""
    deadline = time.monotonic() + wait
    while True:
        status = harness.http_status(f"http://127.0.0.1:{harness.MAIN_PORT}/api/ping")
        if status == 200 or time.monotonic() >= deadline:
            break
        time.sleep(1)
    now = harness.guard_main_server()
    problems, notes = [], []
    if status != 200:
        problems.append(f"cổng 8787 không trả 200 sau {wait}s chờ (trạng thái {status})")
    if guard.pid != now.pid:
        notes.append(f"PID server gốc đổi {guard.pid} -> {now.pid}: daemon bị restart ngoài bộ test "
                     "(harness chỉ kill PID mang MUOP_ISOLATED_ROOT của chính nó), không tính FAIL")
    changed = {t: (guard.db.get(t), n) for t, n in now.db.items() if guard.db.get(t) != n}
    if changed:
        notes.append(f"dòng DB gốc đổi (hoạt động bình thường của daemon): {sorted(changed)}")
    return (not problems), {"before": {"pid": guard.pid, "status": guard.status},
                            "after": {"pid": now.pid, "status": status}, "problems": problems, "notes": notes}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="liệt kê kịch bản")
    parser.add_argument("--only", action="append", help="chữ cái, tên hoặc số nhóm, ngăn bằng dấu phẩy")
    parser.add_argument("--timeout", type=int, help="giới hạn giây cho từng ca, gồm cả restart và dọn dẹp")
    parser.add_argument("--results", default=DEFAULT_RESULTS,
                        help="file JSONL ghi kết quả từng ca ngay khi xong (mặc định %(default)s)")
    parser.add_argument("--child", help=argparse.SUPPRESS, choices=[c[0] for c in SCENARIOS])
    args = parser.parse_args()
    if args.child:
        return child(next(c for c in SCENARIOS if c[0] == args.child))
    if args.timeout is not None and args.timeout <= 0:
        parser.error("--timeout phải dương")
    only = {part.strip().lower() for arg in args.only or [] for part in arg.split(",")}
    keys = [{c[0], str(c[1]), c[2]} for c in SCENARIOS]
    unknown = only.difference(*keys)
    if unknown:
        parser.error(f"Không có ca hoặc nhóm {sorted(unknown)}")
    cases = [c for c, k in zip(SCENARIOS, keys) if not only or k & only]
    if args.list:
        for letter, group, name, title, limit, _ in cases:
            print(f"{letter}  nhóm {group}  {name:24} {args.timeout or limit}s  {title}")
        return 0

    guard = harness.guard_main_server()
    rows = []
    result = 0
    started = time.monotonic()
    holder = None
    try:
        holder, binary = private_binary()
        print(f"[run_all] binary riêng: {binary}; kết quả ghi dần vào {args.results}", flush=True)
        for case in cases:
            start = time.monotonic()
            code = run_case(case, binary, args.timeout)
            status = next((s for s, n in CODES.items() if n == code), "FAIL")
            elapsed = time.monotonic() - start
            rows.append((case[0], case[2], status, elapsed))
            try:
                with open(args.results, "a", encoding="utf-8") as f:
                    f.write(json.dumps({"ts": time.strftime("%H:%M:%S"), "case": case[0], "group": case[1],
                                        "name": case[2], "status": status, "seconds": round(elapsed, 1)},
                                       ensure_ascii=False) + "\n")
            except OSError:
                pass
            if code == 2:
                result = 2
                break
            if status == "FAIL":
                result = 1
    except (harness.HarnessError, OSError) as exc:
        print(f"[FAIL] Không dựng được môi trường thử — {exc}", file=sys.stderr)
        rows.append(("-", "khởi tạo", "FAIL", time.monotonic() - started))
        result = 2
    finally:
        if holder:
            shutil.rmtree(holder, ignore_errors=True)
        ok, report = main_check(guard)
        if not ok:
            rows.append(("-", "guard_main_server", "FAIL", 0))
        print("\nCa  Tên                       Kết quả       Giây")
        for letter, name, status, elapsed in rows:
            print(f"{letter}   {name:24}  {status:10}  {elapsed:6.1f}")
        counts = Counter(row[2] for row in rows)
        print("  ".join(f"{k}={counts[k]}" for k in CODES), f"  Tổng {time.monotonic()-started:.1f}s")
        print(f"8787  {report['before']} -> {report['after']}")
        for note in report["notes"]:
            print(f"[INFO] {note}")
        if not ok:
            print("[FAIL]", *report["problems"])
            result = result or 1
    return result


if __name__ == "__main__":
    sys.exit(main())
