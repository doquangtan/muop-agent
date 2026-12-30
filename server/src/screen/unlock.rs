//! Mở khóa màn hình từ xa.
//! - Linux (GNOME Wayland): gửi phím trực tiếp qua dịch vụ uinput cô lập (`muop-wake`),
//!   không phụ thuộc phiên GNOME RemoteDesktop Portal và không tự mở hộp thoại chia sẻ.
//! - macOS: gửi qua kênh trợ năng tạm (`MacInputController`), không mở phiên quay.
#[cfg(any(target_os = "macos", test))]
use super::input::RemoteInputEvent as Event;
#[cfg(target_os = "macos")]
use super::InputBackend;
use super::{ScreenManager, ScreenStatus, TimedInputEvent};
use std::time::Duration;
use tokio::sync::Mutex;

static UNLOCK: Mutex<()> = Mutex::const_new(());
const UNKNOWN: &str = "Không xác định được trạng thái khóa của máy chủ.";
#[cfg(target_os = "linux")]
const UINPUT_NOT_READY: &str =
    "Kênh uinput mở khóa chưa sẵn sàng. Hãy cài dịch vụ bằng: bash packaging/gnome-wake/install.sh";
#[cfg(target_os = "linux")]
const UINPUT_OUTDATED: &str =
    "Kênh uinput mở khóa đang chạy bản cũ (chỉ đánh thức). Hãy cập nhật bằng: bash packaging/gnome-wake/install.sh";

#[cfg(target_os = "macos")]
fn mac_locked() -> Option<bool> {
    use core_foundation_sys::{base::*, dictionary::*, number::*, string::*};
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGSessionCopyCurrentDictionary() -> CFDictionaryRef;
    }
    // SAFETY: chỉ đọc các CFBoolean trong bản sao của phiên console, giải phóng
    // các khóa và dictionary do hàm Copy/Create trả về.
    unsafe {
        let session = CGSessionCopyCurrentDictionary();
        if session.is_null() {
            return None;
        }
        let flag = |key: &str| -> Option<bool> {
            let name = CFStringCreateWithBytes(
                std::ptr::null(),
                key.as_ptr(),
                key.len() as CFIndex,
                kCFStringEncodingUTF8,
                0,
            );
            if name.is_null() {
                return None;
            }
            let value = CFDictionaryGetValue(session, name.cast());
            CFRelease(name.cast());
            if value.is_null() || CFGetTypeID(value) != CFBooleanGetTypeID() {
                return None;
            }
            Some(CFBooleanGetValue(value.cast()))
        };
        let result = if flag("kCGSSessionOnConsoleKey") == Some(true)
            && flag("kCGSessionLoginDoneKey") == Some(true)
        {
            // Khi mở khóa, macOS bỏ khóa này khỏi dictionary.
            Some(flag("CGSSessionScreenIsLocked").unwrap_or(false))
        } else {
            None
        };
        CFRelease(session.cast());
        result
    }
}

#[cfg(target_os = "linux")]
async fn gnome_locked() -> Option<bool> {
    let bus = zbus::Connection::system().await.ok()?;
    let session = zbus::Proxy::new(
        &bus,
        super::LOGIN1_DEST,
        "/org/freedesktop/login1/session/auto",
        "org.freedesktop.login1.Session",
    )
    .await
    .ok()?;
    let locked: bool = session.get_property("LockedHint").await.ok()?;
    let active = super::portal::screensaver()
        .await
        .ok()?
        .call::<_, _, bool>("GetActive", &())
        .await
        .ok()?;
    (active == locked).then_some(locked)
}

/// Đọc trạng thái khóa màn hình hiện tại để cập nhật `ScreenStatus.screenLocked`.
/// Trên Linux ưu tiên đồng nhất `LockedHint` + `ScreenSaver.GetActive`, dự phòng `ScreenSaver.GetActive`
/// khi `session/auto` không gắn phiên đồ họa (ví dụ dịch vụ nền). Trên macOS dùng CoreGraphics.
pub(super) async fn is_screen_locked() -> Option<bool> {
    #[cfg(target_os = "linux")]
    {
        if let Some(v) = tokio::time::timeout(Duration::from_secs(2), gnome_locked())
            .await
            .ok()
            .flatten()
        {
            return Some(v);
        }
        let fallback = async {
            super::portal::screensaver()
                .await
                .ok()?
                .call::<_, _, bool>("GetActive", &())
                .await
                .ok()
        };
        tokio::time::timeout(Duration::from_secs(2), fallback)
            .await
            .ok()
            .flatten()
    }
    #[cfg(target_os = "macos")]
    {
        tokio::task::spawn_blocking(mac_locked).await.ok().flatten()
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

async fn locked() -> Result<bool, String> {
    #[cfg(target_os = "linux")]
    let value = tokio::time::timeout(Duration::from_secs(2), gnome_locked())
        .await
        .ok()
        .flatten();
    #[cfg(target_os = "macos")]
    let value = tokio::task::spawn_blocking(mac_locked).await.ok().flatten();
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    let value: Option<bool> = None;
    value.ok_or_else(|| UNKNOWN.into())
}

async fn require_locked() -> Result<(), String> {
    if locked().await? {
        Ok(())
    } else {
        Err("Máy chủ đã mở khóa. Không gửi mã.".into())
    }
}

async fn wait_until_unlocked() -> Result<(), String> {
    // Chờ hệ điều hành xử lý Enter. Không gửi lại phím nếu chưa xác nhận.
    let confirmed = async {
        loop {
            tokio::time::sleep(Duration::from_millis(250)).await;
            if matches!(locked().await, Ok(false)) {
                return;
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(4), confirmed)
        .await
        .map_err(|_| {
            "Chưa xác nhận được máy chủ đã mở khóa. Hãy kiểm tra màn hình máy chủ.".to_string()
        })
}

#[cfg(target_os = "linux")]
mod linux_uinput {
    use super::{
        super::{input::key_to_evdev, input::RemoteInputEvent as Event, TimedInputEvent},
        UINPUT_NOT_READY, UINPUT_OUTDATED,
    };
    use std::fmt;
    use std::future::Future;
    use std::path::{Path, PathBuf};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::UnixStream;
    use tokio::time::timeout;

    const KEY_ESC: u16 = 1;
    const KEY_1: u16 = 2;
    const KEY_ENTER: u16 = 28;
    const KEY_A: u16 = 30;
    const KEY_LEFTSHIFT: u16 = 42;
    const KEY_RIGHTSHIFT: u16 = 54;
    const KEY_SPACE: u16 = 57;

    const ACTION_UP: u8 = 0;
    const ACTION_DOWN: u8 = 1;
    const ACTION_DELAY: u8 = 2;

    const DEFAULT_KEY_DELAY_10MS: u8 = 2; // 20ms mỗi nhịp nhấn/nhả
    const MAX_BATCH_OPS: usize = 512;
    const MAX_TOTAL_OPS: usize = 1280;

    #[derive(Clone, Copy, PartialEq, Eq)]
    pub(super) struct UinputOp {
        pub(super) code: u16,
        pub(super) action: u8,
        pub(super) delay_10ms: u8,
    }

    impl fmt::Debug for UinputOp {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.debug_struct("UinputOp")
                .field("code", &"***")
                .field("action", &self.action)
                .field("delay_10ms", &self.delay_10ms)
                .finish()
        }
    }

    /// Gói kế hoạch mở khóa theo từng chặng để kiểm tra lại trạng thái khóa giữa các bước;
    /// tự xoá sạch bộ nhớ mã phím khi rời scope.
    pub(super) struct UnlockPlan {
        pub(super) chunks: Vec<Vec<UinputOp>>,
    }

    impl Drop for UnlockPlan {
        fn drop(&mut self) {
            for chunk in &mut self.chunks {
                wipe_ops(chunk);
            }
        }
    }

    fn wipe_bytes(buf: &mut [u8]) {
        for b in buf.iter_mut() {
            // SAFETY: b là con trỏ hợp lệ tới phần tử độc quyền trong slice.
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    }

    fn wipe_ops(ops: &mut [UinputOp]) {
        for op in ops.iter_mut() {
            // SAFETY: op là con trỏ hợp lệ tới phần tử độc quyền trong slice.
            unsafe {
                std::ptr::write_volatile(
                    op,
                    UinputOp {
                        code: 0,
                        action: 0,
                        delay_10ms: 0,
                    },
                );
            }
        }
        std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    }

    pub(super) fn is_allowed_uinput_key(code: u16) -> bool {
        code == KEY_ESC
            || code == KEY_SPACE
            || (KEY_1..=KEY_ENTER).contains(&code)
            || (KEY_A..=KEY_RIGHTSHIFT).contains(&code)
    }

    /// Ánh xạ ký tự ASCII in được (bố cục US QWERTY) và Tab/Enter sang `(evdev_code, shift)`.
    pub(super) fn ascii_to_uinput(ch: char) -> Option<(u16, bool)> {
        let pair = match ch {
            ' ' => (57, false),
            '\t' => (15, false),
            '\n' | '\r' => (28, false),
            '1' => (2, false),
            '!' => (2, true),
            '2' => (3, false),
            '@' => (3, true),
            '3' => (4, false),
            '#' => (4, true),
            '4' => (5, false),
            '$' => (5, true),
            '5' => (6, false),
            '%' => (6, true),
            '6' => (7, false),
            '^' => (7, true),
            '7' => (8, false),
            '&' => (8, true),
            '8' => (9, false),
            '*' => (9, true),
            '9' => (10, false),
            '(' => (10, true),
            '0' => (11, false),
            ')' => (11, true),
            '-' => (12, false),
            '_' => (12, true),
            '=' => (13, false),
            '+' => (13, true),
            '[' => (26, false),
            '{' => (26, true),
            ']' => (27, false),
            '}' => (27, true),
            ';' => (39, false),
            ':' => (39, true),
            '\'' => (40, false),
            '"' => (40, true),
            '`' => (41, false),
            '~' => (41, true),
            '\\' => (43, false),
            '|' => (43, true),
            ',' => (51, false),
            '<' => (51, true),
            '.' => (52, false),
            '>' => (52, true),
            '/' => (53, false),
            '?' => (53, true),
            'a'..='z' | 'A'..='Z' => {
                let shift = ch.is_ascii_uppercase();
                let code = match ch.to_ascii_lowercase() {
                    'q' => 16,
                    'w' => 17,
                    'e' => 18,
                    'r' => 19,
                    't' => 20,
                    'y' => 21,
                    'u' => 22,
                    'i' => 23,
                    'o' => 24,
                    'p' => 25,
                    'a' => 30,
                    's' => 31,
                    'd' => 32,
                    'f' => 33,
                    'g' => 34,
                    'h' => 35,
                    'j' => 36,
                    'k' => 37,
                    'l' => 38,
                    'z' => 44,
                    'x' => 45,
                    'c' => 46,
                    'v' => 47,
                    'b' => 48,
                    'n' => 49,
                    'm' => 50,
                    _ => return None,
                };
                (code, shift)
            }
            _ => return None,
        };
        Some(pair)
    }

    fn key_name_to_uinput(key: &str) -> Option<u16> {
        let code = if key == "NumpadEnter" {
            i32::from(KEY_ENTER)
        } else {
            key_to_evdev(key)?
        };
        let code = u16::try_from(code).ok()?;
        is_allowed_uinput_key(code).then_some(code)
    }

    fn to_delay_10ms(delay_ms: u64) -> u8 {
        if delay_ms == 0 {
            return DEFAULT_KEY_DELAY_10MS;
        }
        let clamped = delay_ms.min(1000);
        let units = clamped.div_ceil(10).min(100) as u8;
        units.max(DEFAULT_KEY_DELAY_10MS)
    }

    fn push_text_ops(out: &mut Vec<UinputOp>, text: &str, delay_ms: u64) -> Result<(), String> {
        let start_len = out.len();
        for ch in text.chars() {
            let Some((code, shift)) = ascii_to_uinput(ch) else {
                return Err(
                    "Kênh uinput chỉ hỗ trợ ký tự ASCII in được và các phím điều khiển cơ bản."
                        .into(),
                );
            };
            if shift {
                out.push(UinputOp {
                    code: KEY_LEFTSHIFT,
                    action: ACTION_DOWN,
                    delay_10ms: DEFAULT_KEY_DELAY_10MS,
                });
            }
            out.push(UinputOp {
                code,
                action: ACTION_DOWN,
                delay_10ms: DEFAULT_KEY_DELAY_10MS,
            });
            out.push(UinputOp {
                code,
                action: ACTION_UP,
                delay_10ms: DEFAULT_KEY_DELAY_10MS,
            });
            if shift {
                out.push(UinputOp {
                    code: KEY_LEFTSHIFT,
                    action: ACTION_UP,
                    delay_10ms: DEFAULT_KEY_DELAY_10MS,
                });
            }
        }
        if delay_ms > 0 {
            let units = to_delay_10ms(delay_ms);
            if out.len() > start_len {
                if let Some(last) = out.last_mut() {
                    last.delay_10ms = last.delay_10ms.max(units);
                }
            } else {
                out.push(UinputOp {
                    code: 0,
                    action: ACTION_DELAY,
                    delay_10ms: units,
                });
            }
        }
        Ok(())
    }

    fn append_event_ops(out: &mut Vec<UinputOp>, step: &TimedInputEvent) -> Result<(), String> {
        match &step.event {
            Event::KeyDown { key, text } => {
                if let Some(code) = key_name_to_uinput(key) {
                    out.push(UinputOp {
                        code,
                        action: ACTION_DOWN,
                        delay_10ms: to_delay_10ms(step.delay_ms),
                    });
                    Ok(())
                } else if key_to_evdev(key).is_some() {
                    Err("Phím không được phép qua kênh uinput mở khóa: ***".into())
                } else if let Some(t) = text.as_deref().filter(|s| !s.is_empty()) {
                    push_text_ops(out, t, step.delay_ms)
                } else {
                    Err("Phím không được phép qua kênh uinput mở khóa: ***".into())
                }
            }
            Event::KeyUp { key } => {
                let Some(code) = key_name_to_uinput(key) else {
                    return Err("Phím không được phép qua kênh uinput mở khóa: ***".into());
                };
                out.push(UinputOp {
                    code,
                    action: ACTION_UP,
                    delay_10ms: to_delay_10ms(step.delay_ms),
                });
                Ok(())
            }
            Event::Text { text } => push_text_ops(out, text, step.delay_ms),
            _ => Err("Kênh uinput mở khóa chỉ chấp nhận sự kiện bàn phím.".into()),
        }
    }

    /// Chuyển lô `TimedInputEvent` sang các chặng `UinputOp` để xác thực toàn bộ trước khi gõ
    /// và chèn điểm kiểm tra khóa sau phím đánh thức (`i == 2`) cũng như trước `Enter`.
    pub(super) fn plan_uinput_unlock(events: &[TimedInputEvent]) -> Result<UnlockPlan, String> {
        let mut chunks: Vec<Vec<UinputOp>> = Vec::new();
        let mut current: Vec<UinputOp> = Vec::new();
        let mut total_ops = 0usize;

        for (i, step) in events.iter().enumerate() {
            let checkpoint = i == 2
                || matches!(&step.event, Event::KeyDown { key, .. } if key == "Enter" || key == "NumpadEnter");
            if checkpoint && !current.is_empty() {
                chunks.push(std::mem::take(&mut current));
            }
            let before = current.len();
            if let Err(err) = append_event_ops(&mut current, step) {
                wipe_ops(&mut current);
                for c in &mut chunks {
                    wipe_ops(c);
                }
                return Err(err);
            }
            total_ops += current.len() - before;
            if total_ops > MAX_TOTAL_OPS {
                wipe_ops(&mut current);
                for c in &mut chunks {
                    wipe_ops(c);
                }
                return Err("Lô phím mở khóa vượt quá giới hạn cho phép của uinput.".into());
            }
        }
        if !current.is_empty() {
            chunks.push(current);
        }
        if chunks.is_empty() {
            return Err("Danh sách sự kiện phím mở khóa không được rỗng.".into());
        }
        Ok(UnlockPlan { chunks })
    }

    pub(super) fn uinput_socket_path() -> Result<PathBuf, String> {
        if cfg!(test) {
            return Err(UINPUT_NOT_READY.into());
        }
        let uid = unsafe { libc::geteuid() };
        let path = PathBuf::from(format!("/run/muop-wake-{uid}.sock"));
        if !path.exists() {
            return Err(UINPUT_NOT_READY.into());
        }
        Ok(path)
    }

    fn map_connect_err(err: std::io::Error) -> String {
        use std::io::ErrorKind;
        match err.kind() {
            ErrorKind::NotFound | ErrorKind::ConnectionRefused | ErrorKind::PermissionDenied => {
                UINPUT_NOT_READY.into()
            }
            _ => "Không kết nối được tới dịch vụ uinput mở khóa.".into(),
        }
    }

    /// Gửi lệnh `'W'` để đánh thức màn hình bằng Shift và xác nhận helper hỗ trợ giao thức mở khóa uinput.
    pub(super) async fn uinput_wake_probe(path: &Path) -> Result<(), String> {
        let mut stream = UnixStream::connect(path).await.map_err(map_connect_err)?;
        timeout(Duration::from_millis(2000), async {
            stream
                .write_all(b"W")
                .await
                .map_err(|_| "Không gửi được lệnh đánh thức tới dịch vụ uinput.".to_string())?;
            stream
                .flush()
                .await
                .map_err(|_| "Không gửi được lệnh đánh thức tới dịch vụ uinput.".to_string())?;
            let reply = stream
                .read_u8()
                .await
                .map_err(|_| "Dịch vụ uinput không xác nhận đánh thức màn hình.".to_string())?;
            match reply {
                b'U' => {
                    // Đợi tiến trình helper đóng socket gọn gàng để không va MaxConnections=1.
                    let mut drain = [0u8; 1];
                    let _ = timeout(Duration::from_millis(300), stream.read(&mut drain)).await;
                    Ok(())
                }
                b'K' => Err(UINPUT_OUTDATED.into()),
                _ => Err("Dịch vụ uinput trả về phản hồi không hợp lệ.".into()),
            }
        })
        .await
        .map_err(|_| "Quá thời gian chờ dịch vụ uinput đánh thức màn hình.".to_string())?
    }

    pub(super) struct UinputSession {
        stream: UnixStream,
    }

    impl UinputSession {
        pub(super) async fn open(path: &Path) -> Result<Self, String> {
            let mut stream = UnixStream::connect(path).await.map_err(map_connect_err)?;
            timeout(Duration::from_millis(2500), async {
                stream
                    .write_all(b"S")
                    .await
                    .map_err(|_| "Không mở được phiên bàn phím ảo uinput.".to_string())?;
                stream
                    .flush()
                    .await
                    .map_err(|_| "Không mở được phiên bàn phím ảo uinput.".to_string())?;
                let ready = stream
                    .read_u8()
                    .await
                    .map_err(|_| "Dịch vụ uinput đóng kết nối khi tạo bàn phím ảo.".to_string())?;
                match ready {
                    b'R' => Ok::<(), String>(()),
                    b'K' => Err(UINPUT_OUTDATED.into()),
                    _ => Err("Không khởi tạo được bàn phím ảo uinput để mở khóa.".into()),
                }
            })
            .await
            .map_err(|_| "Quá thời gian khởi tạo bàn phím ảo uinput.".to_string())??;
            Ok(Self { stream })
        }

        pub(super) async fn send_ops(&mut self, ops: &[UinputOp]) -> Result<(), String> {
            for batch in ops.chunks(MAX_BATCH_OPS) {
                let count = batch.len() as u16;
                let mut frame = Vec::with_capacity(3 + batch.len() * 4);
                frame.push(b'K');
                frame.extend_from_slice(&count.to_be_bytes());
                for op in batch {
                    frame.extend_from_slice(&op.code.to_be_bytes());
                    frame.push(op.action);
                    frame.push(op.delay_10ms);
                }
                let write_res = async {
                    self.stream.write_all(&frame).await?;
                    self.stream.flush().await
                }
                .await;
                wipe_bytes(&mut frame);
                write_res.map_err(|_| {
                    "Không thể gửi phím qua kênh uinput. Hãy kiểm tra màn hình máy chủ.".to_string()
                })?;
                let ack = self.stream.read_u8().await.map_err(|_| {
                    "Không thể tiếp tục nhập mã qua uinput. Hãy kiểm tra màn hình máy chủ."
                        .to_string()
                })?;
                if ack != b'A' {
                    return Err(
                        "Không thể tiếp tục nhập mã qua uinput. Hãy kiểm tra màn hình máy chủ."
                            .into(),
                    );
                }
            }
            Ok(())
        }

        pub(super) async fn close(mut self) -> Result<(), String> {
            let res = timeout(Duration::from_millis(1500), async {
                self.stream
                    .write_all(b"Q")
                    .await
                    .map_err(|_| "Không đóng được phiên uinput.".to_string())?;
                self.stream
                    .flush()
                    .await
                    .map_err(|_| "Không đóng được phiên uinput.".to_string())?;
                let done = self
                    .stream
                    .read_u8()
                    .await
                    .map_err(|_| "Dịch vụ uinput không xác nhận đóng thiết bị.".to_string())?;
                if done == b'U' {
                    Ok(())
                } else {
                    Err("Dịch vụ uinput đóng thiết bị không thành công.".into())
                }
            })
            .await
            .map_err(|_| "Quá thời gian đóng phiên uinput.".to_string())?;
            res
        }
    }

    /// Thực thi kế hoạch mở khóa qua một phiên uinput duy nhất, kiểm tra lại trạng thái khóa
    /// trước mỗi chặng kế tiếp để không bao giờ gõ mật khẩu vào phiên đã mở.
    pub(super) async fn run_uinput_unlock<F, Fut>(
        socket_path: &Path,
        plan: UnlockPlan,
        mut check_locked: F,
    ) -> Result<(), String>
    where
        F: FnMut() -> Fut,
        Fut: Future<Output = Result<(), String>>,
    {
        let mut session = UinputSession::open(socket_path).await?;
        let send_result = timeout(Duration::from_secs(10), async {
            for (idx, chunk) in plan.chunks.iter().enumerate() {
                if idx > 0 {
                    check_locked().await?;
                }
                session.send_ops(chunk).await?;
            }
            Ok::<_, String>(())
        })
        .await;

        match send_result {
            Ok(Ok(())) => {
                session.close().await?;
                Ok(())
            }
            Ok(Err(err)) => {
                let _ = session.close().await;
                Err(err)
            }
            Err(_) => {
                let _ = session.close().await;
                Err("Quá thời gian gửi mã mở khóa qua uinput.".into())
            }
        }
    }
}

impl ScreenManager {
    #[cfg(target_os = "macos")]
    fn unlock_channel(&self) -> Result<InputBackend, String> {
        if !super::mac_input::accessibility_granted() {
            return Err(super::mac_input::ACCESSIBILITY_MSG.into());
        }
        // Kênh tạm, không bật stream hoặc cấp quyền điều khiển cho socket khác.
        Ok(InputBackend::Mac(std::sync::Arc::new(
            super::mac_input::MacInputController::new(),
        )))
    }

    pub async fn check_unlock(&self) -> Result<(), String> {
        #[cfg(target_os = "linux")]
        {
            let _guard = UNLOCK
                .try_lock()
                .map_err(|_| "Đang xử lý yêu cầu mở khóa khác.")?;
            let socket_path = linux_uinput::uinput_socket_path()?;
            // Client chỉ chờ 5 giây. Xác nhận máy đang khóa, đánh thức và kiểm tra helper uinput,
            // sau đó kiểm tra lại trạng thái khóa trước khi cho phép client gửi mật khẩu.
            tokio::time::timeout(Duration::from_millis(4500), async {
                require_locked().await?;
                linux_uinput::uinput_wake_probe(&socket_path).await?;
                // Đọc lại trạng thái, bật qua Mutter nếu Shift chưa bật màn hình.
                tokio::time::timeout(
                    Duration::from_millis(800),
                    super::portal::wake_mutter_display(),
                )
                .await
                .map_err(|_| "Hết thời gian chờ GNOME bật màn hình.".to_string())??;
                require_locked().await
            })
            .await
            .map_err(|_| "Quá thời gian kiểm tra GNOME. Chưa gửi mã.")?
        }
        #[cfg(target_os = "macos")]
        {
            require_locked().await?;
            self.unlock_channel().map(|_| ())
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            Err("Mở khóa màn hình từ xa chưa được hỗ trợ trên hệ điều hành này.".into())
        }
    }

    pub async fn unlock(
        self: &std::sync::Arc<Self>,
        events: Vec<TimedInputEvent>,
    ) -> Result<ScreenStatus, String> {
        let _guard = UNLOCK
            .try_lock()
            .map_err(|_| "Đang xử lý yêu cầu mở khóa khác.")?;
        #[cfg(target_os = "linux")]
        {
            let plan = linux_uinput::plan_uinput_unlock(&events)?;
            let socket_path = linux_uinput::uinput_socket_path()?;
            require_locked().await?;
            linux_uinput::run_uinput_unlock(&socket_path, plan, require_locked).await?;
            wait_until_unlocked().await?;
            self.set_screen_locked(false);
            Ok(self.status())
        }
        #[cfg(target_os = "macos")]
        {
            let channel = self.unlock_channel()?;
            require_locked().await?;
            super::wake_display_mac().await?;
            let send = async {
                for (i, step) in events.into_iter().enumerate() {
                    // Sau khi đánh thức và ngay trước khi xác nhận, không gõ vào phiên đã mở.
                    if i == 2 || matches!(&step.event, Event::KeyDown { key, .. } if key == "Enter")
                    {
                        require_locked().await?;
                    }
                    self.dispatch_input(&channel, step.event).await?;
                    if step.delay_ms > 0 {
                        tokio::time::sleep(Duration::from_millis(step.delay_ms.min(1000))).await;
                    }
                }
                Ok::<_, String>(())
            };
            match tokio::time::timeout(Duration::from_secs(8), send).await {
                Ok(Ok(())) => {}
                failure => {
                    let _ = self.dispatch_input(&channel, Event::ReleaseAll).await;
                    return Err(match failure {
                        Err(_) => "Quá thời gian gửi mã mở khóa.".into(),
                        Ok(_) => {
                            "Không thể tiếp tục nhập mã. Hãy kiểm tra màn hình máy chủ.".into()
                        }
                    });
                }
            }
            wait_until_unlocked().await?;
            self.set_screen_locked(false);
            Ok(self.status())
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            let _ = events;
            Err("Mở khóa màn hình từ xa chưa được hỗ trợ trên hệ điều hành này.".into())
        }
    }
}

#[cfg(target_os = "linux")]
#[cfg(test)]
mod tests {
    use super::linux_uinput::*;
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::UnixListener;

    fn temp_sock(label: &str) -> std::path::PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "muop-unlock-{label}-{}-{n}.sock",
            std::process::id()
        ))
    }

    #[test]
    fn ascii_to_uinput_covers_all_95_printable_ascii_and_rejects_non_ascii() {
        for byte in 0x20u8..=0x7Eu8 {
            let ch = byte as char;
            let mapped = ascii_to_uinput(ch);
            assert!(mapped.is_some(), "thiếu ánh xạ ASCII cho 0x{byte:02x}");
            let (code, _) = mapped.unwrap();
            assert!(
                is_allowed_uinput_key(code),
                "mã {code} không nằm trong danh sách cho phép"
            );
        }
        assert_eq!(ascii_to_uinput('\t'), Some((15, false)));
        assert_eq!(ascii_to_uinput('\n'), Some((28, false)));
        assert_eq!(ascii_to_uinput('\r'), Some((28, false)));
        assert_eq!(ascii_to_uinput('ế'), None);
        assert_eq!(ascii_to_uinput('\u{0007}'), None);
    }

    #[test]
    fn plan_uinput_unlock_splits_checkpoints_and_encodes_shift_and_delays() {
        let events = vec![
            TimedInputEvent {
                event: Event::KeyDown {
                    key: "Space".into(),
                    text: None,
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyUp {
                    key: "Space".into(),
                },
                delay_ms: 300,
            },
            TimedInputEvent {
                event: Event::KeyDown {
                    key: "Backspace".into(),
                    text: None,
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyUp {
                    key: "Backspace".into(),
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::Text { text: "A".into() },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::Text { text: "b!".into() },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyDown {
                    key: "Enter".into(),
                    text: None,
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyUp {
                    key: "Enter".into(),
                },
                delay_ms: 0,
            },
        ];

        let plan = plan_uinput_unlock(&events).unwrap();
        assert_eq!(plan.chunks.len(), 3);

        // Chặng 0: Space down + Space up (delay 300ms = 30 * 10ms)
        assert_eq!(plan.chunks[0].len(), 2);
        assert_eq!(plan.chunks[0][0].code, 57);
        assert_eq!(plan.chunks[0][0].action, 1);
        assert_eq!(plan.chunks[0][1].code, 57);
        assert_eq!(plan.chunks[0][1].action, 0);
        assert_eq!(plan.chunks[0][1].delay_10ms, 30);

        // Chặng 1: Backspace (2) + 'A' (4) + 'b' (2) + '!' (4) = 12 ops
        assert_eq!(plan.chunks[1].len(), 12);
        let codes: Vec<(u16, u8)> = plan.chunks[1].iter().map(|o| (o.code, o.action)).collect();
        assert_eq!(
            codes,
            vec![
                (14, 1),
                (14, 0),
                (42, 1),
                (30, 1),
                (30, 0),
                (42, 0),
                (48, 1),
                (48, 0),
                (42, 1),
                (2, 1),
                (2, 0),
                (42, 0),
            ]
        );

        // Chặng 2: Enter down + Enter up
        assert_eq!(plan.chunks[2].len(), 2);
        assert_eq!(plan.chunks[2][0].code, 28);
        assert_eq!(plan.chunks[2][0].action, 1);
        assert_eq!(plan.chunks[2][1].code, 28);
        assert_eq!(plan.chunks[2][1].action, 0);

        // Debug của UinputOp không lộ mã phím
        let dbg = format!("{:?}", plan.chunks[1][3]);
        assert!(dbg.contains("***"));
        assert!(!dbg.contains("30"));
    }

    #[test]
    fn plan_uinput_unlock_rejects_disallowed_keys_and_non_ascii_without_leaking() {
        for bad_key in ["ControlLeft", "AltLeft", "MetaLeft", "F1", "CapsLock"] {
            let err = plan_uinput_unlock(&[TimedInputEvent {
                event: Event::KeyDown {
                    key: bad_key.into(),
                    text: None,
                },
                delay_ms: 0,
            }])
            .err()
            .expect("phải từ chối phím ngoài danh sách");
            assert!(err.contains("***"));
            assert!(!err.contains(bad_key));
        }

        let err = plan_uinput_unlock(&[TimedInputEvent {
            event: Event::Text {
                text: "MậtKhẩu123".into(),
            },
            delay_ms: 0,
        }])
        .err()
        .expect("phải từ chối ký tự ngoài ASCII");
        assert!(!err.contains("MậtKhẩu"));
        assert!(!err.contains("123"));
    }

    #[tokio::test]
    async fn uinput_wake_probe_handles_new_old_invalid_and_missing_helper() {
        let missing = temp_sock("missing");
        let err = uinput_wake_probe(&missing).await.unwrap_err();
        assert!(err.contains("chưa sẵn sàng"));
        assert!(err.contains("install.sh"));

        let path = temp_sock("probe");
        let listener = UnixListener::bind(&path).unwrap();
        for (reply, expected_ok, expected_substr) in [
            (b"U".as_slice(), true, ""),
            (b"K".as_slice(), false, "bản cũ"),
            (b"E".as_slice(), false, "không hợp lệ"),
            (b"".as_slice(), false, "không xác nhận"),
        ] {
            let server = async {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut mode = [0u8; 1];
                sock.read_exact(&mut mode).await.unwrap();
                assert_eq!(mode[0], b'W');
                if !reply.is_empty() {
                    sock.write_all(reply).await.unwrap();
                }
                sock.shutdown().await.unwrap();
            };
            let (res, _) = tokio::join!(uinput_wake_probe(&path), server);
            assert_eq!(res.is_ok(), expected_ok);
            if !expected_ok {
                assert!(
                    res.unwrap_err().contains(expected_substr),
                    "thiếu '{expected_substr}'"
                );
            }
        }
        std::fs::remove_file(path).unwrap();
    }

    #[tokio::test]
    async fn run_uinput_unlock_streams_chunks_and_closes_cleanly() {
        let path = temp_sock("session-ok");
        let listener = UnixListener::bind(&path).unwrap();
        let events = vec![
            TimedInputEvent {
                event: Event::KeyDown {
                    key: "Space".into(),
                    text: None,
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyUp {
                    key: "Space".into(),
                },
                delay_ms: 300,
            },
            TimedInputEvent {
                event: Event::Text { text: "7Z".into() },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyDown {
                    key: "Enter".into(),
                    text: None,
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyUp {
                    key: "Enter".into(),
                },
                delay_ms: 0,
            },
        ];
        let plan = plan_uinput_unlock(&events).unwrap();

        let server = async {
            let (mut sock, _) = listener.accept().await.unwrap();
            assert_eq!(sock.read_u8().await.unwrap(), b'S');
            sock.write_all(b"R").await.unwrap();

            let mut received_chunks = Vec::new();
            loop {
                let cmd = sock.read_u8().await.unwrap();
                match cmd {
                    b'K' => {
                        let count = sock.read_u16().await.unwrap() as usize;
                        let mut raw = vec![0u8; count * 4];
                        sock.read_exact(&mut raw).await.unwrap();
                        let ops: Vec<(u16, u8, u8)> = raw
                            .chunks_exact(4)
                            .map(|c| (u16::from_be_bytes([c[0], c[1]]), c[2], c[3]))
                            .collect();
                        received_chunks.push(ops);
                        sock.write_all(b"A").await.unwrap();
                    }
                    b'Q' => {
                        sock.write_all(b"U").await.unwrap();
                        break;
                    }
                    other => panic!("lệnh bất ngờ: {other}"),
                }
            }
            received_chunks
        };

        let mut lock_checks = 0usize;
        let client = run_uinput_unlock(&path, plan, || {
            lock_checks += 1;
            async { Ok(()) }
        });
        let (res, chunks) = tokio::join!(client, server);
        res.unwrap();
        assert_eq!(lock_checks, 2);
        assert_eq!(chunks.len(), 3);
        assert_eq!(chunks[0], vec![(57, 1, 2), (57, 0, 30)]);
        assert_eq!(
            chunks[1],
            vec![
                (8, 1, 2),
                (8, 0, 2),
                (42, 1, 2),
                (44, 1, 2),
                (44, 0, 2),
                (42, 0, 2),
            ]
        );
        assert_eq!(chunks[2], vec![(28, 1, 2), (28, 0, 2)]);
        std::fs::remove_file(path).unwrap();
    }

    #[tokio::test]
    async fn run_uinput_unlock_aborts_before_password_when_already_unlocked() {
        let path = temp_sock("session-abort");
        let listener = UnixListener::bind(&path).unwrap();
        let events = vec![
            TimedInputEvent {
                event: Event::KeyDown {
                    key: "Space".into(),
                    text: None,
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyUp {
                    key: "Space".into(),
                },
                delay_ms: 300,
            },
            TimedInputEvent {
                event: Event::Text {
                    text: "Secret99".into(),
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyDown {
                    key: "Enter".into(),
                    text: None,
                },
                delay_ms: 0,
            },
            TimedInputEvent {
                event: Event::KeyUp {
                    key: "Enter".into(),
                },
                delay_ms: 0,
            },
        ];
        let plan = plan_uinput_unlock(&events).unwrap();

        let server = async {
            let (mut sock, _) = listener.accept().await.unwrap();
            assert_eq!(sock.read_u8().await.unwrap(), b'S');
            sock.write_all(b"R").await.unwrap();
            let mut batches = 0usize;
            loop {
                let cmd = sock.read_u8().await.unwrap();
                match cmd {
                    b'K' => {
                        let count = sock.read_u16().await.unwrap() as usize;
                        let mut raw = vec![0u8; count * 4];
                        sock.read_exact(&mut raw).await.unwrap();
                        batches += 1;
                        sock.write_all(b"A").await.unwrap();
                    }
                    b'Q' => {
                        sock.write_all(b"U").await.unwrap();
                        break;
                    }
                    other => panic!("lệnh bất ngờ: {other}"),
                }
            }
            batches
        };

        let client = run_uinput_unlock(&path, plan, || async {
            Err("Máy chủ đã mở khóa. Không gửi mã.".into())
        });
        let (res, batches) = tokio::join!(client, server);
        assert!(res.unwrap_err().contains("đã mở khóa"));
        // Chỉ gửi chặng Space đánh thức, không bao giờ gửi chặng mật khẩu hay Enter.
        assert_eq!(batches, 1);
        std::fs::remove_file(path).unwrap();
    }

    #[tokio::test]
    async fn run_uinput_unlock_rejects_outdated_shift_only_helper_without_sending_keys() {
        let path = temp_sock("session-outdated");
        let listener = UnixListener::bind(&path).unwrap();
        let events = vec![TimedInputEvent {
            event: Event::Text {
                text: "1234".into(),
            },
            delay_ms: 0,
        }];
        let plan = plan_uinput_unlock(&events).unwrap();

        let server = async {
            let (mut sock, _) = listener.accept().await.unwrap();
            assert_eq!(sock.read_u8().await.unwrap(), b'S');
            // Helper bản cũ chỉ trả 'K' rồi đóng socket.
            sock.write_all(b"K").await.unwrap();
            sock.shutdown().await.unwrap();
            let mut extra = Vec::new();
            let _ = sock.read_to_end(&mut extra).await;
            extra
        };

        let (res, extra) =
            tokio::join!(run_uinput_unlock(&path, plan, || async { Ok(()) }), server);
        let err = res.unwrap_err();
        assert!(err.contains("bản cũ"));
        assert!(err.contains("install.sh"));
        assert!(extra.is_empty(), "không được gửi phím sang helper bản cũ");
        std::fs::remove_file(path).unwrap();
    }
}
