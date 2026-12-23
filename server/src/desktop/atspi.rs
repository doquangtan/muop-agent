//! AT-SPI trên Linux. Mỗi thao tác dùng một kết nối có thời hạn, không lưu
//! cache thuộc tính giữa các lần đọc (đặc biệt khi đọc lại sau hành động).

use super::types::*;
use serde::Serialize;

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TreeResult {
    pub truncated: bool,
    pub nodes: Vec<NodeInfo>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ActResult {
    pub performed: bool,
    pub after: Option<NodeInfo>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TextResult {
    pub performed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    pub truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_position: Option<i32>,
}

pub async fn list_apps() -> Result<Vec<AppInfo>, String> {
    list_apps_filtered(false).await
}

#[cfg(not(target_os = "linux"))]
mod backend {
    use super::*;
    const UNSUPPORTED: &str = "AT-SPI chỉ khả dụng trên Linux";
    pub async fn list_apps_filtered(_: bool) -> Result<Vec<AppInfo>, String> {
        Err(UNSUPPORTED.into())
    }
    pub async fn tree(_: TreeRequest) -> Result<TreeResult, String> {
        Err(UNSUPPORTED.into())
    }
    pub async fn find(_: FindRequest) -> Result<Vec<NodeInfo>, String> {
        Err(UNSUPPORTED.into())
    }
    pub async fn act(_: ActRequest) -> Result<ActResult, String> {
        Err(UNSUPPORTED.into())
    }
    pub async fn text(_: TextRequest) -> Result<TextResult, String> {
        Err(UNSUPPORTED.into())
    }
    pub async fn a11y_enabled() -> Result<bool, String> {
        Err(UNSUPPORTED.into())
    }
    pub async fn enable_a11y() -> Result<bool, String> {
        Err(UNSUPPORTED.into())
    }
}

#[allow(unused_imports)]
pub use backend::*;

#[cfg(target_os = "linux")]
mod backend {
    use super::super::refs;
    use super::*;
    use ::atspi::{
        proxy::{
            accessible::AccessibleProxy,
            action::ActionProxy,
            bus::{BusProxy, StatusProxy},
            component::ComponentProxy,
            editable_text::EditableTextProxy,
            selection::SelectionProxy,
            text::TextProxy,
            value::ValueProxy,
        },
        CoordType, Interface, InterfaceSet, ObjectRefOwned, Role, State, StateSet,
    };
    use futures_util::{stream, StreamExt};
    use std::{
        collections::{HashMap, HashSet, VecDeque},
        future::Future,
        time::Duration,
    };
    use tokio::time::timeout;
    use zbus::{
        connection::Builder,
        proxy::{CacheProperties, Defaults},
        Connection, Proxy,
    };

    const STALE: &str = "Phần tử không còn tồn tại, hãy desk_find lại";
    const BUS_TIMEOUT: &str = "D-Bus không phản hồi trong 3 giây";
    const CALL_LIMIT: Duration = Duration::from_secs(3);
    const PAGE: i32 = 20_000;
    const PREVIEW: i32 = 200;
    const REGISTRY: &str = "org.a11y.atspi.Registry";
    const ROOT: &str = "/org/a11y/atspi/accessible/root";

    async fn operation<T>(work: impl Future<Output = Result<T, String>>) -> Result<T, String> {
        timeout(Duration::from_secs(10), work)
            .await
            .map_err(|_| "Thao tác AT-SPI quá 10 giây, hãy thu hẹp phạm vi".to_owned())?
    }

    // Không đưa chi tiết lỗi từ ứng dụng vào log hay phản hồi vì có thể chứa dữ liệu nhập.
    fn bus_error(error: zbus::Error) -> String {
        use zbus::{fdo::Error as Fdo, Error};
        match error {
            Error::InputOutput(e) if e.kind() == std::io::ErrorKind::TimedOut => BUS_TIMEOUT,
            Error::MethodError(name, _, _) => match name.as_str().rsplit('.').next() {
                Some(
                    "UnknownObject" | "UnknownMethod" | "ServiceUnknown" | "NameHasNoOwner"
                    | "InvalidObject" | "ObjectNotFound",
                ) => STALE,
                Some("Timeout" | "NoReply") => BUS_TIMEOUT,
                _ => "Ứng dụng từ chối yêu cầu AT-SPI",
            },
            Error::FDO(e) => match *e {
                Fdo::ZBus(e) => return bus_error(e),
                Fdo::UnknownObject(_) | Fdo::NameHasNoOwner(_) | Fdo::ServiceUnknown(_) => STALE,
                Fdo::Timeout(_) | Fdo::NoReply(_) => BUS_TIMEOUT,
                _ => "Không truy cập được thuộc tính AT-SPI",
            },
            _ => "Không thể giao tiếp với D-Bus trợ năng",
        }
        .into()
    }

    // method_timeout áp dụng cho mọi lời gọi, kể cả Properties.Get/Set và PID.
    // Bắt tay mở kết nối cần thời hạn riêng.
    async fn connect(builder: zbus::Result<Builder<'_>>) -> Result<Connection, String> {
        timeout(
            CALL_LIMIT,
            builder
                .map_err(bus_error)?
                .method_timeout(CALL_LIMIT)
                .build(),
        )
        .await
        .map_err(|_| BUS_TIMEOUT)?
        .map_err(bus_error)
    }

    async fn status(enable: bool) -> Result<bool, String> {
        let session = connect(Builder::session()).await?;
        let proxy = StatusProxy::builder(&session)
            .cache_properties(CacheProperties::No)
            .build()
            .await
            .map_err(bus_error)?;
        if enable {
            proxy.set_is_enabled(true).await.map_err(bus_error)?;
        }
        proxy.is_enabled().await.map_err(bus_error)
    }

    pub async fn a11y_enabled() -> Result<bool, String> {
        operation(status(false)).await
    }

    pub async fn enable_a11y() -> Result<bool, String> {
        operation(status(true)).await
    }

    async fn accessibility_bus() -> Result<Connection, String> {
        let session = connect(Builder::session()).await?;
        let bus = BusProxy::new(&session).await.map_err(bus_error)?;
        let address = bus.get_address().await.map_err(bus_error)?;
        connect(Builder::address(address.as_str())).await
    }

    fn reference(obj: &ObjectRefOwned) -> Result<String, String> {
        Ok(refs::encode(
            obj.name_as_str().ok_or(STALE)?,
            obj.path_as_str(),
        )?)
    }

    type Accessible = AccessibleProxy<'static>;

    async fn accessible(conn: &Connection, id: &str) -> Result<Accessible, String> {
        let (bus, path) = refs::decode(id)?;
        AccessibleProxy::builder(conn)
            .destination(bus)
            .map_err(bus_error)?
            .path(path)
            .map_err(bus_error)?
            .cache_properties(CacheProperties::No)
            .build()
            .await
            .map_err(bus_error)
    }

    async fn interface<T: Defaults + From<Proxy<'static>>>(a: &Accessible) -> Result<T, String> {
        let p = a.inner();
        zbus::proxy::Builder::<T>::new(p.connection())
            .destination(p.destination().clone())
            .map_err(bus_error)?
            .path(p.path().clone())
            .map_err(bus_error)?
            .cache_properties(CacheProperties::No)
            .build()
            .await
            .map_err(bus_error)
    }

    async fn window(conn: &Connection, obj: ObjectRefOwned) -> Result<WindowInfo, String> {
        let id = reference(&obj)?;
        let a = accessible(conn, &id).await?;
        if !matches!(
            a.get_role().await.map_err(bus_error)?,
            Role::Frame | Role::Window
        ) {
            return Err("Không phải cửa sổ".into());
        }
        let (title, states) = tokio::join!(a.name(), a.get_state());
        Ok(WindowInfo {
            r#ref: id,
            title: title.map_err(bus_error)?,
            focused: states.is_ok_and(|s| s.intersects(State::Focused | State::Active)),
        })
    }

    async fn app_info(conn: &Connection, obj: ObjectRefOwned) -> Result<AppInfo, String> {
        let id = reference(&obj)?;
        let a = accessible(conn, &id).await?;
        let dbus = zbus::fdo::DBusProxy::new(conn).await.map_err(bus_error)?;
        let (name, children, pid) = tokio::join!(
            a.name(),
            a.get_children(),
            dbus.get_connection_unix_process_id(a.inner().destination().clone())
        );
        let windows = stream::iter(children.unwrap_or_default())
            .map(|obj| window(conn, obj))
            .buffered(8)
            .filter_map(|w| async { w.ok() })
            .collect()
            .await;
        Ok(AppInfo {
            r#ref: id,
            name: name.map_err(bus_error)?,
            pid: pid.unwrap_or_default(),
            windows,
        })
    }

    async fn apps(conn: &Connection, only_with_windows: bool) -> Result<Vec<AppInfo>, String> {
        let root = accessible(conn, &refs::encode(REGISTRY, ROOT)?).await?;
        let children = root.get_children().await.map_err(bus_error)?;
        // Một ứng dụng có thể vừa thoát hoặc bị treo trong lúc liệt kê.
        Ok(stream::iter(children)
            .map(|obj| app_info(conn, obj))
            .buffered(8)
            .filter_map(|app| async move {
                app.ok()
                    .filter(|a| !only_with_windows || !a.windows.is_empty())
            })
            .collect()
            .await)
    }

    pub async fn list_apps_filtered(only_with_windows: bool) -> Result<Vec<AppInfo>, String> {
        operation(async { apps(&accessibility_bus().await?, only_with_windows).await }).await
    }

    fn equal(s: &str, query: &str) -> bool {
        s.to_lowercase() == query.to_lowercase()
    }

    async fn roots(
        conn: &Connection,
        app: Option<&str>,
        window: Option<&str>,
    ) -> Result<Vec<String>, String> {
        if app.is_none() && window.is_none() {
            return Ok(vec![refs::encode(REGISTRY, ROOT)?]);
        }
        let mut ids = Vec::new();
        for a in apps(conn, window.is_some()).await? {
            if app.is_some_and(|name| a.r#ref != name && !equal(&a.name, name)) {
                continue;
            }
            if let Some(title) = window {
                ids.extend(
                    a.windows
                        .into_iter()
                        .filter(|w| w.r#ref == title || equal(&w.title, title))
                        .map(|w| w.r#ref),
                );
            } else {
                ids.push(a.r#ref);
            }
        }
        if ids.is_empty() {
            return Err("Không tìm thấy ứng dụng hoặc cửa sổ phù hợp".into());
        }
        Ok(ids)
    }

    fn interactive(role: &str, interfaces: InterfaceSet) -> bool {
        [
            Interface::Action,
            Interface::EditableText,
            Interface::Value,
            Interface::Selection,
        ]
        .iter()
        .any(|i| interfaces.contains(*i))
            || matches!(
                role,
                "button"
                    | "push button"
                    | "push button menu"
                    | "toggle button"
                    | "menu item"
                    | "check menu item"
                    | "radio menu item"
                    | "menu"
                    | "check box"
                    | "radio button"
                    | "entry"
                    | "password text"
                    | "combo box"
                    | "spin button"
                    | "slider"
                    | "link"
                    | "page tab"
                    | "list item"
                    | "tree item"
                    | "scroll bar"
            )
    }

    fn short_states(states: StateSet) -> Vec<String> {
        use State::*;
        [
            Active,
            Focused,
            Focusable,
            Enabled,
            Editable,
            ReadOnly,
            Checked,
            Pressed,
            Expandable,
            Expanded,
            Collapsed,
            Selected,
            Showing,
            Visible,
            Busy,
            Required,
            Indeterminate,
        ]
        .into_iter()
        .filter(|s| states.contains(*s))
        .map(|s| s.to_static_str().into())
        .collect()
    }

    // State::Sensitive nghĩa là nhận tương tác. AT-SPI không có State::Password.
    // Các cầu nối web có thể đánh dấu trường bảo mật bằng thuộc tính thay vì role.
    fn password(role: Role, attrs: &HashMap<String, String>) -> bool {
        role == Role::PasswordText
            || attrs
                .iter()
                .any(|(k, v)| match k.to_ascii_lowercase().as_str() {
                    "type" | "input-type" | "text-input-type" | "html-input-type" | "role" => {
                        matches!(
                            v.to_ascii_lowercase().as_str(),
                            "password" | "password text"
                        )
                    }
                    "password" | "protected" | "is-password" | "obscured" | "password-text" => {
                        matches!(v.to_ascii_lowercase().as_str(), "1" | "true" | "yes")
                    }
                    _ => false,
                })
    }

    fn clipped(text: &str, chars: i32) -> String {
        text.chars().take(chars.max(0) as usize).collect()
    }

    struct Metadata {
        role: Role,
        states: StateSet,
        interfaces: InterfaceSet,
        protected: bool,
    }

    impl Metadata {
        async fn read(a: &Accessible) -> Result<Self, String> {
            // Bỏ qua Socket và các phần mở rộng chưa có trong enum của crate.
            let (role, states, names, attrs) = tokio::join!(
                a.get_role(),
                a.get_state(),
                a.inner().call::<_, _, Vec<String>>("GetInterfaces", &()),
                a.get_attributes()
            );
            let role = role.map_err(bus_error)?;
            let states = states.unwrap_or_else(|_| StateSet::empty());
            if role == Role::Invalid || states.intersects(State::Defunct | State::Stale) {
                return Err(STALE.into());
            }
            let interfaces: InterfaceSet = names
                .map_err(bus_error)?
                .iter()
                .filter_map(|s| {
                    let de = serde::de::value::StrDeserializer::<serde::de::value::Error>::new(s);
                    <Interface as serde::Deserialize>::deserialize(de).ok()
                })
                .collect();
            // Không đọc Text/Value khi không xác minh được thuộc tính bảo mật.
            let protected = attrs.as_ref().map_or(true, |attrs| password(role, attrs));
            Ok(Self {
                role,
                states,
                interfaces,
                protected,
            })
        }

        fn readable(&self, iface: Interface) -> bool {
            !self.protected && self.interfaces.contains(iface)
        }
    }

    async fn actions(a: &Accessible) -> Result<Vec<String>, String> {
        let action: ActionProxy = interface(a).await?;
        Ok(action
            .get_actions()
            .await
            .map_err(bus_error)?
            .into_iter()
            .map(|x| x.name)
            .collect())
    }

    async fn bounds(a: &Accessible) -> Option<Bounds> {
        let component: ComponentProxy = interface(a).await.ok()?;
        let (x, y, w, h) = component.get_extents(CoordType::Window).await.ok()?;
        (x != i32::MIN && y != i32::MIN && w >= 0 && h >= 0).then(|| Bounds {
            x,
            y,
            w,
            h,
            space: "window".into(),
        })
    }

    // Chỉ giữ phần đuôi có thể khớp với đầu trang sau, không ghép cả tài liệu.
    fn contains_chunk(tail: &mut String, chunk: &str, needle: &str) -> bool {
        tail.push_str(&chunk.to_lowercase());
        if tail.contains(needle) {
            return true;
        }
        let mut cut = tail.len().saturating_sub(needle.len());
        while !tail.is_char_boundary(cut) {
            cut += 1;
        }
        tail.drain(..cut);
        false
    }

    async fn content(a: &Accessible, meta: &Metadata, query: Option<&str>) -> Option<String> {
        if !meta.readable(Interface::Text) {
            return None;
        }
        let reader: TextProxy = interface(a).await.ok()?;
        let count = reader.character_count().await.ok()?.max(0);
        let Some(query) = query else {
            let end = count.min(PREVIEW);
            return Some(clipped(&reader.get_text(0, end).await.ok()?, end));
        };
        let needle = query.to_lowercase();
        let mut tail = String::new();
        let mut start: i32 = 0;
        let mut preview = String::new();
        while start < count {
            let end = count.min(start.saturating_add(PAGE));
            let chunk = clipped(&reader.get_text(start, end).await.ok()?, end - start);
            if chunk.is_empty() {
                break;
            }
            if start == 0 {
                preview = clipped(&chunk, PREVIEW);
            }
            if contains_chunk(&mut tail, &chunk, &needle) {
                return Some(preview);
            }
            start += chunk.chars().count() as i32;
        }
        None
    }

    async fn value(a: &Accessible, meta: &Metadata) -> Option<f64> {
        if !meta.readable(Interface::Value) {
            return None;
        }
        let reader: ValueProxy = interface(a).await.ok()?;
        reader.current_value().await.ok().filter(|v| v.is_finite())
    }

    fn matches_find(req: &FindRequest, role: &str, name: &str, states: StateSet) -> bool {
        (states.is_empty() || states.contains(State::Showing))
            && req
                .role
                .as_ref()
                .is_none_or(|r| equal(role, r) || (role == "button" && equal(r, "push button")))
            && req.name.as_ref().is_none_or(|n| equal(name, n))
            && req
                .name_contains
                .as_ref()
                .is_none_or(|s| name.to_lowercase().contains(&s.to_lowercase()))
    }

    struct Visit {
        id: String,
        parent: Option<String>,
        depth: usize,
    }

    struct Read {
        node: Option<NodeInfo>,
        children: Vec<String>,
        count: usize,
    }

    enum Query<'a> {
        Tree { interactive_only: bool },
        Find(&'a FindRequest),
        After { was_protected: bool },
    }

    async fn read_node(
        conn: &Connection,
        visit: Visit,
        descend: bool,
        query: Query<'_>,
    ) -> Result<Read, String> {
        let a = accessible(conn, &visit.id).await?;
        let (meta, name, count) = tokio::join!(Metadata::read(&a), a.name(), a.child_count());
        let mut meta = meta?;
        // Sau thao tác, ô mật khẩu có thể chuyển sang role văn bản thường.
        meta.protected |= matches!(
            query,
            Query::After {
                was_protected: true
            }
        );
        let role = meta.role.name();
        let name = name.map_err(bus_error)?;
        let children: Vec<_> = if descend && !matches!(count, Ok(0)) {
            a.get_children()
                .await
                .map_err(bus_error)?
                .iter()
                .filter_map(|c| reference(c).ok())
                .collect()
        } else {
            Vec::new()
        };
        let count = count.unwrap_or_default().max(0) as usize;
        let mut read = Read {
            node: None,
            count: count.max(children.len()),
            children,
        };
        let query = match query {
            Query::Tree {
                interactive_only: true,
            } if !interactive(role, meta.interfaces) => return Ok(read),
            Query::Find(req) => {
                if !matches_find(req, role, &name, meta.states) {
                    return Ok(read);
                }
                req.text.as_deref()
            }
            _ => None,
        };
        let text = content(&a, &meta, query).await;
        if query.is_some() && text.is_none() {
            return Ok(read);
        }
        let (description, actions, bounds, value) = tokio::join!(
            a.description(),
            async {
                if meta.interfaces.contains(Interface::Action) {
                    actions(&a).await.unwrap_or_default()
                } else {
                    Vec::new()
                }
            },
            async {
                if meta.interfaces.contains(Interface::Component) {
                    bounds(&a).await
                } else {
                    None
                }
            },
            value(&a, &meta)
        );
        read.node = Some(NodeInfo {
            r#ref: visit.id,
            role: role.into(),
            name,
            description: description.unwrap_or_default(),
            states: short_states(meta.states),
            actions,
            text,
            value,
            bounds,
            depth: visit.depth,
            parent_ref: visit.parent,
            child_count: read.count,
        });
        Ok(read)
    }

    // Tách duyệt BFS khỏi D-Bus. Giữ thứ tự giữa anh em dù đọc đồng thời.
    async fn walk<F, Fut>(
        roots: Vec<String>,
        depth: usize,
        limit: usize,
        read: F,
    ) -> Result<TreeResult, String>
    where
        F: Fn(Visit, bool) -> Fut,
        Fut: Future<Output = Result<Read, String>>,
    {
        let mut seen = HashSet::new();
        let mut pending: VecDeque<_> = roots
            .into_iter()
            .filter(|id| seen.insert(id.clone()))
            .map(|id| Visit {
                id,
                parent: None,
                depth: 0,
            })
            .collect();
        let mut result = TreeResult {
            nodes: Vec::new(),
            truncated: false,
        };
        while !pending.is_empty() {
            let batch = pending.drain(..pending.len().min(8).min(limit - result.nodes.len()));
            let jobs = batch.map(|visit| {
                let id = visit.id.clone();
                let level = visit.depth;
                let future = read(visit, level < depth);
                async move { (id, level, future.await) }
            });
            for (id, level, item) in futures_util::future::join_all(jobs).await {
                let item = match item {
                    Ok(item) => item,
                    Err(e) if level == 0 => return Err(e),
                    Err(_) => {
                        result.truncated = true;
                        continue;
                    }
                };
                if let Some(node) = item.node {
                    result.nodes.push(node);
                }
                result.truncated |= item.count > item.children.len();
                if level < depth {
                    for child in item.children {
                        if seen.insert(child.clone()) {
                            pending.push_back(Visit {
                                id: child,
                                parent: Some(id.clone()),
                                depth: level + 1,
                            });
                        }
                    }
                }
            }
            if result.nodes.len() == limit {
                result.truncated |= !pending.is_empty();
                break;
            }
        }
        Ok(result)
    }

    pub async fn tree(req: TreeRequest) -> Result<TreeResult, String> {
        operation(async {
            let conn = accessibility_bus().await?;
            let ids = match req.r#ref {
                Some(id) => vec![id],
                None => roots(&conn, req.app.as_deref(), req.window.as_deref()).await?,
            };
            walk(
                ids,
                req.max_depth.min(8),
                req.max_nodes.clamp(1, 600),
                |v, d| {
                    read_node(
                        &conn,
                        v,
                        d,
                        Query::Tree {
                            interactive_only: req.interactive_only,
                        },
                    )
                },
            )
            .await
        })
        .await
    }

    pub async fn find(req: FindRequest) -> Result<Vec<NodeInfo>, String> {
        operation(async {
            let conn = accessibility_bus().await?;
            let ids = roots(&conn, req.app.as_deref(), req.window.as_deref()).await?;
            Ok(walk(ids, usize::MAX, req.limit.clamp(1, 100), |v, d| {
                read_node(&conn, v, d, Query::Find(&req))
            })
            .await?
            .nodes)
        })
        .await
    }

    fn action_index(names: &[String], action: &str, role: Role, states: StateSet) -> Option<usize> {
        let first = |options: &[&str]| {
            names
                .iter()
                .position(|name| options.iter().any(|s| name.eq_ignore_ascii_case(s)))
        };
        let exact = || names.iter().position(|name| name == action);
        match action {
            "press" | "click" => first(&["press", "click", "activate"]),
            "toggle" => first(&["toggle"]).or_else(|| {
                (matches!(
                    role,
                    Role::CheckBox | Role::ToggleButton | Role::CheckMenuItem
                ) || states.intersects(State::Checkable | State::Checked))
                .then(|| first(&["press", "click", "activate"]))
                .flatten()
            }),
            "expand" | "collapse" => first(&[action]).or_else(|| {
                (states.contains(State::Expandable)
                    && states.contains(State::Expanded) != (action == "expand"))
                    .then(|| first(&["expand or collapse", "expand/collapse", "toggle"]))
                    .flatten()
            }),
            _ => exact(),
        }
    }

    fn unavailable(names: &[String], interfaces: InterfaceSet) -> String {
        let mut valid: Vec<_> = names.iter().map(String::as_str).collect();
        for (iface, name) in [
            (Interface::Component, "focus"),
            (Interface::Selection, "select"),
            (Interface::Value, "setValue"),
        ] {
            if interfaces.contains(iface) && !valid.contains(&name) {
                valid.push(name);
            }
        }
        if valid.is_empty() {
            valid.push("không có");
        }
        format!(
            "Phần tử không hỗ trợ thao tác này. Hành động hợp lệ: {}",
            valid.join(", ")
        )
    }

    async fn select_child(
        conn: &Connection,
        a: &Accessible,
        req: &ActRequest,
        meta: &Metadata,
        names: &[String],
    ) -> Result<bool, String> {
        let (container, index) = if let Some(choice) = req.value.as_ref() {
            if !meta.interfaces.contains(Interface::Selection) {
                return Err(unavailable(names, meta.interfaces));
            }
            let index = if let Some(name) = choice.as_str() {
                let mut index = None;
                for (i, obj) in a
                    .get_children()
                    .await
                    .map_err(bus_error)?
                    .iter()
                    .enumerate()
                {
                    let child = accessible(conn, &reference(obj)?).await?;
                    if child.name().await.is_ok_and(|s| equal(&s, name)) {
                        index = i32::try_from(i).ok();
                        break;
                    }
                }
                index.ok_or("Không tìm thấy mục cần chọn")?
            } else {
                choice
                    .as_u64()
                    .and_then(|i| i32::try_from(i).ok())
                    .ok_or("Cần chỉ số hoặc tên mục cần chọn")?
            };
            if index >= a.child_count().await.map_err(bus_error)? {
                return Err("Chỉ số mục nằm ngoài phạm vi".into());
            }
            (a.clone(), index)
        } else {
            let (parent, index) =
                tokio::try_join!(a.parent(), a.get_index_in_parent()).map_err(bus_error)?;
            if parent.is_null() || index < 0 {
                return Err(unavailable(names, meta.interfaces));
            }
            let parent = accessible(conn, &reference(&parent)?).await?;
            if !Metadata::read(&parent)
                .await?
                .interfaces
                .contains(Interface::Selection)
            {
                return Err(unavailable(names, meta.interfaces));
            }
            (parent, index)
        };
        let selection: SelectionProxy = interface(&container).await?;
        selection.select_child(index).await.map_err(bus_error)
    }

    async fn set_value(a: &Accessible, req: &ActRequest) -> Result<bool, String> {
        let new = req
            .value
            .as_ref()
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite())
            .ok_or("setValue cần một giá trị số hữu hạn")?;
        let proxy: ValueProxy = interface(a).await?;
        let (min, max) =
            tokio::try_join!(proxy.minimum_value(), proxy.maximum_value()).map_err(bus_error)?;
        if !(min..=max).contains(&new) {
            return Err("Giá trị nằm ngoài khoảng cho phép".into());
        }
        proxy.set_current_value(new).await.map_err(bus_error)?;
        Ok(true)
    }

    pub async fn act(req: ActRequest) -> Result<ActResult, String> {
        operation(async {
            let conn = accessibility_bus().await?;
            let a = accessible(&conn, &req.r#ref).await?;
            let meta = Metadata::read(&a).await?;
            let ifaces = meta.interfaces;
            let performed = match req.action.as_str() {
                "focus" if ifaces.contains(Interface::Component) => {
                    let component: ComponentProxy = interface(&a).await?;
                    component.grab_focus().await.map_err(bus_error)?
                }
                "setValue" if ifaces.contains(Interface::Value) => set_value(&a, &req).await?,
                action => {
                    let names = if ifaces.contains(Interface::Action) {
                        actions(&a).await?
                    } else {
                        vec![]
                    };
                    if action == "select"
                        && (req.value.is_some() || !names.iter().any(|s| s == "select"))
                    {
                        select_child(&conn, &a, &req, &meta, &names).await?
                    } else {
                        let index = action_index(&names, action, meta.role, meta.states)
                            .ok_or_else(|| unavailable(&names, ifaces))?;
                        let proxy: ActionProxy = interface(&a).await?;
                        proxy.do_action(index as i32).await.map_err(bus_error)?
                    }
                }
            };
            if !performed {
                return Err("Ứng dụng không thực hiện được hành động".into());
            }
            // Hành động thành công có thể đóng cửa sổ và hủy luôn nút.
            let visit = Visit {
                id: req.r#ref,
                parent: None,
                depth: 0,
            };
            let after = read_node(
                &conn,
                visit,
                false,
                Query::After {
                    was_protected: meta.protected,
                },
            )
            .await
            .ok()
            .and_then(|r| r.node);
            Ok(ActResult { performed, after })
        })
        .await
    }

    fn check_text(meta: &Metadata, op: TextOp) -> Result<(), String> {
        match op {
            TextOp::Get if meta.protected => Err("Không được đọc nội dung trường mật khẩu".into()),
            TextOp::Get if !meta.interfaces.contains(Interface::Text) => Err("Phần tử không hỗ trợ đọc văn bản".into()),
            TextOp::Get => Ok(()),
            _ if !meta.interfaces.contains(Interface::EditableText) => Err(
                "Phần tử không hỗ trợ EditableText. Hãy dùng desk_act focus rồi screen_type bằng bàn phím".into()),
            _ => Ok(()),
        }
    }

    fn page(raw: &str, start: i32, count: i32) -> TextResult {
        let text = clipped(raw, PAGE.min(count.saturating_sub(start)));
        let end = start.saturating_add(text.chars().count() as i32);
        let next_position = (end > start && end < count).then_some(end);
        TextResult {
            performed: true,
            text: Some(text),
            truncated: end < count,
            next_position,
        }
    }

    pub async fn text(req: TextRequest) -> Result<TextResult, String> {
        operation(async {
            let conn = accessibility_bus().await?;
            let a = accessible(&conn, &req.r#ref).await?;
            let meta = Metadata::read(&a).await?;
            check_text(&meta, req.op)?;
            if req.op == TextOp::Get {
                let reader: TextProxy = interface(&a).await?;
                let count = reader.character_count().await.map_err(bus_error)?;
                let start = req.position.unwrap_or(0);
                if !(0..=count).contains(&start) {
                    return Err("Vị trí đọc ngoài phạm vi văn bản".into());
                }
                let end = count.min(start.saturating_add(PAGE));
                let raw = reader.get_text(start, end).await.map_err(bus_error)?;
                return Ok(page(&raw, start, count));
            }
            let editor: EditableTextProxy = interface(&a).await?;
            let input = if req.op == TextOp::Clear {
                ""
            } else {
                req.text.as_deref().ok_or("Thiếu văn bản cần ghi")?
            };
            if meta.protected {
                tracing::warn!("Yêu cầu ghi vào trường mật khẩu qua AT-SPI");
            }
            let performed = if matches!(req.op, TextOp::Set | TextOp::Clear) {
                editor.set_text_contents(input).await.map_err(bus_error)?
            } else {
                let reader: TextProxy = interface(&a).await?;
                let count = reader.character_count().await.map_err(bus_error)?;
                let pos = if req.op == TextOp::Append {
                    count
                } else {
                    req.position.unwrap_or(count)
                };
                if !(0..=count).contains(&pos) {
                    return Err("Vị trí chèn ngoài phạm vi văn bản".into());
                }
                // InsertText dùng vị trí theo ký tự và chiều dài theo byte UTF-8.
                let bytes = i32::try_from(input.len()).map_err(|_| "Văn bản quá dài")?;
                editor
                    .insert_text(pos, input, bytes)
                    .await
                    .map_err(bus_error)?
            };
            if !performed {
                return Err("Ứng dụng không cho phép ghi văn bản".into());
            }
            Ok(TextResult {
                performed,
                text: None,
                truncated: false,
                next_position: None,
            })
        })
        .await
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn interactive_roles_and_interfaces() {
            for role in ["button", "menu item", "entry", "check box"] {
                assert!(interactive(role, InterfaceSet::empty()));
            }
            for iface in [
                Interface::Action,
                Interface::Selection,
                Interface::EditableText,
                Interface::Value,
            ] {
                assert!(interactive("custom", iface.into()));
            }
            assert!(!interactive("label", Interface::Text.into()));
        }

        #[test]
        fn compact_states_and_visibility() {
            let states =
                StateSet::new(State::Focused | State::Checked | State::Horizontal | State::Enabled);
            assert_eq!(short_states(states), ["focused", "enabled", "checked"]);
            let query = FindRequest {
                role: Some("BUTTON".into()),
                name_contains: Some("LƯU".into()),
                ..Default::default()
            };
            assert!(!matches_find(&query, "button", "Lưu tệp", states));
            assert!(matches_find(&query, "button", "Lưu tệp", StateSet::empty()));
            assert!(matches_find(
                &query,
                "button",
                "Lưu tệp",
                StateSet::new(State::Showing)
            ));
            assert!(!matches_find(&query, "entry", "Lưu tệp", StateSet::empty()));
        }

        #[test]
        fn search_across_unicode_pages() {
            let mut tail = String::new();
            assert!(!contains_chunk(&mut tail, &"🍉".repeat(20_000), "đã lưu"));
            assert!(tail.len() <= "đã lưu".len());
            assert!(!contains_chunk(&mut tail, "ĐÃ L", "đã lưu"));
            assert!(contains_chunk(&mut tail, "ƯU TỆP", "đã lưu"));
        }

        #[test]
        fn unicode_preview_and_paging() {
            let s = "ế🍉".repeat(10_001);
            assert_eq!(clipped(&s, PREVIEW), "ế🍉".repeat(100));
            let result = page(&s, 3, 20_005);
            assert_eq!(result.text.unwrap().chars().count(), 20_000);
            assert_eq!(result.next_position, Some(20_003));
            assert!(result.truncated);
            let last = page("ế🍉", 20_003, 20_005);
            assert!(!last.truncated);
            assert_eq!(last.next_position, None);
        }

        #[test]
        fn password_blocks_preview_value_and_get_but_allows_set() {
            for (role, attrs) in [
                (Role::PasswordText, HashMap::new()),
                (
                    Role::Entry,
                    HashMap::from([("text-input-type".into(), "Password".into())]),
                ),
                (
                    Role::Text,
                    HashMap::from([("protected".into(), "true".into())]),
                ),
            ] {
                let meta = Metadata {
                    role,
                    states: StateSet::new(State::Sensitive),
                    interfaces: InterfaceSet::all(),
                    protected: password(role, &attrs),
                };
                assert!(!meta.readable(Interface::Text));
                assert!(!meta.readable(Interface::Value));
                assert!(check_text(&meta, TextOp::Get).is_err());
                assert!(check_text(&meta, TextOp::Set).is_ok());
            }
            assert!(!password(Role::Entry, &HashMap::new()));
        }

        #[test]
        fn actions_follow_advertised_order_and_report_choices() {
            let names = ["activate", "click", "toggle", "Custom"].map(String::from);
            let states = StateSet::empty();
            assert_eq!(
                action_index(&names[..2], "toggle", Role::CheckBox, states),
                Some(0)
            );
            assert_eq!(action_index(&names, "press", Role::Button, states), Some(0));
            assert_eq!(
                action_index(&names, "toggle", Role::Button, states),
                Some(2)
            );
            assert_eq!(
                action_index(&names, "Custom", Role::Button, states),
                Some(3)
            );
            assert_eq!(action_index(&names, "custom", Role::Button, states), None);
            assert!(unavailable(&names, Interface::Value.into())
                .contains("activate, click, toggle, Custom, setValue"));
        }

        async fn fake(visit: Visit, descend: bool) -> Result<Read, String> {
            let children = match visit.id.as_str() {
                "root" => vec!["a".into(), "b".into()],
                "a" => vec!["c".into()],
                _ => vec![],
            };
            let count = children.len();
            let node = NodeInfo {
                name: visit.id.clone(),
                r#ref: visit.id,
                role: "label".into(),
                description: String::new(),
                states: vec![],
                actions: vec![],
                text: None,
                value: None,
                bounds: None,
                depth: visit.depth,
                parent_ref: visit.parent,
                child_count: count,
            };
            Ok(Read {
                node: Some(node),
                count,
                children: if descend { children } else { vec![] },
            })
        }

        #[tokio::test]
        async fn breadth_first_limits_and_parents() {
            for (depth, limit, n, truncated) in [
                (0, 5, 1, true),
                (1, 5, 3, true),
                (3, 2, 2, true),
                (2, 4, 4, false),
            ] {
                let result = walk(vec!["root".into()], depth, limit, fake).await.unwrap();
                assert_eq!(result.truncated, truncated);
                assert_eq!(
                    result
                        .nodes
                        .iter()
                        .map(|n| n.name.as_str())
                        .collect::<Vec<_>>(),
                    ["root", "a", "b", "c"][..n]
                );
                if n == 4 {
                    assert_eq!(result.nodes[3].depth, 2);
                    assert_eq!(result.nodes[3].parent_ref.as_deref(), Some("a"));
                }
            }
        }

        #[test]
        fn handlers_can_run_on_tokio_workers() {
            fn send<T: Send>(_: T) {}
            send(list_apps());
            send(tree(TreeRequest::default()));
            send(find(FindRequest::default()));
            send(act(ActRequest {
                r#ref: String::new(),
                action: "focus".into(),
                value: None,
            }));
            send(text(TextRequest {
                r#ref: String::new(),
                op: TextOp::Get,
                text: None,
                position: None,
            }));
        }

        #[tokio::test]
        #[ignore = "cần phiên desktop Linux có ứng dụng cung cấp AT-SPI"]
        async fn live_session() -> Result<(), String> {
            a11y_enabled().await?;
            let apps = list_apps().await?;
            let app = apps
                .iter()
                .find(|a| !a.windows.is_empty())
                .or_else(|| apps.first())
                .ok_or("Không có ứng dụng trong registry AT-SPI")?;
            let result = tree(TreeRequest {
                r#ref: Some(app.r#ref.clone()),
                max_depth: 2,
                max_nodes: 20,
                ..Default::default()
            })
            .await?;
            assert_eq!(result.nodes.first().map(|n| &n.r#ref), Some(&app.r#ref));
            if !app.windows.is_empty() {
                assert!(result.nodes.len() > 1);
            }
            let found = find(FindRequest {
                app: Some(app.r#ref.clone()),
                limit: 1,
                ..Default::default()
            })
            .await?;
            assert!(found.len() <= 1);
            let stale = refs::encode(":999999.999999", "/org/a11y/atspi/accessible/1")?;
            let err = tree(TreeRequest {
                r#ref: Some(stale),
                ..Default::default()
            })
            .await
            .unwrap_err();
            assert_eq!(err, STALE);
            Ok(())
        }
    }
}
