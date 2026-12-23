//! Điều khiển chuột và bàn phím từ xa trên macOS qua CoreGraphics (`CGEvent`).
//!
//! Cần quyền Trợ năng (Accessibility) trong Cài đặt hệ thống → Quyền riêng tư & Bảo mật → Trợ năng
//! cho "Mướp Agents Server". Nếu chưa có quyền, máy chủ vẫn quay màn hình bình thường nhưng báo
//! `controlAvailable = false` kèm hướng dẫn.

#[cfg(target_os = "macos")]
use super::input::{key_to_macos_keycode, scroll_steps};
use super::input::{MouseButton, RemoteInputEvent};
use std::collections::HashSet;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Mutex;

pub const ACCESSIBILITY_MSG: &str =
    "Chưa cấp quyền Trợ năng (Accessibility) cho \"Mướp Agents Server\": vào Cài đặt hệ thống → \
     Quyền riêng tư & Bảo mật → Trợ năng, bật \"Mướp Agents Server\" để điều khiển chuột và bàn phím từ xa.";

#[cfg(target_os = "macos")]
#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    fn AXIsProcessTrusted() -> bool;
    fn AXIsProcessTrustedWithOptions(options: *const std::ffi::c_void) -> bool;
}

#[cfg(target_os = "macos")]
#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    static kCFBooleanTrue: *const std::ffi::c_void;
    static kCFTypeDictionaryKeyCallBacks: u8;
    static kCFTypeDictionaryValueCallBacks: u8;
    fn CFStringCreateWithCString(
        alloc: *const std::ffi::c_void,
        cstr: *const std::ffi::c_char,
        encoding: u32,
    ) -> *const std::ffi::c_void;
    fn CFDictionaryCreate(
        alloc: *const std::ffi::c_void,
        keys: *const *const std::ffi::c_void,
        values: *const *const std::ffi::c_void,
        count: isize,
        key_callbacks: *const std::ffi::c_void,
        value_callbacks: *const std::ffi::c_void,
    ) -> *const std::ffi::c_void;
    fn CFRelease(cf: *const std::ffi::c_void);
}

/// Hiện hộp thoại yêu cầu quyền Trợ năng của macOS (`AXIsProcessTrustedWithOptions` với
/// `AXTrustedCheckOptionPrompt`). Người dùng bấm Cho phép trong hộp thoại; chỉ gọi khi chưa có quyền.
#[cfg(target_os = "macos")]
pub fn request_accessibility_prompt() {
    const UTF8: u32 = 0x0800_0100;
    // SAFETY: mọi con trỏ CF được tạo ở đây và giải phóng trước khi hàm trả về; callbacks là hằng hệ thống
    unsafe {
        let key = CFStringCreateWithCString(
            std::ptr::null(),
            b"AXTrustedCheckOptionPrompt\0".as_ptr() as *const std::ffi::c_char,
            UTF8,
        );
        if key.is_null() {
            return;
        }
        let keys = [key];
        let values = [kCFBooleanTrue];
        let dict = CFDictionaryCreate(
            std::ptr::null(),
            keys.as_ptr(),
            values.as_ptr(),
            1,
            &kCFTypeDictionaryKeyCallBacks as *const u8 as *const std::ffi::c_void,
            &kCFTypeDictionaryValueCallBacks as *const u8 as *const std::ffi::c_void,
        );
        if !dict.is_null() {
            AXIsProcessTrustedWithOptions(dict);
            CFRelease(dict);
        }
        CFRelease(key);
    }
}

#[cfg(not(target_os = "macos"))]
pub fn request_accessibility_prompt() {}

/// Đã được cấp quyền Trợ năng (Accessibility) trên macOS chưa.
#[cfg(target_os = "macos")]
pub fn accessibility_granted() -> bool {
    // SAFETY: hàm hệ thống không nhận con trỏ
    unsafe { AXIsProcessTrusted() }
}

#[cfg(not(target_os = "macos"))]
pub fn accessibility_granted() -> bool {
    false
}

/// Mở trang Trợ năng trong System Settings (macOS) để người dùng bật quyền ngay.
#[cfg(target_os = "macos")]
pub fn open_accessibility_settings() {
    const URL: &str =
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility";
    if let Err(e) = std::process::Command::new("/usr/bin/open").arg(URL).spawn() {
        tracing::warn!("Không mở được System Settings (Trợ năng): {e}");
    }
}

#[cfg(not(target_os = "macos"))]
pub fn open_accessibility_settings() {}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
#[derive(Default)]
struct MacState {
    x: f64,
    y: f64,
    held_button: Option<MouseButton>,
    held_keys: HashSet<String>,
    modifiers: u64,
}

/// Bộ gửi sự kiện chuột/bàn phím trên macOS, giữ trạng thái nút đang nhấn để kéo chuột và tổ hợp phím.
pub struct MacInputController {
    state: Mutex<MacState>,
    target_display: AtomicU32,
    /// Khung cửa sổ đang quay `(x, y, w, h)` theo toạ độ toàn cục của CoreGraphics; có thì chuột
    /// chuẩn hoá được ánh xạ vào cửa sổ thay vì cả màn hình (helper `muop-agent-capture` báo khi cửa sổ đổi chỗ).
    window_bounds: Mutex<Option<(f64, f64, f64, f64)>>,
}

impl MacInputController {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(MacState::default()),
            target_display: AtomicU32::new(0),
            window_bounds: Mutex::new(None),
        }
    }

    /// Đặt (hoặc bỏ) khung cửa sổ đang quay để ánh xạ toạ độ chuột
    pub fn set_window_bounds(&self, bounds: Option<(f64, f64, f64, f64)>) {
        if let Ok(mut g) = self.window_bounds.lock() {
            *g = bounds;
        }
    }

    pub fn set_display_id(&self, display_id: u32) {
        self.target_display.store(display_id, Ordering::Relaxed);
    }

    pub fn send_input(&self, event: RemoteInputEvent) -> Result<(), String> {
        #[cfg(target_os = "macos")]
        {
            if !accessibility_granted() {
                return Err(ACCESSIBILITY_MSG.into());
            }
            self.send_macos(event)
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (&self.state, event);
            Err("MacInputController chỉ chạy trên macOS".into())
        }
    }
}

#[cfg(target_os = "macos")]
mod ffi {
    use super::*;
    use std::ffi::c_void;

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct CGPoint {
        pub x: f64,
        pub y: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct CGSize {
        pub width: f64,
        pub height: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct CGRect {
        pub origin: CGPoint,
        pub size: CGSize,
    }

    pub const K_CG_HID_EVENT_TAP: u32 = 0;
    pub const K_CG_EVENT_LEFT_MOUSE_DOWN: u32 = 1;
    pub const K_CG_EVENT_LEFT_MOUSE_UP: u32 = 2;
    pub const K_CG_EVENT_RIGHT_MOUSE_DOWN: u32 = 3;
    pub const K_CG_EVENT_RIGHT_MOUSE_UP: u32 = 4;
    pub const K_CG_EVENT_MOUSE_MOVED: u32 = 5;
    pub const K_CG_EVENT_LEFT_MOUSE_DRAGGED: u32 = 6;
    pub const K_CG_EVENT_RIGHT_MOUSE_DRAGGED: u32 = 7;
    pub const K_CG_EVENT_OTHER_MOUSE_DOWN: u32 = 25;
    pub const K_CG_EVENT_OTHER_MOUSE_UP: u32 = 26;
    pub const K_CG_EVENT_OTHER_MOUSE_DRAGGED: u32 = 27;

    pub const K_CG_MOUSE_BUTTON_LEFT: u32 = 0;
    pub const K_CG_MOUSE_BUTTON_RIGHT: u32 = 1;
    pub const K_CG_MOUSE_BUTTON_CENTER: u32 = 2;

    pub const K_CG_SCROLL_EVENT_UNIT_LINE: u32 = 1;

    pub const K_CG_EVENT_FLAG_MASK_SHIFT: u64 = 0x0002_0000;
    pub const K_CG_EVENT_FLAG_MASK_CONTROL: u64 = 0x0004_0000;
    pub const K_CG_EVENT_FLAG_MASK_ALTERNATE: u64 = 0x0008_0000;
    pub const K_CG_EVENT_FLAG_MASK_COMMAND: u64 = 0x0010_0000;

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        pub fn CGMainDisplayID() -> u32;
        pub fn CGDisplayBounds(display: u32) -> CGRect;
        pub fn CGEventCreateMouseEvent(
            source: *const c_void,
            mouse_type: u32,
            mouse_cursor_position: CGPoint,
            mouse_button: u32,
        ) -> *mut c_void;
        pub fn CGEventCreateScrollWheelEvent(
            source: *const c_void,
            units: u32,
            wheel_count: u32,
            wheel1: i32,
            wheel2: i32,
        ) -> *mut c_void;
        pub fn CGEventCreateKeyboardEvent(
            source: *const c_void,
            virtual_key: u16,
            key_down: bool,
        ) -> *mut c_void;
        pub fn CGEventKeyboardSetUnicodeString(
            event: *mut c_void,
            string_length: usize,
            unicode_string: *const u16,
        );
        pub fn CGEventSetFlags(event: *mut c_void, flags: u64);
        pub fn CGEventPost(tap: u32, event: *mut c_void);
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        pub fn CFRelease(cf: *const c_void);
    }

    pub fn display_point(display_id: u32, nx: f64, ny: f64) -> CGPoint {
        let target = if display_id == 0 {
            unsafe { CGMainDisplayID() }
        } else {
            display_id
        };
        let bounds = unsafe { CGDisplayBounds(target) };
        CGPoint {
            x: bounds.origin.x + nx.clamp(0.0, 1.0) * bounds.size.width,
            y: bounds.origin.y + ny.clamp(0.0, 1.0) * bounds.size.height,
        }
    }

    pub fn post_mouse(mouse_type: u32, pt: CGPoint, button: u32) {
        unsafe {
            let ev = CGEventCreateMouseEvent(std::ptr::null(), mouse_type, pt, button);
            if !ev.is_null() {
                CGEventPost(K_CG_HID_EVENT_TAP, ev);
                CFRelease(ev);
            }
        }
    }

    pub fn post_scroll(dx: i32, dy: i32) {
        // Trên macOS wheel1 dương là cuộn lên, trái dấu với quy ước của client (dương = cuộn xuống)
        unsafe {
            let ev = CGEventCreateScrollWheelEvent(
                std::ptr::null(),
                K_CG_SCROLL_EVENT_UNIT_LINE,
                2,
                -dy,
                -dx,
            );
            if !ev.is_null() {
                CGEventPost(K_CG_HID_EVENT_TAP, ev);
                CFRelease(ev);
            }
        }
    }

    pub fn post_key(keycode: u16, down: bool, flags: u64) {
        unsafe {
            let ev = CGEventCreateKeyboardEvent(std::ptr::null(), keycode, down);
            if !ev.is_null() {
                CGEventSetFlags(ev, flags);
                CGEventPost(K_CG_HID_EVENT_TAP, ev);
                CFRelease(ev);
            }
        }
    }

    pub fn post_unicode(text: &str) {
        let utf16: Vec<u16> = text.encode_utf16().collect();
        if utf16.is_empty() {
            return;
        }
        for chunk in utf16.chunks(16) {
            unsafe {
                for down in [true, false] {
                    let ev = CGEventCreateKeyboardEvent(std::ptr::null(), 0, down);
                    if !ev.is_null() {
                        CGEventKeyboardSetUnicodeString(ev, chunk.len(), chunk.as_ptr());
                        CGEventPost(K_CG_HID_EVENT_TAP, ev);
                        CFRelease(ev);
                    }
                }
            }
        }
    }

    pub fn modifier_flag(key: &str) -> u64 {
        match key {
            "ShiftLeft" | "ShiftRight" => K_CG_EVENT_FLAG_MASK_SHIFT,
            "ControlLeft" | "ControlRight" => K_CG_EVENT_FLAG_MASK_CONTROL,
            "AltLeft" | "AltRight" => K_CG_EVENT_FLAG_MASK_ALTERNATE,
            "MetaLeft" | "MetaRight" => K_CG_EVENT_FLAG_MASK_COMMAND,
            _ => 0,
        }
    }
}

#[cfg(target_os = "macos")]
impl MacInputController {
    /// Toạ độ toàn cục (điểm CoreGraphics) của toạ độ chuẩn hoá, cùng cách ánh xạ với chuột HID.
    pub fn global_point(&self, nx: f64, ny: f64) -> (f64, f64) {
        let pt = self.point(self.target_display.load(Ordering::Relaxed), nx, ny);
        (pt.x, pt.y)
    }

    /// Điểm CoreGraphics ứng với toạ độ chuẩn hoá: trong cửa sổ đang quay nếu có, không thì trong màn hình
    fn point(&self, display_id: u32, nx: f64, ny: f64) -> ffi::CGPoint {
        let bounds = self.window_bounds.lock().ok().and_then(|g| *g);
        match bounds {
            Some((x, y, w, h)) => ffi::CGPoint {
                x: x + nx.clamp(0.0, 1.0) * w,
                y: y + ny.clamp(0.0, 1.0) * h,
            },
            None => ffi::display_point(display_id, nx, ny),
        }
    }

    fn send_macos(&self, event: RemoteInputEvent) -> Result<(), String> {
        let display_id = self.target_display.load(Ordering::Relaxed);
        let mut st = self
            .state
            .lock()
            .map_err(|_| "Không khoá được trạng thái điều khiển macOS".to_string())?;
        match event {
            RemoteInputEvent::Move { x, y } => {
                st.x = x.clamp(0.0, 1.0);
                st.y = y.clamp(0.0, 1.0);
                let pt = self.point(display_id, st.x, st.y);
                let (ty, btn) = match st.held_button {
                    Some(MouseButton::Left) => (
                        ffi::K_CG_EVENT_LEFT_MOUSE_DRAGGED,
                        ffi::K_CG_MOUSE_BUTTON_LEFT,
                    ),
                    Some(MouseButton::Right) => (
                        ffi::K_CG_EVENT_RIGHT_MOUSE_DRAGGED,
                        ffi::K_CG_MOUSE_BUTTON_RIGHT,
                    ),
                    Some(MouseButton::Middle) => (
                        ffi::K_CG_EVENT_OTHER_MOUSE_DRAGGED,
                        ffi::K_CG_MOUSE_BUTTON_CENTER,
                    ),
                    None => (ffi::K_CG_EVENT_MOUSE_MOVED, ffi::K_CG_MOUSE_BUTTON_LEFT),
                };
                ffi::post_mouse(ty, pt, btn);
            }
            RemoteInputEvent::MouseDown { button, x, y } => {
                if let (Some(nx), Some(ny)) = (x, y) {
                    st.x = nx.clamp(0.0, 1.0);
                    st.y = ny.clamp(0.0, 1.0);
                }
                st.held_button = Some(button);
                let pt = self.point(display_id, st.x, st.y);
                let (ty, btn) = match button {
                    MouseButton::Left => {
                        (ffi::K_CG_EVENT_LEFT_MOUSE_DOWN, ffi::K_CG_MOUSE_BUTTON_LEFT)
                    }
                    MouseButton::Right => (
                        ffi::K_CG_EVENT_RIGHT_MOUSE_DOWN,
                        ffi::K_CG_MOUSE_BUTTON_RIGHT,
                    ),
                    MouseButton::Middle => (
                        ffi::K_CG_EVENT_OTHER_MOUSE_DOWN,
                        ffi::K_CG_MOUSE_BUTTON_CENTER,
                    ),
                };
                ffi::post_mouse(ty, pt, btn);
            }
            RemoteInputEvent::MouseUp { button, x, y } => {
                if let (Some(nx), Some(ny)) = (x, y) {
                    st.x = nx.clamp(0.0, 1.0);
                    st.y = ny.clamp(0.0, 1.0);
                }
                if st.held_button == Some(button) {
                    st.held_button = None;
                }
                let pt = self.point(display_id, st.x, st.y);
                let (ty, btn) = match button {
                    MouseButton::Left => {
                        (ffi::K_CG_EVENT_LEFT_MOUSE_UP, ffi::K_CG_MOUSE_BUTTON_LEFT)
                    }
                    MouseButton::Right => {
                        (ffi::K_CG_EVENT_RIGHT_MOUSE_UP, ffi::K_CG_MOUSE_BUTTON_RIGHT)
                    }
                    MouseButton::Middle => (
                        ffi::K_CG_EVENT_OTHER_MOUSE_UP,
                        ffi::K_CG_MOUSE_BUTTON_CENTER,
                    ),
                };
                ffi::post_mouse(ty, pt, btn);
            }
            RemoteInputEvent::Scroll { dx, dy } => {
                let sx = scroll_steps(dx);
                let sy = scroll_steps(dy);
                if sx != 0 || sy != 0 {
                    ffi::post_scroll(sx, sy);
                }
            }
            RemoteInputEvent::KeyDown { key, text } => {
                let flag = ffi::modifier_flag(&key);
                if flag != 0 {
                    st.modifiers |= flag;
                }
                if let Some(code) = key_to_macos_keycode(&key) {
                    st.held_keys.insert(key);
                    ffi::post_key(code, true, st.modifiers);
                } else if let Some(t) = text.filter(|t| !t.is_empty()) {
                    ffi::post_unicode(&t);
                }
            }
            RemoteInputEvent::KeyUp { key } => {
                let flag = ffi::modifier_flag(&key);
                if flag != 0 {
                    st.modifiers &= !flag;
                }
                st.held_keys.remove(&key);
                if let Some(code) = key_to_macos_keycode(&key) {
                    ffi::post_key(code, false, st.modifiers);
                }
            }
            RemoteInputEvent::Text { text } => {
                if !text.is_empty() {
                    ffi::post_unicode(&text);
                }
            }
            RemoteInputEvent::ReleaseAll => {
                if let Some(btn) = st.held_button.take() {
                    let pt = self.point(display_id, st.x, st.y);
                    let (ty, b) = match btn {
                        MouseButton::Left => {
                            (ffi::K_CG_EVENT_LEFT_MOUSE_UP, ffi::K_CG_MOUSE_BUTTON_LEFT)
                        }
                        MouseButton::Right => {
                            (ffi::K_CG_EVENT_RIGHT_MOUSE_UP, ffi::K_CG_MOUSE_BUTTON_RIGHT)
                        }
                        MouseButton::Middle => (
                            ffi::K_CG_EVENT_OTHER_MOUSE_UP,
                            ffi::K_CG_MOUSE_BUTTON_CENTER,
                        ),
                    };
                    ffi::post_mouse(ty, pt, b);
                }
                let keys: Vec<String> = st.held_keys.drain().collect();
                st.modifiers = 0;
                for key in keys {
                    if let Some(code) = key_to_macos_keycode(&key) {
                        ffi::post_key(code, false, 0);
                    }
                }
            }
        }
        Ok(())
    }
}

// ---- Tự động hóa (Automation): quyền gửi Apple Events tới System Events (osascript, AppleScript) ----

#[cfg(target_os = "macos")]
#[repr(C)]
struct AEDesc {
    descriptor_type: u32,
    data_handle: *mut std::ffi::c_void,
}

#[cfg(target_os = "macos")]
#[link(name = "CoreServices", kind = "framework")]
extern "C" {
    fn AECreateDesc(
        type_code: u32,
        data_ptr: *const std::ffi::c_void,
        data_size: isize,
        result: *mut AEDesc,
    ) -> i16;
    fn AEDisposeDesc(desc: *mut AEDesc) -> i16;
    fn AEDeterminePermissionToAutomateTarget(
        target: *const AEDesc,
        event_class: u32,
        event_id: u32,
        ask_user_if_needed: u8,
    ) -> i32;
}

/// `typeApplicationBundleID` = 'bund'
#[cfg(target_os = "macos")]
const TYPE_APPLICATION_BUNDLE_ID: u32 = 0x6275_6E64;
/// `typeWildCard` = '****': mọi lớp và mọi sự kiện Apple Event
#[cfg(target_os = "macos")]
const TYPE_WILDCARD: u32 = 0x2A2A_2A2A;
/// Mục tiêu của quyền Tự động hóa: System Events (lệnh osascript điều khiển giao diện dùng bundle này)
#[cfg(target_os = "macos")]
const SYSTEM_EVENTS_BUNDLE: &[u8] = b"com.apple.systemevents";

/// Trạng thái quyền Tự động hóa tới System Events: 0 = được cấp, -1743 = bị từ chối,
/// -1744 = chưa quyết định (chỉ khi không hỏi). Với `ask = true` macOS hiện hộp thoại và chờ người dùng.
#[cfg(target_os = "macos")]
fn automation_status(ask: bool) -> i32 {
    // SAFETY: mọi AEDesc được tạo và giải phóng trong hàm; dữ liệu bundle id là chuỗi tĩnh
    unsafe {
        let mut target = AEDesc {
            descriptor_type: 0,
            data_handle: std::ptr::null_mut(),
        };
        if AECreateDesc(
            TYPE_APPLICATION_BUNDLE_ID,
            SYSTEM_EVENTS_BUNDLE.as_ptr() as *const std::ffi::c_void,
            SYSTEM_EVENTS_BUNDLE.len() as isize,
            &mut target,
        ) != 0
        {
            return -1;
        }
        let status =
            AEDeterminePermissionToAutomateTarget(&target, TYPE_WILDCARD, TYPE_WILDCARD, ask as u8);
        AEDisposeDesc(&mut target);
        status
    }
}

/// Đã được cấp quyền Tự động hóa tới System Events (không hỏi người dùng).
#[cfg(target_os = "macos")]
pub fn automation_granted() -> bool {
    automation_status(false) == 0
}

/// Quyền bị từ chối trước đó (người dùng đã bấm Không cho phép): macOS không hỏi lại, phải bật trong Cài đặt.
#[cfg(target_os = "macos")]
pub fn automation_denied() -> bool {
    automation_status(false) == -1743
}

/// Hiện hộp thoại xin quyền Tự động hóa System Events. Gọi trong luồng riêng vì chờ người dùng trả lời.
#[cfg(target_os = "macos")]
pub fn request_automation_prompt() {
    automation_status(true);
}

/// Mở trang Tự động hóa trong System Settings (khi quyền đã bị từ chối).
#[cfg(target_os = "macos")]
pub fn open_automation_settings() {
    const URL: &str =
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation";
    if let Err(e) = std::process::Command::new("/usr/bin/open").arg(URL).spawn() {
        tracing::warn!("Không mở được System Settings (Tự động hóa): {e}");
    }
}

/// Mở trang Truy cập toàn bộ đĩa (Full Disk Access) trong System Settings. macOS không cho app tự cấp quyền này.
#[cfg(target_os = "macos")]
pub fn open_full_disk_settings() {
    const URL: &str =
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles";
    if let Err(e) = std::process::Command::new("/usr/bin/open").arg(URL).spawn() {
        tracing::warn!("Không mở được System Settings (Truy cập toàn bộ đĩa): {e}");
    }
}

#[cfg(not(target_os = "macos"))]
pub fn automation_granted() -> bool {
    false
}

#[cfg(not(target_os = "macos"))]
pub fn automation_denied() -> bool {
    false
}

#[cfg(not(target_os = "macos"))]
pub fn request_automation_prompt() {}

#[cfg(not(target_os = "macos"))]
pub fn open_automation_settings() {}

#[cfg(not(target_os = "macos"))]
pub fn open_full_disk_settings() {}

/// Truy cập toàn bộ đĩa (Full Disk Access): đọc bản ghi TCC của chính máy chủ trong CSDL TCC hệ thống
/// (`/Library/Application Support/com.apple.TCC/TCC.db`, đọc được không cần quyền). `auth_value = 2` nghĩa là đã cấp.
/// Thử đọc đường dẫn bảo vệ thì không đáng tin: tiến trình launchd và sshd cũng đọc được trên máy này.
/// Dùng từ tiến trình con mới (cờ `--probe-full-disk`).
#[cfg(target_os = "macos")]
pub fn full_disk_granted() -> bool {
    const TCC_DB: &str = "/Library/Application Support/com.apple.TCC/TCC.db";
    let Ok(conn) =
        rusqlite::Connection::open_with_flags(TCC_DB, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
    else {
        return false;
    };
    conn.query_row(
        "SELECT COUNT(*) FROM access WHERE service = 'kTCCServiceSystemPolicyAllFiles' \
         AND client = 'vn.muop.agent-server' AND auth_value = 2",
        [],
        |row| row.get::<_, i64>(0),
    )
    .map(|n| n > 0)
    .unwrap_or(false)
}

#[cfg(not(target_os = "macos"))]
pub fn full_disk_granted() -> bool {
    false
}
