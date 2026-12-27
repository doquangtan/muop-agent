# Ghi chú phát hành Mướp Agents 1.1.28 (build 28)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.28:
• Chọn tài khoản agy khi chat; agy trên Linux chạy trong môi trường tách theo tài khoản.
• Cập nhật ứng dụng trên điện thoại.
• PM Mode: chọn tài khoản và model cho điều phối viên, khóa khung chat khi kế hoạch đang chạy.
</vi-VN>

<en-US>
Version 1.1.28:
• Pick an agy account when chatting; on Linux, agy runs in an environment separated per account.
• In-app update on mobile.
• PM Mode: pick the account and model for the coordinator; chat is locked while a plan runs.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Tài khoản agy khi chat**: chọn tài khoản agy cho từng lượt (`agy_account_picker`).
- **Sandbox agy theo tài khoản (Linux, bwrap)**: HOME riêng cho từng tài khoản, hub và scanner theo tài khoản (`server/src/agy_sandbox/`, mục 8.31).
- **Cập nhật ứng dụng trên điện thoại**: mục cập nhật máy chủ trên màn hình di động (`mobile_update_section`).
- **PM Mode theo tài khoản**: chọn tài khoản và model cho điều phối viên (`delegation/account_model`).

### Cải thiện
- Khóa khung chat khi kế hoạch PM đang chạy (giao diện và trạng thái khóa).
- Sửa xác thực và trạng thái tài khoản agy, cập nhật scanner lịch sử và chỉ mục transcript.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng đầy đủ: sandbox agy trên máy thật; chọn tài khoản agy khi chat với tài khoản thật; cập nhật OTA trên điện thoại; PM với model thật.
