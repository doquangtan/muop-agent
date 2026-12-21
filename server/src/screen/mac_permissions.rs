#![cfg_attr(not(target_os = "macos"), allow(dead_code))]
//! Quyền macOS của máy chủ, cấp lần lượt khi khởi động:
//! 1. Ghi màn hình: hiện hộp thoại; khi được cấp, khởi động lại máy chủ (quyền có hiệu lực ở tiến trình mới).
//! 2. Trợ năng (điều khiển chuột, bàn phím): hiện hộp thoại; khi được cấp, khởi động lại máy chủ.
//! 3. Truy cập toàn bộ đĩa (Full Disk Access): macOS không cho app tự xin, nên mở đúng trang Cài đặt và chờ người dùng bật.
//! 4. Tự động hóa System Events: hiện hộp thoại (agent dùng osascript để điều khiển giao diện).
//! Mỗi quyền được kiểm tra bằng tiến trình con mới mỗi [`CHECK_EVERY`] (2 giây) khi đang chờ. Đủ bốn quyền thì
//! dừng vòng kiểm tra, không khởi động lại nữa.

use std::time::Duration;
use tokio::process::Command;

/// Khoảng cách giữa hai lần kiểm tra quyền khi đang chờ người dùng bấm Cho phép
pub const CHECK_EVERY: Duration = Duration::from_secs(2);

/// Bước cần làm tiếp theo. Thứ tự: Ghi màn hình, Trợ năng, Truy cập toàn bộ đĩa, Tự động hóa.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    NeedScreen,
    NeedAccess,
    NeedFullDisk,
    NeedAutomation,
    Done,
}

/// Trạng thái bốn quyền. Hàm thuần để kiểm thử.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Granted {
    pub screen: bool,
    pub access: bool,
    pub full_disk: bool,
    pub automation: bool,
}

/// Bước tiếp theo theo thứ tự quyền: quyền nào còn thiếu thì xin trước.
pub fn next_step(g: Granted) -> Step {
    if !g.screen {
        Step::NeedScreen
    } else if !g.access {
        Step::NeedAccess
    } else if !g.full_disk {
        Step::NeedFullDisk
    } else if !g.automation {
        Step::NeedAutomation
    } else {
        Step::Done
    }
}

/// Chạy tiến trình con mới (cùng binary) với một cờ kiểm tra; exit 0 nghĩa là đã có quyền.
/// Tiến trình mới đọc quyền hiện tại, không bị trạng thái cũ của tiến trình đang chạy giữ lại.
async fn probe_child(flag: &str) -> bool {
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    matches!(
        Command::new(exe)
            .arg(flag)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .await,
        Ok(s) if s.success()
    )
}

/// Đọc đủ bốn quyền. Mỗi quyền một tiến trình con mới.
pub async fn read_granted() -> Granted {
    Granted {
        screen: crate::screen::mac::probe_access_in_child().await,
        access: probe_child("--probe-accessibility").await,
        full_disk: probe_child("--probe-full-disk").await,
        automation: probe_child("--probe-automation").await,
    }
}

/// Chờ cho đến khi `check` báo đã có quyền, kiểm tra mỗi [`CHECK_EVERY`]. Không có hạn chót.
#[cfg(target_os = "macos")]
async fn wait_until<F, Fut>(check: F)
where
    F: Fn() -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    loop {
        tokio::time::sleep(CHECK_EVERY).await;
        if check().await {
            return;
        }
    }
}

/// Vòng cấp quyền khi máy chủ khởi động. Dừng khi đủ cả bốn quyền.
pub async fn run() {
    if !crate::infra::platform::IS_MACOS {
        return;
    }
    #[cfg(target_os = "macos")]
    loop {
        let g = read_granted().await;
        match next_step(g) {
            Step::Done => {
                tracing::info!("🔐 Đã đủ quyền macOS (Ghi màn hình, Trợ năng, Truy cập toàn bộ đĩa, Tự động hóa)");
                return;
            }
            Step::NeedScreen => {
                tracing::info!(
                    "🔐 Chưa có quyền Ghi màn hình: yêu cầu quyền cho \"Mướp Agents Server\""
                );
                crate::screen::mac::request_screen_access();
                wait_until(|| async { crate::screen::mac::probe_access_in_child().await }).await;
                if crate::screen::mac::heal_via_launchd("đã cấp quyền Ghi màn hình", true) {
                    return;
                }
                tracing::warn!("🔐 Đã cấp quyền Ghi màn hình nhưng không tự khởi động lại được: cần khởi động lại máy chủ tay");
            }
            Step::NeedAccess => {
                tracing::info!(
                    "🔐 Chưa có quyền Trợ năng: yêu cầu quyền cho \"Mướp Agents Server\""
                );
                crate::screen::mac_input::request_accessibility_prompt();
                wait_until(|| probe_child("--probe-accessibility")).await;
                if crate::screen::mac::heal_via_launchd("đã cấp quyền Trợ năng", true) {
                    return;
                }
                tracing::warn!("🔐 Đã cấp quyền Trợ năng nhưng không tự khởi động lại được: cần khởi động lại máy chủ tay");
            }
            Step::NeedFullDisk => {
                // macOS không có hộp thoại cho quyền này: mở đúng trang và chờ người dùng tự bật
                tracing::info!(
                    "🔐 Chưa có quyền Truy cập toàn bộ đĩa: mở Cài đặt, bật \"Mướp Agents Server\""
                );
                crate::screen::mac_input::open_full_disk_settings();
                wait_until(|| probe_child("--probe-full-disk")).await;
                if crate::screen::mac::heal_via_launchd("đã cấp quyền Truy cập toàn bộ đĩa", true)
                {
                    return;
                }
                tracing::warn!("🔐 Đã cấp quyền Truy cập toàn bộ đĩa nhưng không tự khởi động lại được: cần khởi động lại máy chủ tay");
            }
            Step::NeedAutomation => {
                tracing::info!(
                    "🔐 Chưa có quyền Tự động hóa (System Events): yêu cầu quyền cho \"Mướp Agents Server\""
                );
                if crate::screen::mac_input::automation_denied() {
                    // Đã từ chối trước đó: macOS không hỏi lại, phải bật trong Cài đặt
                    crate::screen::mac_input::open_automation_settings();
                } else {
                    // Hộp thoại chờ người dùng trả lời nên chạy ở luồng riêng
                    std::thread::spawn(crate::screen::mac_input::request_automation_prompt);
                }
                wait_until(|| probe_child("--probe-automation")).await;
                if crate::screen::mac::heal_via_launchd("đã cấp quyền Tự động hóa", true)
                {
                    return;
                }
                tracing::warn!("🔐 Đã cấp quyền Tự động hóa nhưng không tự khởi động lại được: cần khởi động lại máy chủ tay");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn g(screen: bool, access: bool, full_disk: bool, automation: bool) -> Granted {
        Granted {
            screen,
            access,
            full_disk,
            automation,
        }
    }

    #[test]
    fn permissions_are_requested_in_order() {
        assert_eq!(next_step(g(false, false, false, false)), Step::NeedScreen);
        assert_eq!(next_step(g(true, false, false, false)), Step::NeedAccess);
        assert_eq!(next_step(g(true, true, false, false)), Step::NeedFullDisk);
        assert_eq!(next_step(g(true, true, true, false)), Step::NeedAutomation);
        assert_eq!(next_step(g(true, true, true, true)), Step::Done);
    }

    #[test]
    fn later_permission_missing_alone_is_the_only_step() {
        assert_eq!(next_step(g(true, true, true, false)), Step::NeedAutomation);
        assert_eq!(next_step(g(true, true, false, true)), Step::NeedFullDisk);
    }
}
