# Ghi chú phát hành Mướp Agents 1.1.40 (build 40)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.40:
• Cập nhật ứng dụng: nút sao chép lệnh cài đặt rõ ràng hơn.
• Kết nối qua proxy tự nối lại khi đường truyền bị treo.
• Cải thiện cài đặt máy chủ và khung chạy lệnh.
</vi-VN>

<en-US>
Version 1.1.40:
• App updates: clearer install command button.
• Proxy tunnel reconnects automatically when the connection stalls.
• Improved server settings and the run command dialog.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Nút sao chép lệnh cài đặt** trong phần cập nhật (`lib/features/update/presentation/install_command_button.dart`).

### Sửa
- **Tự nối lại tunnel proxy** khi kết nối treo: keepalive WebSocket Ping và timeout (`server/src/proxy_tunnel/connector.rs`, commit `4ff130f`).
- Phần cập nhật ứng dụng và máy chủ (`client_update_section.dart`, `update_section.dart`).
- Khung chạy lệnh, terminal SSH và cài đặt máy chủ được chỉnh lại nhỏ.
- Thẻ cài uinput trên Linux và nút đánh thức máy chủ.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: tunnel proxy tự nối lại trên mạng thật bị gián đoạn; nút sao chép lệnh cài đặt trên máy thật; cài thật `.deb`/`.pkg` và cập nhật OTA.
