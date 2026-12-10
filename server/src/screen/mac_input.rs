//! Điều khiển chuột và bàn phím từ xa trên macOS qua CoreGraphics (`CGEvent`).
//!
//! Cần quyền Trợ năng (Accessibility) trong Cài đặt hệ thống → Quyền riêng tư & Bảo mật → Trợ năng
//! cho "Mướp Agents Server". Nếu chưa có quyền, máy chủ vẫn quay màn hình bình thường nhưng báo
//! `controlAvailable = false` kèm hướng dẫn.

#[cfg(target_os = "macos")]
use super::input::{key_to_macos_keycode, scroll_steps};
use super::input::{MouseButton, RemoteInputEvent};
use std::collections::HashSet;
use std::sync::Mutex;

pub const ACCESSIBILITY_MSG: &str =
    "Chưa cấp quyền Trợ năng (Accessibility) cho \"Mướp Agents Server\": vào Cài đặt hệ thống → \
     Quyền riêng tư & Bảo mật → Trợ năng, bật \"Mướp Agents Server\" để điều khiển chuột và bàn phím từ xa.";

#[cfg(target_os = "macos")]
#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    fn AXIsProcessTrusted() -> bool;
}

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
}

impl MacInputController {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(MacState::default()),
        }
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

    pub fn display_point(nx: f64, ny: f64) -> CGPoint {
        let bounds = unsafe { CGDisplayBounds(CGMainDisplayID()) };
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
    fn send_macos(&self, event: RemoteInputEvent) -> Result<(), String> {
        let mut st = self
            .state
            .lock()
            .map_err(|_| "Không khoá được trạng thái điều khiển macOS".to_string())?;
        match event {
            RemoteInputEvent::Move { x, y } => {
                st.x = x.clamp(0.0, 1.0);
                st.y = y.clamp(0.0, 1.0);
                let pt = ffi::display_point(st.x, st.y);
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
                let pt = ffi::display_point(st.x, st.y);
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
                let pt = ffi::display_point(st.x, st.y);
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
                    let pt = ffi::display_point(st.x, st.y);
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
