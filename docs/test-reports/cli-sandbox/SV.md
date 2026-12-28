# SV · Kiểm thử đối chiếu sandbox Claude/Codex

Ngày chạy 2026-12-28. Trạng thái **done** cho phần script đối chiếu và ma trận server giả. Bộ Rust và Flutter vẫn có lỗi có sẵn được ghi ở các mục bên dưới; lượt này **không chạy lại** cargo hay flutter, chỉ ghi kết quả của lần chạy trước theo yêu cầu.

Phạm vi sửa: chỉ `server/scripts/test_cli_sandbox_parity.py` (không thay đổi, script đã đúng với mục tiêu) và tài liệu này. Không sửa mã sản xuất, không đăng nhập, không gửi lượt thật, không restart daemon, không kill tiến trình thật.

## 1. Kết quả Rust (lần chạy trước, chưa chạy lại)

Chạy trong `server/` với Cargo từ `~/.cargo/bin`.

| Lệnh | Kết quả |
| --- | --- |
| `cargo fmt --check` | PASS, mã 0 |
| `cargo check --tests` | PASS, mã 0, 45 cảnh báo |
| `cargo test --bin muop-agent-server -- --test-threads=1` | FAIL, mã 101, 1386 đạt, 1 lỗi, 11 bỏ qua theo cấu hình test, 80,31 giây |

Lỗi duy nhất: `agy_sandbox::bwrap::tests::integration_private_bus_is_visible_inside_sandbox` ([bwrap.rs:1467](../../../server/src/agy_sandbox/bwrap.rs#L1467)). `ensure_session` báo `gnome-keyring-daemon của tài khoản it-bus không khởi động được`, nhánh [keyring.rs:619](../../../server/src/agy_sandbox/keyring.rs#L619).

Phân loại: **flaky do môi trường khi chạy cả bộ song song, không phải hồi quy của sandbox Claude/Codex.** PM đã chạy riêng test này và kết quả PASS trong 0,5 giây. Test này thuộc sandbox agy, được thêm từ commit `3474e1d`. Chưa xác định được nguyên nhân gốc trong lần chạy song song (log đuôi rỗng). Để xác nhận hẳn: chạy riêng test này, rồi chạy lại toàn bộ bộ test bằng `--test-threads=1`.

## 2. Kết quả Flutter (lần chạy trước, chưa chạy lại)

Chạy ở gốc kho với Flutter từ `~/flutter/bin`.

| Lệnh | Kết quả |
| --- | --- |
| `flutter analyze` | PASS, mã 0, `No issues found!`, 13,7 giây |
| `flutter test` | FAIL, mã 1, 1242 đạt, 1 bỏ qua, 5 lỗi, khoảng 64 giây |

| Ca lỗi | Phân loại |
| --- | --- |
| [pm_decision_card_test.dart:390](../../../test/pm_decision_card_test.dart#L390) · Hủy plan, desktop và mobile 360×640 | Có sẵn. Fixture giữ cổng trên `rejectPlan`, còn thẻ gọi `cancelPlan`. Worker F3 đã xác nhận lỗi y hệt trên HEAD sạch. Không liên quan sandbox. |
| [pm_plan_states_test.dart:403](../../../test/pm_plan_states_test.dart#L403) · Hủy plan, desktop và mobile 360×640 | Có sẵn, cùng nguyên nhân. Fixture chờ `rejectPlan` trong khi luồng thật gọi `cancelPlan`. Worker F3 đã xác nhận trên HEAD sạch. |
| [tokens_and_git_commit_test.dart:415](../../../test/tokens_and_git_commit_test.dart#L415) · chip In/Out token và Banner Task | Có sẵn, worker F3 đã xác nhận trên HEAD sạch. Test dựa vào `footerRow.at(1)`, chưa kết luận được lỗi bố cục hay lỗi fixture. |

Ca Flutter được bỏ qua cần `MUOP_LIVE_SESSION=<đường dẫn JSON session>`.

## 3. Script đối chiếu: kiểm tra lượt này

### 3.1. Lệnh đã chạy

```bash
python3 -I server/scripts/test_cli_sandbox_parity.py --help
```

Kết quả: mã 0. Đầu ra có `--provider {claude,codex}`, `--account ACCOUNT`, `--server SERVER`, `--live-chat`.

### 3.2. Fixture đã sửa

Lỗi `FileExistsError` ở dòng 144 nằm trong harness fixture chạy từ stdin của lượt trước, không nằm trong script. Nguyên nhân: harness gọi `symlink_to` cho `.ssh` đã tồn tại từ tổ hợp trước. Cách sửa trong harness mới:

- Mỗi kịch bản có một thư mục tạm riêng (`scn-*`), HOME riêng, và một tài khoản `sb-<12 hex>` riêng, nên không tái dùng symlink.
- Symlink `.ssh` và `.git-credentials` chỉ tạo khi cờ tương ứng bật, và chỉ trong thư mục profile của kịch bản đó.
- Server giả chạy trên `127.0.0.1` cổng ngẫu nhiên, không đụng daemon thật (`:8787`, `:8788`).
- Tiến trình `bwrap` giả là Python có `argv[0]=bwrap`, cùng uid, cùng cờ `--setenv HOME`, `--bind`, `--ro-bind-try` và `--`. Nó tự thoát sau 60 giây, harness không kill tiến trình nào.
- Một shim `bwrap` thay cho bwrap thật trên PATH của fixture, chỉ áp dụng `--setenv` và `--bind` rồi `exec` lệnh sau `--`. Kết quả mục 5 vì thế chỉ kiểm logic của script với layout fixture, **không** kiểm cách ly thật của bwrap.

Harness nằm ngoài repo (`/tmp/sv-fixture-k6Qqoe/harness.py`) và không được commit, theo phạm vi file được phép. Nếu cần lặp lại kiểm tra này, nên chuyển harness vào `server/scripts/` trong một lượt riêng.

### 3.3. Ma trận server giả (cả Claude và Codex)

Lệnh: `python3 -I harness.py <script> <work>`. Log đầy đủ: `/tmp/sv-fixture-k6Qqoe/run2.log`. Kết quả cuối: **0 kịch bản lệch** so với mã thoát và số POST mong đợi.

| Kịch bản | Mã thoát (mong) | Claude P/F/S | Codex P/F/S | POST `/api/chat/send` | Ghi chú |
| --- | :---: | :---: | :---: | :---: | --- |
| `sem_bwrap` | 0 | 4/0/5 | 4/0/5 | 0 | Không có bwrap: mục 5 SKIP |
| `bwrap_day_du` | 0 | 7/0/2 | 7/0/2 | 0 | 5b, 5c, 5d PASS; 5a SKIP vì cargo, node, flutter không có trong PATH |
| `bwrap_live` | 0 | 9/0/1 | 9/0/1 | 1 | Lượt mô phỏng: completed, câu trả lời khớp, tệp trong gốc sandbox |
| `live_khong_bwrap` | 0 | 6/0/4 | 6/0/4 | 1 | `--live-chat` không có bwrap: mục 6 PASS, 6b PASS |
| `live_sai_tai_khoan` | 1 | 8/1/1 | 8/1/1 | 1 | Session trả `cliAccountId` khác: mục 6 FAIL |
| `live_ghi_vao_main` | 1 | 8/1/1 | 8/1/1 | 1 | Tệp conversation xuất hiện trong gốc Main: 6b FAIL |
| `live_gian_doan` | 1 | 7/1/1 | 7/1/1 | 1 | Session `interrupted`: mục 6 FAIL, không kiểm tra lịch sử |
| `sai_chia_se_git` | 1 | 6/1/2 | 6/1/2 | 0 | `shareGit=true` nhưng thiếu `.git-credentials` trong sandbox: 5b FAIL |
| `thieu_truong_va_quyen_main` | 1 | 1/3/5 | 1/3/5 | 0 | Thiếu `shareGit`/`shareSsh`, quota rỗng, quyền `main`: FAIL ở 1, 3, 4 |
| `chua_dang_nhap` | 1 | 1/1/7 | 1/1/7 | 0 | Mục 1 FAIL "chưa đăng nhập", các mục còn lại SKIP |

Tham số và `--help`, mỗi provider chạy một lượt:

| Trường hợp | Mã thoát (mong) | Kết quả |
| --- | :---: | --- |
| `--account sb-XYZ` (sai định dạng) | 2 | Claude và Codex đều 2 |
| `--server http://user:<credential giả>@127.0.0.1:9` | 2 | Claude và Codex đều 2; chuỗi credential giả không xuất hiện trong đầu ra |
| `--provider foo` | 2 | 2 |
| `--help` | 0 | 0 |

Kiểm tra rò rỉ: trong mọi lượt, đầu ra stdout và stderr không chứa email giả, token giả, credential giả, hoặc đường dẫn thư mục tạm. Số lượt kiểm: 20 kịch bản server giả, 6 lượt tham số/help.

Cách đọc số liệu: tổng PASS/FAIL/SKIP ở mỗi kịch bản đúng với `Tổng:` của script. Kết quả Claude và Codex trùng nhau ở mọi kịch bản, vì fixture dùng cùng logic script, chỉ khác tên provider, tiền tố model và thư mục sandbox.

## 4. Phần chưa kiểm chứng

- **Live OAuth và đăng nhập thật**: chưa kiểm. Script không đăng nhập hộ và fixture không gọi OAuth.
- **bwrap thật và cách ly thật**: chưa kiểm. Mục 5 chỉ kiểm logic đối chiếu trên layout fixture. Cần chạy trên máy Linux cùng người dùng với daemon, với tiến trình bwrap của tài khoản đang chạy.
- **Lượt Claude và Codex thật**: chưa gửi. Cần người dùng đồng ý tốn quota, rồi chạy `--live-chat` với tài khoản thật.
- **Đường dẫn `/proc` của tiến trình thật**: chưa kiểm, vì không có tiến trình bwrap thật của tài khoản sb-* trong lượt này.
- **Công cụ trong sandbox (5a)**: cargo, node và flutter không có trong PATH của shell chạy kiểm tra, nên mục 5a SKIP ở mọi kịch bản có bwrap. Đây là SKIP hợp lệ theo định nghĩa của script, không phải PASS.
- **Nhánh timeout của live (420 giây)**: chưa kiểm, vì cần chờ 7 phút. Các nhánh `interrupted` và sai tài khoản đã kiểm.
- **Bộ Rust và Flutter**: không chạy lại trong lượt này. Các lỗi ở mục 1 và 2 là kết quả lần trước.

## 5. Khuyến nghị

1. Chạy riêng `integration_private_bus_is_visible_inside_sandbox` và toàn bộ `cargo test --bin muop-agent-server -- --test-threads=1` để xác nhận flaky. Thuộc phạm vi worker Rust/hạ tầng.
2. Sửa hai test PM trong Flutter để chặn `cancelPlan` bằng completer và kiểm tra callback, nút khóa, GET đối soát. Thuộc phạm vi worker Flutter. Chạy `flutter test test/pm_decision_card_test.dart test/pm_plan_states_test.dart`.
3. Xác định footer trong `tokens_and_git_commit_test.dart` bằng key hoặc kiểm số hàng tổ tiên trước khi chọn index. Đối chiếu [blocks.dart:1187](../../../lib/features/chat/presentation/canvas/blocks.dart#L1187).
4. Đưa harness fixture vào `server/scripts/` trong một lượt riêng để lặp lại ma trận được.
5. Chạy `--account sb-xxxxxxxxxxxx` trên daemon thật (không `--live-chat`) khi người dùng chọn thời điểm restart. Mục 5 chỉ có ý nghĩa khi có bwrap thật.
