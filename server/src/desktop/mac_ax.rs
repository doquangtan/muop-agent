//! Accessibility for the logged-in macOS desktop. AX actions address controls
//! directly; this backend never posts input events or requests keyboard focus.

use super::atspi::{ActResult, TextResult, TreeResult};
use super::types::*;
use core_foundation_sys::{array::*, base::*, dictionary::*, number::*, string::*};
use std::{
    collections::{BTreeMap, VecDeque},
    ffi::c_void,
    ptr,
    sync::OnceLock,
    time::{Duration, Instant},
};
use tokio::sync::{mpsc, oneshot};

type Ax = *const c_void;

#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    fn AXUIElementCreateApplication(pid: i32) -> Ax;
    fn AXUIElementCreateSystemWide() -> Ax;
    fn AXUIElementGetTypeID() -> CFTypeID;
    fn AXUIElementGetPid(element: Ax, pid: *mut i32) -> i32;
    fn AXUIElementSetMessagingTimeout(element: Ax, seconds: f32) -> i32;
    fn AXUIElementCopyAttributeValue(element: Ax, attr: CFStringRef, out: *mut CFTypeRef) -> i32;
    fn AXUIElementCopyAttributeValues(
        element: Ax,
        attr: CFStringRef,
        offset: CFIndex,
        limit: CFIndex,
        out: *mut CFArrayRef,
    ) -> i32;
    fn AXUIElementGetAttributeValueCount(
        element: Ax,
        attr: CFStringRef,
        count: *mut CFIndex,
    ) -> i32;
    fn AXUIElementIsAttributeSettable(element: Ax, attr: CFStringRef, out: *mut Boolean) -> i32;
    fn AXUIElementSetAttributeValue(element: Ax, attr: CFStringRef, value: CFTypeRef) -> i32;
    fn AXUIElementCopyActionNames(element: Ax, out: *mut CFArrayRef) -> i32;
    fn AXUIElementPerformAction(element: Ax, action: CFStringRef) -> i32;
    fn AXUIElementCopyElementAtPosition(application: Ax, x: f32, y: f32, element: *mut Ax) -> i32;
}

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGWindowListCopyWindowInfo(options: u32, window: u32) -> CFArrayRef;
    static kCGWindowOwnerPID: CFStringRef;
    static kCGWindowOwnerName: CFStringRef;
    static kCGWindowLayer: CFStringRef;
}

const AX_OK: i32 = 0;
const AX_UNSUPPORTED: i32 = -25205;
const AX_NO_VALUE: i32 = -25212;
const PAGE: usize = 20_000;
const MAX_TEXT: usize = 250_000;
const TTL: Duration = Duration::from_secs(300);

/// A Create/Copy result or an explicitly retained CF value. Objects remain on
/// the AX worker, so the wrapper doesn't require any Send or Sync assumption.
struct Cf(CFTypeRef);

impl Cf {
    fn owned(value: CFTypeRef) -> Option<Self> {
        (!value.is_null()).then_some(Self(value))
    }

    fn retain(value: CFTypeRef) -> Option<Self> {
        if value.is_null() {
            return None;
        }
        Some(Self(unsafe { CFRetain(value) }))
    }

    fn string(value: &str) -> Self {
        Self(
            unsafe {
                CFStringCreateWithBytes(
                    ptr::null(),
                    value.as_ptr(),
                    value.len() as CFIndex,
                    kCFStringEncodingUTF8,
                    0,
                )
            }
            .cast(),
        )
    }

    fn string_ref(&self) -> CFStringRef {
        self.0.cast()
    }
}

impl Drop for Cf {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CFRelease(self.0) };
        }
    }
}

fn cf_string(value: CFTypeRef) -> Option<String> {
    if value.is_null() || unsafe { CFGetTypeID(value) != CFStringGetTypeID() } {
        return None;
    }
    let value = value.cast();
    let len = unsafe { CFStringGetLength(value) } as usize;
    if len > MAX_TEXT {
        return None;
    }
    let mut data = vec![0; len * 3];
    let mut bytes = 0;
    let converted = unsafe {
        CFStringGetBytes(
            value,
            CFRange {
                location: 0,
                length: len as CFIndex,
            },
            kCFStringEncodingUTF8,
            0,
            0,
            data.as_mut_ptr(),
            data.len() as CFIndex,
            &mut bytes,
        )
    };
    (converted as usize == len)
        .then(|| String::from_utf8_lossy(&data[..bytes as usize]).into_owned())
}

fn items(array: &Cf) -> impl Iterator<Item = CFTypeRef> + '_ {
    let array = array.0.cast();
    (0..unsafe { CFArrayGetCount(array) }).map(move |i| unsafe { CFArrayGetValueAtIndex(array, i) })
}

fn ax_items(array: &Cf) -> impl Iterator<Item = Cf> + '_ {
    items(array).filter_map(|value| {
        (!value.is_null() && unsafe { CFGetTypeID(value) == AXUIElementGetTypeID() })
            .then(|| Cf::retain(value))
            .flatten()
    })
}

fn attr(element: &Cf, key: &str) -> Result<Cf, i32> {
    let key = Cf::string(key);
    let mut value = ptr::null();
    let code = unsafe { AXUIElementCopyAttributeValue(element.0, key.string_ref(), &mut value) };
    match (code, Cf::owned(value)) {
        (AX_OK, Some(value)) => Ok(value),
        (AX_OK, None) => Err(AX_NO_VALUE),
        (code, _) => Err(code),
    }
}

fn string_attr(element: &Cf, key: &str) -> Option<String> {
    cf_string(attr(element, key).ok()?.0)
}

fn bool_attr(element: &Cf, key: &str) -> Option<bool> {
    let value = attr(element, key).ok()?;
    (unsafe { CFGetTypeID(value.0) == CFBooleanGetTypeID() })
        .then(|| unsafe { CFBooleanGetValue(value.0.cast()) })
}

fn number(value: CFTypeRef) -> Option<i32> {
    let mut n = 0i32;
    (!value.is_null()
        && unsafe { CFGetTypeID(value) == CFNumberGetTypeID() }
        && unsafe {
            CFNumberGetValue(
                value.cast(),
                kCFNumberSInt32Type,
                ptr::from_mut(&mut n).cast(),
            )
        })
    .then_some(n)
}

fn settable(element: &Cf) -> bool {
    let key = Cf::string("AXValue");
    let mut allowed = 0;
    let code = unsafe { AXUIElementIsAttributeSettable(element.0, key.string_ref(), &mut allowed) };
    code == AX_OK && allowed != 0
}

fn children(element: &Cf, key: &str, limit: usize) -> (usize, Vec<Cf>) {
    let key = Cf::string(key);
    let mut count = 0;
    if unsafe { AXUIElementGetAttributeValueCount(element.0, key.string_ref(), &mut count) }
        != AX_OK
        || count <= 0
    {
        return (0, Vec::new());
    }
    if limit == 0 {
        return (count as usize, Vec::new());
    }
    let mut out = ptr::null();
    let code = unsafe {
        AXUIElementCopyAttributeValues(
            element.0,
            key.string_ref(),
            0,
            count.min(limit as CFIndex),
            &mut out,
        )
    };
    let array = Cf::owned(out.cast());
    let elements = array
        .filter(|_| code == AX_OK)
        .map(|array| ax_items(&array).collect())
        .unwrap_or_default();
    (count as usize, elements)
}

fn actions(element: &Cf) -> Vec<String> {
    let mut out = ptr::null();
    let code = unsafe { AXUIElementCopyActionNames(element.0, &mut out) };
    Cf::owned(out.cast())
        .filter(|_| code == AX_OK)
        .map(|array| items(&array).filter_map(cf_string).collect())
        .unwrap_or_default()
}

fn ax_error(code: i32) -> String {
    match code {
        -25202 => "Phần tử đã đổi hoặc cửa sổ đã đóng. Hãy tải lại cây giao diện.".into(),
        -25204 => "Ứng dụng không phản hồi yêu cầu trợ năng.".into(),
        -25211 => crate::screen::mac_input::ACCESSIBILITY_MSG.into(),
        AX_UNSUPPORTED | AX_NO_VALUE => "Ứng dụng không hỗ trợ thao tác này trên phần tử.".into(),
        _ => format!("Ứng dụng từ chối thao tác trợ năng (AX {code})."),
    }
}

/// Đặt `AXManualAccessibility` lên ứng dụng để Chromium/Electron tạo cây trợ năng của nội dung web.
/// Chỉ đổi một thuộc tính; không đưa con trỏ, không đổi focus.
fn enable_web_accessibility(app: &Cf) {
    let key = Cf::string("AXManualAccessibility");
    let value = unsafe { kCFBooleanTrue } as CFTypeRef;
    let _ = unsafe { AXUIElementSetAttributeValue(app.0, key.string_ref(), value) };
}

/// Bấm nút AX ngay tại điểm toàn cục `(x, y)`: không di chuyển con trỏ, không đổi focus.
/// Trả `false` khi không có phần tử hoặc phần tử không có `AXPress` (người gọi rơi về chuột thật).
fn press_at_point(x: f64, y: f64) -> bool {
    let Some(system) = Cf::owned(unsafe { AXUIElementCreateSystemWide() }) else {
        return false;
    };
    let mut found: Ax = ptr::null();
    let status =
        unsafe { AXUIElementCopyElementAtPosition(system.0, x as f32, y as f32, &mut found) };
    let Some(element) = (status == 0).then(|| Cf::owned(found)).flatten() else {
        return false;
    };
    if !actions(&element).iter().any(|a| a == "AXPress") {
        return false;
    }
    let action = Cf::string("AXPress");
    accepted(unsafe { AXUIElementPerformAction(element.0, action.string_ref()) }).is_ok()
}

fn accepted(code: i32) -> Result<(), String> {
    if code == AX_OK {
        Ok(())
    } else {
        Err(ax_error(code))
    }
}

fn secure(element: &Cf) -> bool {
    // A field with inaccessible role information is not safe to read.
    match attr(element, "AXSubrole") {
        Ok(subrole) => cf_string(subrole.0).is_none_or(|v| v == "AXSecureTextField"),
        Err(AX_UNSUPPORTED | AX_NO_VALUE) => false,
        Err(_) => true,
    }
}

fn role_name(raw: &str) -> &str {
    match raw {
        "AXApplication" => "application",
        "AXWindow" => "window",
        "AXButton" => "button",
        "AXCheckBox" => "check box",
        "AXRadioButton" => "radio button",
        "AXTextField" | "AXComboBox" => "entry",
        "AXTextArea" => "text",
        "AXStaticText" => "label",
        "AXMenuItem" => "menu item",
        "AXLink" => "link",
        "AXRow" => "list item",
        "AXGroup" => "group",
        role => role,
    }
}

fn is_text(role: &str) -> bool {
    matches!(
        role,
        "AXTextField" | "AXComboBox" | "AXTextArea" | "AXStaticText"
    )
}

fn title(element: &Cf) -> String {
    string_attr(element, "AXTitle").unwrap_or_default()
}

struct App {
    pid: i32,
    name: String,
    element: Cf,
}

fn desktop_apps() -> Vec<App> {
    const EXCLUDE_DESKTOP: u32 = 1 << 4;
    let mut owners = BTreeMap::new();
    if let Some(windows) =
        Cf::owned(unsafe { CGWindowListCopyWindowInfo(EXCLUDE_DESKTOP, 0) }.cast())
    {
        for window in items(&windows) {
            let key = |key: CFStringRef| unsafe { CFDictionaryGetValue(window.cast(), key.cast()) };
            if number(key(unsafe { kCGWindowLayer })) != Some(0) {
                continue;
            }
            if let Some(pid) = number(key(unsafe { kCGWindowOwnerPID })).filter(|p| *p > 0) {
                owners.entry(pid).or_insert_with(|| {
                    cf_string(key(unsafe { kCGWindowOwnerName })).unwrap_or_default()
                });
            }
        }
    }
    owners
        .into_iter()
        .filter_map(|(pid, name)| {
            let element = Cf::owned(unsafe { AXUIElementCreateApplication(pid) })?;
            Some(App { pid, name, element })
        })
        .collect()
}

struct RefEntry {
    id: String,
    target: Cf,
    deadline: Instant,
}

#[derive(Default)]
struct Worker {
    refs: VecDeque<RefEntry>,
}

impl Worker {
    fn remember(&mut self, target: &Cf) -> String {
        let id = format!("mac-{}", uuid::Uuid::new_v4());
        if self.refs.len() >= 4096 {
            self.refs.pop_front();
        }
        self.refs.push_back(RefEntry {
            id: id.clone(),
            target: Cf::retain(target.0).expect("owned AX element"),
            deadline: Instant::now() + TTL,
        });
        id
    }

    fn resolve(&self, id: &str) -> Result<Cf, String> {
        self.refs
            .iter()
            .find(|r| r.id == id && r.deadline > Instant::now())
            .and_then(|r| Cf::retain(r.target.0))
            .ok_or_else(|| "Tham chiếu phần tử đã hết hạn. Hãy tải lại cây giao diện.".into())
    }

    fn list(&mut self, only_with_windows: bool) -> Vec<AppInfo> {
        let front = Cf::owned(unsafe { AXUIElementCreateSystemWide() })
            .and_then(|system| attr(&system, "AXFocusedApplication").ok());
        let mut front_pid = 0;
        if let Some(front) = front {
            unsafe { AXUIElementGetPid(front.0, &mut front_pid) };
        }
        let mut apps = Vec::new();
        for App { pid, name, element } in desktop_apps() {
            let windows = children(&element, "AXWindows", 40).1;
            if only_with_windows && windows.is_empty() {
                continue;
            }
            let focused = (pid == front_pid)
                .then(|| attr(&element, "AXFocusedWindow").ok())
                .flatten();
            let windows = windows
                .iter()
                .map(|window| WindowInfo {
                    r#ref: self.remember(window),
                    title: title(window),
                    focused: focused
                        .as_ref()
                        .is_some_and(|f| unsafe { CFEqual(f.0, window.0) != 0 }),
                })
                .collect();
            apps.push(AppInfo {
                r#ref: self.remember(&element),
                name,
                pid: pid as u32,
                windows,
            });
        }
        apps.sort_by_key(|a| a.name.to_lowercase());
        apps
    }

    fn roots(&self, app: Option<&str>, window: Option<&str>) -> Result<Vec<Cf>, String> {
        if let Some(id) = window.filter(|id| id.starts_with("mac-")) {
            let window = self.resolve(id)?;
            if let Some(id) = app {
                let mut pid = 0;
                accepted(unsafe { AXUIElementGetPid(window.0, &mut pid) })?;
                let valid = if id.starts_with("mac-") {
                    let target = self.resolve(id)?;
                    let mut owner = 0;
                    accepted(unsafe { AXUIElementGetPid(target.0, &mut owner) })?;
                    pid == owner
                } else {
                    desktop_apps()
                        .iter()
                        .any(|a| a.pid == pid && a.name.eq_ignore_ascii_case(id))
                };
                if !valid {
                    return Err("Cửa sổ không thuộc ứng dụng đã chọn.".into());
                }
            }
            return Ok(vec![window]);
        }
        let apps: Vec<Cf> = match app {
            Some(id) if id.starts_with("mac-") => vec![self.resolve(id)?],
            Some(name) => desktop_apps()
                .into_iter()
                .filter(|a| a.name.eq_ignore_ascii_case(name))
                .map(|a| a.element)
                .collect(),
            None => desktop_apps().into_iter().map(|a| a.element).collect(),
        };
        // Electron/Chromium (ví dụ Zalo) chỉ dựng cây nội dung web khi có công nghệ hỗ trợ yêu cầu.
        for app in &apps {
            enable_web_accessibility(app);
        }
        if let Some(name) = window {
            let windows: Vec<_> = apps
                .iter()
                .flat_map(|app| children(app, "AXWindows", 40).1)
                .filter(|window| title(window).eq_ignore_ascii_case(name))
                .collect();
            if windows.is_empty() {
                return Err("Không tìm được cửa sổ macOS đã chọn.".into());
            }
            return Ok(windows);
        }
        if app.is_some() && apps.is_empty() {
            return Err("Không tìm được ứng dụng macOS đã chọn.".into());
        }
        Ok(apps)
    }

    fn node(
        &mut self,
        element: &Cf,
        depth: usize,
        parent_ref: Option<String>,
        child_count: usize,
    ) -> Result<NodeInfo, String> {
        let role = string_attr(element, "AXRole").ok_or("Phần tử không còn khả dụng.")?;
        let protected = is_text(&role) && secure(element);
        let name = title(element);
        let description = string_attr(element, "AXDescription").unwrap_or_default();
        let mut states = Vec::new();
        for (key, label) in [("AXEnabled", "enabled"), ("AXFocused", "focused")] {
            if bool_attr(element, key) == Some(true) {
                states.push(label.into());
            }
        }
        if is_text(&role) && !protected && settable(element) {
            states.push("editable".into());
        }
        let native = actions(element);
        let mut usable = Vec::new();
        if native.iter().any(|a| a == "AXPress") {
            usable.push("press".into());
            if matches!(role.as_str(), "AXCheckBox" | "AXRadioButton") {
                usable.push("toggle".into());
            }
        }
        for (ax, action) in [("AXIncrement", "increment"), ("AXDecrement", "decrement")] {
            if native.iter().any(|a| a == ax) {
                usable.push(action.into());
            }
        }
        let text = (is_text(&role) && !protected)
            .then(|| string_attr(element, "AXValue"))
            .flatten()
            .map(|s| s.chars().take(240).collect());
        Ok(NodeInfo {
            r#ref: self.remember(element),
            role: if protected {
                "password text"
            } else {
                role_name(&role)
            }
            .into(),
            name: if protected { String::new() } else { name },
            description: if protected {
                String::new()
            } else {
                description
            },
            states,
            actions: usable,
            text,
            value: None,
            bounds: None,
            depth,
            parent_ref,
            child_count,
        })
    }

    fn walk(
        &mut self,
        roots: Vec<Cf>,
        max_depth: usize,
        max_nodes: usize,
        max_results: usize,
        keep: impl Fn(&NodeInfo) -> bool,
    ) -> TreeResult {
        let mut queue: VecDeque<_> = roots.into_iter().map(|root| (root, 0, None)).collect();
        let start = Instant::now();
        let mut result = TreeResult {
            truncated: false,
            nodes: Vec::new(),
        };
        let mut visited = 0;
        while let Some((element, depth, parent)) = queue.pop_front() {
            if visited >= max_nodes
                || result.nodes.len() >= max_results
                || start.elapsed().as_secs() >= 8
            {
                result.truncated = true;
                break;
            }
            visited += 1;
            let room = max_nodes.saturating_sub(visited + queue.len());
            let limit = if depth == max_depth { 0 } else { room };
            let (count, mut next) = children(&element, "AXChildren", limit);
            if depth == 0
                && count == 0
                && string_attr(&element, "AXRole").as_deref() == Some("AXApplication")
            {
                next = children(&element, "AXWindows", limit).1;
            }
            result.truncated |= count > next.len() && depth < max_depth;
            let Ok(node) = self.node(&element, depth, parent.clone(), count) else {
                continue;
            };
            let parent = if keep(&node) {
                let id = node.r#ref.clone();
                result.nodes.push(node);
                Some(id)
            } else {
                parent
            };
            queue.extend(
                next.into_iter()
                    .map(|child| (child, depth + 1, parent.clone())),
            );
        }
        result
    }

    fn act(&mut self, req: ActRequest) -> Result<ActResult, String> {
        let element = self.resolve(&req.r#ref)?;
        let action = match req.action.as_str() {
            "press" | "click" | "activate" => "AXPress",
            "toggle"
                if matches!(
                    string_attr(&element, "AXRole").as_deref(),
                    Some("AXCheckBox" | "AXRadioButton")
                ) =>
            {
                "AXPress"
            }
            "increment" => "AXIncrement",
            "decrement" => "AXDecrement",
            _ => return Err("Thao tác này không khả dụng trong điều khiển trợ năng macOS.".into()),
        };
        if !actions(&element).iter().any(|a| a == action) {
            return Err("Ứng dụng không cung cấp thao tác này cho phần tử.".into());
        }
        let action = Cf::string(action);
        accepted(unsafe { AXUIElementPerformAction(element.0, action.string_ref()) })?;
        let after = self.node(&element, 0, None, 0).ok().map(|mut node| {
            node.r#ref = req.r#ref;
            node
        });
        Ok(ActResult {
            performed: true,
            after,
        })
    }

    fn text(&self, req: TextRequest) -> Result<TextResult, String> {
        let element = self.resolve(&req.r#ref)?;
        let role = string_attr(&element, "AXRole").ok_or("Phần tử không còn khả dụng.")?;
        if !is_text(&role) || secure(&element) {
            return Err("Chỉ hỗ trợ văn bản trên phần tử thường. Ô bảo mật được bảo vệ.".into());
        }
        let mut result = TextResult {
            performed: true,
            text: None,
            truncated: false,
            next_position: None,
        };
        let read = || {
            string_attr(&element, "AXValue").ok_or("Không đọc được văn bản hoặc nội dung quá dài.")
        };
        if req.op == TextOp::Get {
            let text = read()?;
            let pos = position(req.position, text.chars().count(), 0)?;
            let page: String = text.chars().skip(pos).take(PAGE).collect();
            let next = pos + page.chars().count();
            result.truncated = next < text.chars().count();
            result.next_position = result.truncated.then_some(next as i32);
            result.text = Some(page);
            return Ok(result);
        }
        if !settable(&element) {
            return Err("Ứng dụng không cho sửa ô này qua trợ năng.".into());
        }
        let new = if req.op == TextOp::Clear {
            String::new()
        } else {
            let input = req.text.ok_or("Thiếu văn bản cần ghi.")?;
            if input.len() > MAX_TEXT {
                return Err("Văn bản quá dài.".into());
            }
            if req.op == TextOp::Set {
                input
            } else {
                let mut text = read()?;
                let len = text.chars().count();
                let pos = position(
                    if req.op == TextOp::Append {
                        None
                    } else {
                        req.position
                    },
                    len,
                    len,
                )?;
                let byte = text.char_indices().nth(pos).map_or(text.len(), |(i, _)| i);
                text.insert_str(byte, &input);
                text
            }
        };
        if new.len() > MAX_TEXT {
            return Err("Văn bản quá dài.".into());
        }
        let key = Cf::string("AXValue");
        let value = Cf::string(&new);
        accepted(unsafe { AXUIElementSetAttributeValue(element.0, key.string_ref(), value.0) })?;
        Ok(result)
    }
}

fn position(pos: Option<i32>, len: usize, default: usize) -> Result<usize, String> {
    let index = pos.map_or(Some(default), |p| usize::try_from(p).ok());
    index
        .filter(|&p| p <= len)
        .ok_or_else(|| "Vị trí ngoài phạm vi văn bản.".into())
}

type Job = Box<dyn FnOnce(&mut Worker) + Send>;
static WORKER: OnceLock<mpsc::Sender<Job>> = OnceLock::new();

async fn perform<T: Send + 'static>(
    work: impl FnOnce(&mut Worker) -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    if !crate::screen::mac_input::accessibility_granted() {
        return Err(crate::screen::mac_input::ACCESSIBILITY_MSG.into());
    }
    let queue = WORKER.get_or_init(|| {
        let (sender, mut receiver) = mpsc::channel::<Job>(8);
        std::thread::spawn(move || {
            if let Some(system) = Cf::owned(unsafe { AXUIElementCreateSystemWide() }) {
                // On the system-wide element this sets the per-process AX message timeout.
                unsafe { AXUIElementSetMessagingTimeout(system.0, 0.25) };
            }
            let mut worker = Worker::default();
            while let Some(job) = receiver.blocking_recv() {
                let now = Instant::now();
                worker.refs.retain(|entry| entry.deadline > now);
                job(&mut worker);
            }
        });
        sender
    });
    let (reply, result) = oneshot::channel();
    queue
        .try_send(Box::new(move |worker| {
            if !reply.is_closed() {
                let _ = reply.send(work(worker));
            }
        }))
        .map_err(|_| "Trợ năng macOS đang bận. Hãy thử lại.")?;
    result
        .await
        .map_err(|_| "Không đọc được kết quả trợ năng macOS.")?
}

pub mod accessibility {
    use super::*;

    pub async fn a11y_enabled() -> Result<bool, String> {
        Ok(crate::screen::mac_input::accessibility_granted())
    }

    pub async fn enable_a11y() -> Result<bool, String> {
        if !crate::screen::mac_input::accessibility_granted() {
            crate::screen::mac_input::open_accessibility_settings();
        }
        a11y_enabled().await
    }

    pub async fn list_apps_filtered(only_with_windows: bool) -> Result<Vec<AppInfo>, String> {
        perform(move |worker| Ok(worker.list(only_with_windows))).await
    }

    pub async fn tree(req: TreeRequest) -> Result<TreeResult, String> {
        perform(move |worker| {
            let roots = if let Some(id) = req.r#ref {
                vec![worker.resolve(&id)?]
            } else {
                worker.roots(req.app.as_deref(), req.window.as_deref())?
            };
            Ok(
                worker.walk(roots, req.max_depth, req.max_nodes, req.max_nodes, |node| {
                    !req.interactive_only
                        || node.depth == 0
                        || !node.actions.is_empty()
                        || node.states.iter().any(|s| s == "editable")
                }),
            )
        })
        .await
    }

    pub async fn find(req: FindRequest) -> Result<Vec<NodeInfo>, String> {
        let query = [&req.role, &req.name, &req.name_contains, &req.text];
        if !query
            .into_iter()
            .any(|v| v.as_ref().is_some_and(|s| !s.trim().is_empty()))
        {
            return Err("Cần ít nhất một điều kiện tìm phần tử.".into());
        }
        perform(move |worker| {
            let roots = worker.roots(req.app.as_deref(), req.window.as_deref())?;
            let matches = |node: &NodeInfo| {
                req.role
                    .as_ref()
                    .is_none_or(|role| node.role.eq_ignore_ascii_case(role))
                    && req
                        .name
                        .as_ref()
                        .is_none_or(|name| node.name.to_lowercase() == name.to_lowercase())
                    && req
                        .name_contains
                        .as_ref()
                        .is_none_or(|s| node.name.to_lowercase().contains(&s.to_lowercase()))
                    && req.text.as_ref().is_none_or(|s| {
                        node.text
                            .as_ref()
                            .is_some_and(|v| v.to_lowercase().contains(&s.to_lowercase()))
                    })
            };
            Ok(worker.walk(roots, 8, 600, req.limit, matches).nodes)
        })
        .await
    }

    pub async fn act(req: ActRequest) -> Result<ActResult, String> {
        perform(move |worker| worker.act(req)).await
    }

    /// Thử bấm bằng AX tại điểm toàn cục. `Ok(false)` nghĩa là không có nút AX ở đó.
    pub async fn press_at(x: f64, y: f64) -> Result<bool, String> {
        perform(move |_worker| Ok(press_at_point(x, y))).await
    }

    pub async fn text(req: TextRequest) -> Result<TextResult, String> {
        perform(move |worker| worker.text(req)).await
    }
}
