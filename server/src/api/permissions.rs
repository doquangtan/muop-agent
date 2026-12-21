//! Quyền macOS của máy chủ cho màn Cài đặt: trạng thái bốn quyền, yêu cầu quyền (hộp thoại hệ thống) và mở đúng
//! trang Quyền riêng tư. Trên máy không phải macOS trả `supported: false` và không có mục nào.
//!
//! Vòng tự động khi khởi động nằm ở `screen::mac_permissions`. API này chỉ làm đúng việc người dùng bấm, không tự
//! mở hộp thoại hay trang Cài đặt. Quyền gắn với binary máy chủ trong bundle nên trạng thái đọc từ chính tiến trình này.

use axum::{
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::infra::platform::{self, IS_MACOS};
use crate::screen::mac_input;
use crate::screen::mac_permissions::{read_granted, Granted};

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PermissionItem {
    pub id: &'static str,
    pub label: &'static str,
    pub hint: &'static str,
    pub granted: bool,
    /// Có hộp thoại hệ thống để hỏi quyền. Quyền không có thì chỉ mở được trang Cài đặt.
    pub can_request: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PermissionsReport {
    pub ok: bool,
    pub supported: bool,
    pub platform: &'static str,
    pub items: Vec<PermissionItem>,
}

/// Các mục quyền theo thứ tự hiển thị. Hàm thuần để kiểm thử.
pub fn build_items(g: Granted) -> Vec<PermissionItem> {
    vec![
        PermissionItem {
            id: "screenRecording",
            label: "Ghi màn hình",
            hint: "Để xem màn hình máy này từ app khác. Nếu bật rồi mà vẫn báo chưa cấp, khởi động lại máy chủ.",
            granted: g.screen,
            can_request: true,
        },
        PermissionItem {
            id: "accessibility",
            label: "Trợ năng",
            hint: "Để điều khiển chuột và bàn phím từ xa.",
            granted: g.access,
            can_request: true,
        },
        PermissionItem {
            id: "fullDisk",
            label: "Truy cập toàn bộ đĩa",
            hint: "Để máy chủ đọc project nằm ngoài thư mục mặc định. macOS không có hộp thoại: bật tay trong Cài đặt.",
            granted: g.full_disk,
            can_request: false,
        },
        PermissionItem {
            id: "automation",
            label: "Tự động hóa (System Events)",
            hint: "Để agent điều khiển giao diện bằng osascript. macOS không có nút thêm: bấm Cấp quyền để hộp thoại hiện và app xuất hiện trong danh sách.",
            granted: g.automation,
            can_request: true,
        },
    ]
}

/// Báo cáo cho client. `None` nghĩa là máy không phải macOS.
pub fn report(granted: Option<Granted>) -> PermissionsReport {
    match granted {
        Some(g) => PermissionsReport {
            ok: true,
            supported: true,
            platform: platform::name(),
            items: build_items(g),
        },
        None => PermissionsReport {
            ok: true,
            supported: false,
            platform: platform::name(),
            items: Vec::new(),
        },
    }
}

#[derive(Deserialize)]
pub struct IdReq {
    pub id: String,
}

fn err_resp(status: StatusCode, code: &str, msg: &str) -> Response {
    (
        status,
        Json(json!({ "ok": false, "code": code, "error": msg })),
    )
        .into_response()
}

/// `GET /api/permissions/status`: đọc bốn quyền (mỗi quyền một tiến trình con). Client gọi khi mở màn và khi
/// người dùng bấm "Kiểm tra lại"; không gọi định kỳ.
pub async fn handle_status() -> Response {
    if !IS_MACOS {
        return Json(report(None)).into_response();
    }
    Json(report(Some(read_granted().await))).into_response()
}

/// `POST /api/permissions/request` `{id}`: hiện hộp thoại hệ thống của quyền. Kết quả không trả về ngay (macOS
/// cập nhật sau khi người dùng bấm), client đối soát bằng `GET /api/permissions/status`.
pub async fn handle_request(Json(req): Json<IdReq>) -> Response {
    if !IS_MACOS {
        return err_resp(
            StatusCode::BAD_REQUEST,
            "NOT_MACOS",
            "Quyền macOS chỉ có trên máy Mac",
        );
    }
    match req.id.as_str() {
        "screenRecording" => {
            let _ = tokio::task::spawn_blocking(crate::screen::mac::request_screen_access).await;
        }
        "accessibility" => {
            let _ = tokio::task::spawn_blocking(mac_input::request_accessibility_prompt).await;
        }
        "automation" => {
            if mac_input::automation_denied() {
                // Đã từ chối trước đó: macOS không hỏi lại, mở trang để người dùng bật
                mac_input::open_automation_settings();
            } else {
                // Hộp thoại chờ người dùng trả lời nên chạy ở luồng riêng
                std::thread::spawn(mac_input::request_automation_prompt);
            }
        }
        "fullDisk" => {
            return err_resp(
                StatusCode::BAD_REQUEST,
                "NO_PROMPT",
                "macOS không có hộp thoại cho quyền này. Dùng Mở Cài đặt rồi bật thủ công.",
            )
        }
        _ => {
            return err_resp(
                StatusCode::BAD_REQUEST,
                "UNKNOWN_PERMISSION",
                "Không biết quyền này",
            )
        }
    }
    Json(json!({ "ok": true })).into_response()
}

/// `POST /api/permissions/open` `{id}`: mở đúng trang Quyền riêng tư trong Cài đặt hệ thống.
pub async fn handle_open(Json(req): Json<IdReq>) -> Response {
    if !IS_MACOS {
        return err_resp(
            StatusCode::BAD_REQUEST,
            "NOT_MACOS",
            "Quyền macOS chỉ có trên máy Mac",
        );
    }
    match req.id.as_str() {
        "screenRecording" => crate::screen::mac::open_screen_recording_settings(),
        "accessibility" => mac_input::open_accessibility_settings(),
        "fullDisk" => mac_input::open_full_disk_settings(),
        "automation" => mac_input::open_automation_settings(),
        _ => {
            return err_resp(
                StatusCode::BAD_REQUEST,
                "UNKNOWN_PERMISSION",
                "Không biết quyền này",
            )
        }
    }
    Json(json!({ "ok": true })).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Mã các quyền API nhận, theo thứ tự hiển thị
    const IDS: [&str; 4] = ["screenRecording", "accessibility", "fullDisk", "automation"];

    fn g(screen: bool, access: bool, full_disk: bool, automation: bool) -> Granted {
        Granted {
            screen,
            access,
            full_disk,
            automation,
        }
    }

    #[test]
    fn items_follow_fixed_order_and_ids() {
        let items = build_items(g(true, false, true, false));
        let ids: Vec<&str> = items.iter().map(|i| i.id).collect();
        assert_eq!(ids, IDS.to_vec());
    }

    #[test]
    fn granted_flags_map_to_the_right_items() {
        let items = build_items(g(true, false, false, true));
        assert!(items[0].granted); // ghi màn hình
        assert!(!items[1].granted); // trợ năng
        assert!(!items[2].granted); // toàn bộ đĩa
        assert!(items[3].granted); // tự động hóa
    }

    #[test]
    fn full_disk_has_no_system_prompt() {
        let items = build_items(g(false, false, false, false));
        let full_disk = items.iter().find(|i| i.id == "fullDisk").unwrap();
        assert!(!full_disk.can_request);
        assert!(items.iter().filter(|i| i.can_request).count() == 3);
    }

    #[test]
    fn unsupported_platform_has_no_items() {
        let r = report(None);
        assert!(r.ok);
        assert!(!r.supported);
        assert!(r.items.is_empty());
    }

    #[test]
    fn report_serializes_camel_case_keys() {
        let v = serde_json::to_value(report(Some(g(true, true, true, true)))).unwrap();
        assert_eq!(v["supported"], json!(true));
        assert_eq!(v["items"][0]["canRequest"], json!(true));
        assert_eq!(v["items"][0]["granted"], json!(true));
    }
}
