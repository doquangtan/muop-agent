//! Giao thức điều khiển chuột và bàn phím từ xa cho màn hình máy chủ (`screen:input`).
//!
//! Client gửi toạ độ chuẩn hoá `[0.0, 1.0]` theo khung hình để không phụ thuộc độ phân giải
//! hay tỉ lệ hiển thị (DPI/scaling) của máy chủ, cùng tên phím chuẩn W3C (`KeyA`, `Enter`,
//! `ControlLeft`, ...) và chuỗi UTF-8 cho bàn phím mềm / bộ gõ tiếng Việt.

use serde::{Deserialize, Serialize};
use std::fmt;
use std::net::{IpAddr, Ipv4Addr};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MouseButton {
    Left,
    Right,
    Middle,
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RemoteInputEvent {
    /// Di chuyển con trỏ tới vị trí chuẩn hoá `(x, y)` trong `[0.0, 1.0]`
    Move { x: f64, y: f64 },
    /// Nhấn nút chuột; có thể kèm toạ độ `(x, y)` để đặt con trỏ đúng vị trí trước khi nhấn
    MouseDown {
        button: MouseButton,
        #[serde(default)]
        x: Option<f64>,
        #[serde(default)]
        y: Option<f64>,
    },
    /// Thả nút chuột
    MouseUp {
        button: MouseButton,
        #[serde(default)]
        x: Option<f64>,
        #[serde(default)]
        y: Option<f64>,
    },
    /// Cuộn bánh xe chuột theo số nấc (dương = cuộn xuống / phải, âm = cuộn lên / trái)
    Scroll {
        #[serde(default)]
        dx: f64,
        #[serde(default)]
        dy: f64,
    },
    /// Nhấn phím theo mã chuẩn W3C (`KeyA`, `Enter`, `ControlLeft`, ...); `text` dùng dự phòng khi không có mã cứng
    KeyDown {
        key: String,
        #[serde(default)]
        text: Option<String>,
    },
    /// Thả phím theo mã chuẩn W3C
    KeyUp { key: String },
    /// Nhập chuỗi văn bản UTF-8 (bàn phím điện thoại, gõ tiếng Việt, dán văn bản)
    Text { text: String },
    /// Nhả toàn bộ phím và nút chuột đang giữ (khi tắt điều khiển hoặc client ngắt kết nối)
    ReleaseAll,
}

impl fmt::Debug for RemoteInputEvent {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Move { x, y } => f.debug_struct("Move").field("x", x).field("y", y).finish(),
            Self::MouseDown { button, x, y } => f
                .debug_struct("MouseDown")
                .field("button", button)
                .field("x", x)
                .field("y", y)
                .finish(),
            Self::MouseUp { button, x, y } => f
                .debug_struct("MouseUp")
                .field("button", button)
                .field("x", x)
                .field("y", y)
                .finish(),
            Self::Scroll { dx, dy } => f
                .debug_struct("Scroll")
                .field("dx", dx)
                .field("dy", dy)
                .finish(),
            Self::KeyDown { text, .. } => f
                .debug_struct("KeyDown")
                .field("key", &"***")
                .field("text", &text.as_ref().map(|_| "***"))
                .finish(),
            Self::KeyUp { .. } => f.debug_struct("KeyUp").field("key", &"***").finish(),
            Self::Text { .. } => f.debug_struct("Text").field("text", &"***").finish(),
            Self::ReleaseAll => f.write_str("ReleaseAll"),
        }
    }
}

/// Chỉ phân loại lỗi từ backend điều khiển. AccessDenied đơn lẻ có thể là lỗi quyền khác.
pub(super) fn is_dead_input_session(err: &str) -> bool {
    let err = err.to_ascii_lowercase();
    err.contains("invalid session")
        || (err.contains("accessdenied")
            && (err.contains("notify") || err.contains("org.freedesktop.dbus.error")))
}

/// Mô tả một sự kiện input đã che nội dung phím/văn bản để ghi log an toàn.
pub fn redact_event_label(event: &RemoteInputEvent) -> &'static str {
    match event {
        RemoteInputEvent::Move { .. } => "move",
        RemoteInputEvent::MouseDown { .. } => "mouse_down",
        RemoteInputEvent::MouseUp { .. } => "mouse_up",
        RemoteInputEvent::Scroll { .. } => "scroll",
        RemoteInputEvent::KeyDown { text: Some(_), .. } => "key_down(key=***,text=***)",
        RemoteInputEvent::KeyDown { text: None, .. } => "key_down(key=***)",
        RemoteInputEvent::KeyUp { .. } => "key_up(key=***)",
        RemoteInputEvent::Text { .. } => "text(***)",
        RemoteInputEvent::ReleaseAll => "release_all",
    }
}

/// Tóm tắt một lô sự kiện input chỉ gồm số lượng và loại (đã che nội dung phím/văn bản bằng `***`).
/// Khi `secret = true`, chỉ ghi số sự kiện và dấu `secret=true ***`.
pub fn summarize_events_redacted(events: &[RemoteInputEvent], secret: bool) -> String {
    if secret {
        return format!("count={} secret=true ***", events.len());
    }
    let kinds: Vec<&'static str> = events.iter().map(redact_event_label).collect();
    format!("count={} events=[{}]", events.len(), kinds.join(", "))
}

/// Rút gọn IPv4-mapped IPv6 (`::ffff:192.168.1.5`) về IPv4 thuần để so sánh đúng với `detect_lan_ips()`.
pub fn canonical_ip(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => IpAddr::V4(v4),
            None => IpAddr::V6(v6),
        },
        IpAddr::V4(v4) => IpAddr::V4(v4),
    }
}

/// Kiểm tra kết nối tới từ máy khác (không phải loopback và không trùng IP của chính máy chủ).
/// Dùng để chặn điều khiển từ xa khi app đang xem màn hình của chính máy mình.
pub fn is_remote_peer(peer: IpAddr, local_ips: &[String]) -> bool {
    let ip = canonical_ip(peer);
    if ip.is_loopback() || ip.is_unspecified() {
        return false;
    }
    if let IpAddr::V4(v4) = ip {
        if v4 == Ipv4Addr::LOCALHOST || v4.is_loopback() {
            return false;
        }
    }
    let ip_str = ip.to_string();
    !local_ips.iter().any(|local| local.trim() == ip_str)
}

/// Mã nút chuột Linux evdev (`linux/input-event-codes.h`): BTN_LEFT / BTN_RIGHT / BTN_MIDDLE
pub fn button_to_evdev(button: MouseButton) -> i32 {
    match button {
        MouseButton::Left => 0x110,   // 272 BTN_LEFT
        MouseButton::Right => 0x111,  // 273 BTN_RIGHT
        MouseButton::Middle => 0x112, // 274 BTN_MIDDLE
    }
}

/// Đổi tên phím chuẩn W3C (`KeyboardEvent.code`) sang mã phím Linux evdev (`linux/input-event-codes.h`).
/// `org.freedesktop.portal.RemoteDesktop.NotifyKeyboardKeycode` nhận trực tiếp mã evdev này.
pub fn key_to_evdev(key: &str) -> Option<i32> {
    let code = match key {
        "Escape" => 1,
        "Digit1" => 2,
        "Digit2" => 3,
        "Digit3" => 4,
        "Digit4" => 5,
        "Digit5" => 6,
        "Digit6" => 7,
        "Digit7" => 8,
        "Digit8" => 9,
        "Digit9" => 10,
        "Digit0" => 11,
        "Minus" => 12,
        "Equal" => 13,
        "Backspace" => 14,
        "Tab" => 15,
        "KeyQ" => 16,
        "KeyW" => 17,
        "KeyE" => 18,
        "KeyR" => 19,
        "KeyT" => 20,
        "KeyY" => 21,
        "KeyU" => 22,
        "KeyI" => 23,
        "KeyO" => 24,
        "KeyP" => 25,
        "BracketLeft" => 26,
        "BracketRight" => 27,
        "Enter" => 28,
        "ControlLeft" => 29,
        "KeyA" => 30,
        "KeyS" => 31,
        "KeyD" => 32,
        "KeyF" => 33,
        "KeyG" => 34,
        "KeyH" => 35,
        "KeyJ" => 36,
        "KeyK" => 37,
        "KeyL" => 38,
        "Semicolon" => 39,
        "Quote" => 40,
        "Backquote" => 41,
        "ShiftLeft" => 42,
        "Backslash" => 43,
        "KeyZ" => 44,
        "KeyX" => 45,
        "KeyC" => 46,
        "KeyV" => 47,
        "KeyB" => 48,
        "KeyN" => 49,
        "KeyM" => 50,
        "Comma" => 51,
        "Period" => 52,
        "Slash" => 53,
        "ShiftRight" => 54,
        "NumpadMultiply" => 55,
        "AltLeft" => 56,
        "Space" => 57,
        "CapsLock" => 58,
        "F1" => 59,
        "F2" => 60,
        "F3" => 61,
        "F4" => 62,
        "F5" => 63,
        "F6" => 64,
        "F7" => 65,
        "F8" => 66,
        "F9" => 67,
        "F10" => 68,
        "NumLock" => 69,
        "ScrollLock" => 70,
        "Numpad7" => 71,
        "Numpad8" => 72,
        "Numpad9" => 73,
        "NumpadSubtract" => 74,
        "Numpad4" => 75,
        "Numpad5" => 76,
        "Numpad6" => 77,
        "NumpadAdd" => 78,
        "Numpad1" => 79,
        "Numpad2" => 80,
        "Numpad3" => 81,
        "Numpad0" => 82,
        "NumpadDecimal" => 83,
        "F11" => 87,
        "F12" => 88,
        "NumpadEnter" => 96,
        "ControlRight" => 97,
        "NumpadDivide" => 98,
        "PrintScreen" => 99,
        "AltRight" => 100,
        "Home" => 102,
        "ArrowUp" => 103,
        "PageUp" => 104,
        "ArrowLeft" => 105,
        "ArrowRight" => 106,
        "End" => 107,
        "ArrowDown" => 108,
        "PageDown" => 109,
        "Insert" => 110,
        "Delete" => 111,
        "AudioVolumeMute" => 113,
        "AudioVolumeDown" => 114,
        "AudioVolumeUp" => 115,
        "Pause" => 119,
        "MetaLeft" => 125,
        "MetaRight" => 126,
        "ContextMenu" => 127,
        _ => return None,
    };
    Some(code)
}

/// Đổi tên phím chuẩn W3C sang X11 keysym (dùng dự phòng cho `NotifyKeyboardKeysym`).
pub fn key_to_keysym(key: &str) -> Option<i32> {
    let ks = match key {
        "Backspace" => 0xff08,
        "Tab" => 0xff09,
        "Enter" | "NumpadEnter" => 0xff0d,
        "Pause" => 0xff13,
        "ScrollLock" => 0xff14,
        "Escape" => 0xff1b,
        "Delete" => 0xffff,
        "Home" => 0xff50,
        "ArrowLeft" => 0xff51,
        "ArrowUp" => 0xff52,
        "ArrowRight" => 0xff53,
        "ArrowDown" => 0xff54,
        "PageUp" => 0xff55,
        "PageDown" => 0xff56,
        "End" => 0xff57,
        "PrintScreen" => 0xff61,
        "Insert" => 0xff63,
        "ContextMenu" => 0xff67,
        "NumLock" => 0xff7f,
        "F1" => 0xffbe,
        "F2" => 0xffbf,
        "F3" => 0xffc0,
        "F4" => 0xffc1,
        "F5" => 0xffc2,
        "F6" => 0xffc3,
        "F7" => 0xffc4,
        "F8" => 0xffc5,
        "F9" => 0xffc6,
        "F10" => 0xffc7,
        "F11" => 0xffc8,
        "F12" => 0xffc9,
        "ShiftLeft" => 0xffe1,
        "ShiftRight" => 0xffe2,
        "ControlLeft" => 0xffe3,
        "ControlRight" => 0xffe4,
        "CapsLock" => 0xffe5,
        "AltLeft" => 0xffe9,
        "AltRight" => 0xffea,
        "MetaLeft" => 0xffeb,
        "MetaRight" => 0xffec,
        "Space" => 0x0020,
        _ => return None,
    };
    Some(ks)
}

/// Đổi ký tự Unicode sang X11 keysym: ASCII in được giữ nguyên, Unicode > 0x7e dùng `0x01000000 | cp`.
pub fn char_to_keysym(ch: char) -> Option<i32> {
    match ch {
        '\n' | '\r' => Some(0xff0d),
        '\t' => Some(0xff09),
        '\x08' => Some(0xff08),
        '\x1b' => Some(0xff1b),
        c if (0x20..=0x7e).contains(&(c as u32)) => Some(c as i32),
        c if (c as u32) >= 0xa0 && (c as u32) <= 0x0010_ffff => {
            Some((0x0100_0000 | (c as u32)) as i32)
        }
        _ => None,
    }
}

/// Đổi tên phím chuẩn W3C sang mã phím ảo macOS CoreGraphics (`CGKeyCode` / HIToolbox `kVK_*`).
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub fn key_to_macos_keycode(key: &str) -> Option<u16> {
    let code = match key {
        "KeyA" => 0x00,
        "KeyS" => 0x01,
        "KeyD" => 0x02,
        "KeyF" => 0x03,
        "KeyH" => 0x04,
        "KeyG" => 0x05,
        "KeyZ" => 0x06,
        "KeyX" => 0x07,
        "KeyC" => 0x08,
        "KeyV" => 0x09,
        "KeyB" => 0x0b,
        "KeyQ" => 0x0c,
        "KeyW" => 0x0d,
        "KeyE" => 0x0e,
        "KeyR" => 0x0f,
        "KeyY" => 0x10,
        "KeyT" => 0x11,
        "Digit1" => 0x12,
        "Digit2" => 0x13,
        "Digit3" => 0x14,
        "Digit4" => 0x15,
        "Digit6" => 0x16,
        "Digit5" => 0x17,
        "Equal" => 0x18,
        "Digit9" => 0x19,
        "Digit7" => 0x1a,
        "Minus" => 0x1b,
        "Digit8" => 0x1c,
        "Digit0" => 0x1d,
        "BracketRight" => 0x1e,
        "KeyO" => 0x1f,
        "KeyU" => 0x20,
        "BracketLeft" => 0x21,
        "KeyI" => 0x22,
        "KeyP" => 0x23,
        "Enter" => 0x24,
        "KeyL" => 0x25,
        "KeyJ" => 0x26,
        "Quote" => 0x27,
        "KeyK" => 0x28,
        "Semicolon" => 0x29,
        "Backslash" => 0x2a,
        "Comma" => 0x2b,
        "Slash" => 0x2c,
        "KeyN" => 0x2d,
        "KeyM" => 0x2e,
        "Period" => 0x2f,
        "Tab" => 0x30,
        "Space" => 0x31,
        "Backquote" => 0x32,
        "Backspace" => 0x33,
        "Escape" => 0x35,
        "MetaRight" => 0x36,
        "MetaLeft" => 0x37,
        "ShiftLeft" => 0x38,
        "CapsLock" => 0x39,
        "AltLeft" => 0x3a,
        "ControlLeft" => 0x3b,
        "ShiftRight" => 0x3c,
        "AltRight" => 0x3d,
        "ControlRight" => 0x3e,
        "NumpadDecimal" => 0x41,
        "NumpadMultiply" => 0x43,
        "NumpadAdd" => 0x45,
        "NumpadDivide" => 0x4b,
        "NumpadEnter" => 0x4c,
        "NumpadSubtract" => 0x4e,
        "Numpad0" => 0x52,
        "Numpad1" => 0x53,
        "Numpad2" => 0x54,
        "Numpad3" => 0x55,
        "Numpad4" => 0x56,
        "Numpad5" => 0x57,
        "Numpad6" => 0x58,
        "Numpad7" => 0x59,
        "Numpad8" => 0x5b,
        "Numpad9" => 0x5c,
        "F5" => 0x60,
        "F6" => 0x61,
        "F7" => 0x62,
        "F3" => 0x63,
        "F8" => 0x64,
        "F9" => 0x65,
        "F11" => 0x67,
        "F10" => 0x6d,
        "F12" => 0x6f,
        "Home" => 0x73,
        "PageUp" => 0x74,
        "Delete" => 0x75,
        "F4" => 0x76,
        "End" => 0x77,
        "F2" => 0x78,
        "PageDown" => 0x79,
        "F1" => 0x7a,
        "ArrowLeft" => 0x7b,
        "ArrowRight" => 0x7c,
        "ArrowDown" => 0x7d,
        "ArrowUp" => 0x7e,
        _ => return None,
    };
    Some(code)
}

/// Kiểm tra tên phím chuẩn W3C có được hỗ trợ trên Linux (evdev/keysym) hoặc macOS không
pub fn is_supported_key(key: &str) -> bool {
    key_to_evdev(key).is_some()
        || key_to_keysym(key).is_some()
        || key_to_macos_keycode(key).is_some()
}

/// Chuẩn hoá tên phím về mã chuẩn W3C (`ControlLeft`, `KeyA`, `Enter`, ...).
/// Chấp nhận cả tên viết tắt thường gặp từ AI/MCP như `ctrl`, `cmd`, `alt`, `shift`, `esc`, `enter`, `a`..`z`, `0`..`9`, `f1`..`f12`.
pub fn normalize_key_name(raw: &str) -> String {
    let trimmed = raw.trim();
    if is_supported_key(trimmed) {
        return trimmed.to_string();
    }
    let lower = trimmed.to_ascii_lowercase();
    let mapped = match lower.as_str() {
        "ctrl" | "control" | "lctrl" | "control_left" | "controlleft" => "ControlLeft",
        "rctrl" | "control_right" | "controlright" => "ControlRight",
        "shift" | "lshift" | "shift_left" | "shiftleft" => "ShiftLeft",
        "rshift" | "shift_right" | "shiftright" => "ShiftRight",
        "alt" | "option" | "opt" | "lalt" | "alt_left" | "altleft" => "AltLeft",
        "ralt" | "roption" | "alt_right" | "altright" => "AltRight",
        "cmd" | "command" | "meta" | "super" | "win" | "windows" | "lmeta" | "meta_left"
        | "metaleft" => "MetaLeft",
        "rcmd" | "rcommand" | "rmeta" | "rsuper" | "meta_right" | "metaright" => "MetaRight",
        "enter" | "return" | "ret" => "Enter",
        "esc" | "escape" => "Escape",
        "tab" => "Tab",
        "space" | "spacebar" => "Space",
        "backspace" | "bs" => "Backspace",
        "del" | "delete" => "Delete",
        "ins" | "insert" => "Insert",
        "home" => "Home",
        "end" => "End",
        "pageup" | "pgup" | "page_up" => "PageUp",
        "pagedown" | "pgdn" | "page_down" => "PageDown",
        "up" | "arrowup" | "arrow_up" => "ArrowUp",
        "down" | "arrowdown" | "arrow_down" => "ArrowDown",
        "left" | "arrowleft" | "arrow_left" => "ArrowLeft",
        "right" | "arrowright" | "arrow_right" => "ArrowRight",
        "capslock" | "caps_lock" | "caps" => "CapsLock",
        "numlock" | "num_lock" => "NumLock",
        "scrolllock" | "scroll_lock" => "ScrollLock",
        "printscreen" | "prtsc" | "print_screen" => "PrintScreen",
        "pause" => "Pause",
        "contextmenu" | "menu" => "ContextMenu",
        "-" | "minus" => "Minus",
        "=" | "equal" | "equals" => "Equal",
        "[" | "bracketleft" => "BracketLeft",
        "]" | "bracketright" => "BracketRight",
        ";" | "semicolon" => "Semicolon",
        "'" | "quote" => "Quote",
        "`" | "backquote" => "Backquote",
        "\\" | "backslash" => "Backslash",
        "," | "comma" => "Comma",
        "." | "period" => "Period",
        "/" | "slash" => "Slash",
        "f1" => "F1",
        "f2" => "F2",
        "f3" => "F3",
        "f4" => "F4",
        "f5" => "F5",
        "f6" => "F6",
        "f7" => "F7",
        "f8" => "F8",
        "f9" => "F9",
        "f10" => "F10",
        "f11" => "F11",
        "f12" => "F12",
        _ => {
            if raw == " " {
                return "Space".to_string();
            }
            if lower.len() == 1 {
                let b = lower.as_bytes()[0];
                if b.is_ascii_lowercase() {
                    return format!("Key{}", (b as char).to_ascii_uppercase());
                }
                if b.is_ascii_digit() {
                    return format!("Digit{}", b as char);
                }
            }
            return trimmed.to_string();
        }
    };
    mapped.to_string()
}

/// Chuyển delta cuộn (số dòng/nấc) sang số bước rời rạc khác 0 nếu đủ lớn
pub fn scroll_steps(delta: f64) -> i32 {
    if delta.abs() < 0.05 {
        return 0;
    }
    let rounded = delta.round() as i32;
    if rounded != 0 {
        rounded.clamp(-20, 20)
    } else if delta > 0.0 {
        1
    } else {
        -1
    }
}

/// Tạo cặp sự kiện dịch chuyển chuột 1 pixel rồi trả lại vị trí ban đầu để báo hoạt động người dùng
/// (đánh thức màn hình tắt khi máy vẫn thức). Dùng toạ độ chuẩn hoá `[0.0, 1.0]` theo chiều rộng khung.
pub fn wake_display_nudge_events(width: u32, _height: u32) -> [RemoteInputEvent; 2] {
    let w = if width > 0 { width } else { 1920 } as f64;
    let step = (1.0 / w).min(0.5);
    let base_x = 0.5;
    let base_y = 0.5;
    [
        RemoteInputEvent::Move {
            x: (base_x + step).clamp(0.0, 1.0),
            y: base_y,
        },
        RemoteInputEvent::Move {
            x: base_x,
            y: base_y,
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Ipv6Addr;

    #[test]
    fn dead_input_session_requires_session_or_dbus_input_error() {
        for err in [
            "NotifyPointerMotionAbsolute: org.freedesktop.DBus.Error.AccessDenied: Invalid session",
            "Invalid session",
            "NotifyKeyboardKeysym: AccessDenied",
            "Mutter input: org.freedesktop.DBus.Error.AccessDenied",
        ] {
            assert!(is_dead_input_session(err));
        }
        for err in [
            "AccessDenied",
            "NotifyKeyboardKeycode: org.freedesktop.DBus.Error.Timeout",
            "NotifyPointerMotionAbsolute: Invalid arguments",
            "Phím không được hỗ trợ: ***",
        ] {
            assert!(!is_dead_input_session(err));
        }
    }

    #[test]
    fn remote_peer_blocks_loopback_and_own_lan_ips() {
        let locals = vec!["192.168.1.50".to_string(), "10.0.0.5".to_string()];
        assert!(!is_remote_peer(IpAddr::V4(Ipv4Addr::LOCALHOST), &locals));
        assert!(!is_remote_peer(IpAddr::V6(Ipv6Addr::LOCALHOST), &locals));
        assert!(!is_remote_peer(
            "::ffff:127.0.0.1".parse().unwrap(),
            &locals
        ));
        assert!(!is_remote_peer("192.168.1.50".parse().unwrap(), &locals));
        assert!(!is_remote_peer(
            "::ffff:192.168.1.50".parse().unwrap(),
            &locals
        ));
        assert!(is_remote_peer("192.168.1.99".parse().unwrap(), &locals));
        assert!(is_remote_peer(
            "::ffff:192.168.1.99".parse().unwrap(),
            &locals
        ));
        assert!(is_remote_peer("10.0.0.8".parse().unwrap(), &locals));
    }

    #[test]
    fn deserializes_remote_input_events() {
        let mv: RemoteInputEvent =
            serde_json::from_str(r#"{"type":"move","x":0.25,"y":0.75}"#).unwrap();
        assert_eq!(mv, RemoteInputEvent::Move { x: 0.25, y: 0.75 });

        let click: RemoteInputEvent =
            serde_json::from_str(r#"{"type":"mouse_down","button":"right","x":0.5,"y":0.5}"#)
                .unwrap();
        assert_eq!(
            click,
            RemoteInputEvent::MouseDown {
                button: MouseButton::Right,
                x: Some(0.5),
                y: Some(0.5),
            }
        );

        let key: RemoteInputEvent =
            serde_json::from_str(r#"{"type":"key_down","key":"ControlLeft"}"#).unwrap();
        assert_eq!(
            key,
            RemoteInputEvent::KeyDown {
                key: "ControlLeft".into(),
                text: None,
            }
        );

        let text: RemoteInputEvent =
            serde_json::from_str(r#"{"type":"text","text":"Xin chào"}"#).unwrap();
        assert_eq!(
            text,
            RemoteInputEvent::Text {
                text: "Xin chào".into()
            }
        );

        let rel: RemoteInputEvent = serde_json::from_str(r#"{"type":"release_all"}"#).unwrap();
        assert_eq!(rel, RemoteInputEvent::ReleaseAll);
    }

    #[test]
    fn maps_common_keys_for_linux_and_macos() {
        for key in [
            "Enter",
            "Backspace",
            "Tab",
            "Escape",
            "Space",
            "KeyA",
            "KeyC",
            "KeyV",
            "Digit0",
            "ControlLeft",
            "ShiftLeft",
            "AltLeft",
            "MetaLeft",
            "ArrowUp",
            "ArrowDown",
            "ArrowLeft",
            "ArrowRight",
            "Delete",
            "F1",
            "F12",
        ] {
            assert!(key_to_evdev(key).is_some(), "thiếu evdev cho {key}");
            assert!(key_to_macos_keycode(key).is_some(), "thiếu macOS cho {key}");
        }
        assert_eq!(button_to_evdev(MouseButton::Left), 272);
        assert_eq!(button_to_evdev(MouseButton::Right), 273);
        assert_eq!(button_to_evdev(MouseButton::Middle), 274);
    }

    #[test]
    fn char_to_keysym_handles_ascii_and_vietnamese_unicode() {
        assert_eq!(char_to_keysym('a'), Some(0x61));
        assert_eq!(char_to_keysym(' '), Some(0x20));
        assert_eq!(char_to_keysym('\n'), Some(0xff0d));
        assert_eq!(char_to_keysym('ư'), Some(0x0100_0000 | ('ư' as i32)));
        assert_eq!(char_to_keysym('ế'), Some(0x0100_0000 | ('ế' as i32)));
    }

    #[test]
    fn scroll_steps_preserves_small_nonzero_deltas() {
        assert_eq!(scroll_steps(0.0), 0);
        assert_eq!(scroll_steps(0.02), 0);
        assert_eq!(scroll_steps(0.3), 1);
        assert_eq!(scroll_steps(-0.3), -1);
        assert_eq!(scroll_steps(3.4), 3);
        assert_eq!(scroll_steps(-50.0), -20);
    }

    #[test]
    fn normalizes_common_key_aliases_and_keeps_w3c_codes() {
        assert_eq!(normalize_key_name("KeyA"), "KeyA");
        assert_eq!(normalize_key_name("ControlLeft"), "ControlLeft");
        assert_eq!(normalize_key_name("ctrl"), "ControlLeft");
        assert_eq!(normalize_key_name("CMD"), "MetaLeft");
        assert_eq!(normalize_key_name("option"), "AltLeft");
        assert_eq!(normalize_key_name("shift"), "ShiftLeft");
        assert_eq!(normalize_key_name("esc"), "Escape");
        assert_eq!(normalize_key_name("return"), "Enter");
        assert_eq!(normalize_key_name("a"), "KeyA");
        assert_eq!(normalize_key_name("7"), "Digit7");
        assert_eq!(normalize_key_name("f11"), "F11");
        assert_eq!(normalize_key_name("up"), "ArrowUp");
        assert_eq!(normalize_key_name(" "), "Space");
        assert!(is_supported_key(&normalize_key_name("ctrl")));
        assert!(is_supported_key(&normalize_key_name("v")));
        assert!(!is_supported_key("NotAKey"));
    }

    #[test]
    fn wake_display_nudge_moves_one_pixel_and_returns() {
        let [away, back] = wake_display_nudge_events(1920, 1080);
        match (away, back) {
            (RemoteInputEvent::Move { x: x1, y: y1 }, RemoteInputEvent::Move { x: x2, y: y2 }) => {
                assert!((x1 - x2 - (1.0 / 1920.0)).abs() < 1e-12);
                assert!((y1 - y2).abs() < 1e-12);
                assert!((0.0..=1.0).contains(&x1));
                assert!((0.0..=1.0).contains(&x2));
            }
            other => panic!("Kỳ vọng 2 sự kiện Move, nhận: {other:?}"),
        }

        // Khi chưa biết kích thước (0×0), lùi về chiều rộng mặc định 1920
        let [away_zero, back_zero] = wake_display_nudge_events(0, 0);
        assert_eq!(
            [away_zero, back_zero],
            wake_display_nudge_events(1920, 1080)
        );
    }

    #[test]
    fn redacts_sensitive_key_and_text_in_debug_and_summary() {
        let events = vec![
            RemoteInputEvent::Move { x: 0.2, y: 0.3 },
            RemoteInputEvent::KeyDown {
                key: "Digit4".into(),
                text: Some("4242".into()),
            },
            RemoteInputEvent::KeyUp {
                key: "Digit4".into(),
            },
            RemoteInputEvent::Text {
                text: "987654".into(),
            },
            RemoteInputEvent::ReleaseAll,
        ];

        for ev in &events {
            let dbg = format!("{ev:?}");
            assert!(!dbg.contains("Digit4"), "debug lộ key: {dbg}");
            assert!(!dbg.contains("4242"), "debug lộ KeyDown text: {dbg}");
            assert!(!dbg.contains("987654"), "debug lộ Text: {dbg}");
        }
        assert!(format!("{:?}", events[1]).contains("***"));
        assert!(format!("{:?}", events[2]).contains("***"));
        assert!(format!("{:?}", events[3]).contains("***"));

        let normal = summarize_events_redacted(&events, false);
        assert!(normal.contains("count=5"), "{normal}");
        assert!(normal.contains("move"), "{normal}");
        assert!(normal.contains("key_down(key=***,text=***)"), "{normal}");
        assert!(normal.contains("key_up(key=***)"), "{normal}");
        assert!(normal.contains("text(***)"), "{normal}");
        assert!(!normal.contains("Digit4"), "{normal}");
        assert!(!normal.contains("4242"), "{normal}");
        assert!(!normal.contains("987654"), "{normal}");

        let secret = summarize_events_redacted(&events, true);
        assert_eq!(secret, "count=5 secret=true ***");
        assert!(!secret.contains("Digit4"), "{secret}");
        assert!(!secret.contains("4242"), "{secret}");
        assert!(!secret.contains("987654"), "{secret}");
        assert!(!secret.contains("key_down"), "{secret}");
    }
}
