//! Hợp đồng JSON cho các công cụ desktop.

use super::policy::PointerPolicy;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopStatus {
    pub ok: bool,
    pub supported: bool,
    pub session: String,
    pub a11y_enabled: bool,
    pub capabilities: Vec<String>,
    pub pointer_events_last_10_min: usize,
    pub pointer_policy: PointerPolicy,
    pub hints: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppInfo {
    pub r#ref: String,
    pub name: String,
    pub pid: u32,
    pub windows: Vec<WindowInfo>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowInfo {
    pub r#ref: String,
    pub title: String,
    pub focused: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Bounds {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub space: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NodeInfo {
    pub r#ref: String,
    pub role: String,
    pub name: String,
    pub description: String,
    pub states: Vec<String>,
    pub actions: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bounds: Option<Bounds>,
    pub depth: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_ref: Option<String>,
    pub child_count: usize,
}

/// Số nút tối đa một lần đọc cây/tìm kiếm. Đầu ra lớn hơn sẽ vượt giới hạn token của MCP,
/// khi đó model thường bỏ cây và chuyển sang chuột.
pub const TREE_MAX_NODES: usize = 150;
pub const TREE_DEFAULT_NODES: usize = 100;
/// Số ký tự tối đa của mỗi tên/mô tả/văn bản nút trong kết quả (phần thừa được cắt, có dấu …).
pub const TREE_MAX_TEXT_CHARS: usize = 400;

/// Cắt chuỗi theo số ký tự, không cắt giữa ký tự UTF-8.
pub fn shorten(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let mut out: String = text.chars().take(max_chars).collect();
    out.push('…');
    out
}

/// Cắt text của từng nút để kết quả không vượt giới hạn đầu ra.
pub fn shorten_nodes(nodes: &mut [NodeInfo]) {
    for node in nodes {
        node.name = shorten(&node.name, TREE_MAX_TEXT_CHARS);
        node.description = shorten(&node.description, TREE_MAX_TEXT_CHARS);
        if let Some(text) = node.text.as_mut() {
            *text = shorten(text, TREE_MAX_TEXT_CHARS);
        }
    }
}

/// Kẹp giới hạn ngay khi đọc JSON để mọi nơi nhận cùng một yêu cầu hợp lệ.
fn clamp<'de, const MIN: usize, const MAX: usize, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<usize, D::Error> {
    Ok(usize::deserialize(deserializer)?.clamp(MIN, MAX))
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct TreeRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub r#ref: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window: Option<String>,
    /// Độ sâu 0 chỉ trả về nút gốc.
    #[serde(deserialize_with = "clamp::<0, 8, _>")]
    pub max_depth: usize,
    #[serde(deserialize_with = "clamp::<1, { TREE_MAX_NODES }, _>")]
    pub max_nodes: usize,
    pub interactive_only: bool,
}

impl Default for TreeRequest {
    fn default() -> Self {
        Self {
            r#ref: None,
            app: None,
            window: None,
            max_depth: 4,
            max_nodes: TREE_DEFAULT_NODES,
            interactive_only: false,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct FindRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name_contains: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(deserialize_with = "clamp::<1, 100, _>")]
    pub limit: usize,
}

impl Default for FindRequest {
    fn default() -> Self {
        Self {
            app: None,
            window: None,
            role: None,
            name: None,
            name_contains: None,
            text: None,
            limit: 20,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActRequest {
    pub r#ref: String,
    pub action: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<Value>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TextOp {
    Get,
    Set,
    Insert,
    Append,
    Clear,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TextRequest {
    pub r#ref: String,
    pub op: TextOp,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub position: Option<i32>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{from_value, json, to_value};

    #[test]
    fn defaults_and_clamps_tree_and_find() {
        let tree: TreeRequest = from_value(json!({})).unwrap();
        assert_eq!((tree.max_depth, tree.max_nodes), (4, TREE_DEFAULT_NODES));
        assert!(!tree.interactive_only);
        let find: FindRequest = from_value(json!({})).unwrap();
        assert_eq!(find.limit, 20);

        for (n, expected) in [
            (0, (0, 1, 1)),
            (5, (5, 5, 5)),
            (9999, (8, TREE_MAX_NODES, 100)),
        ] {
            let tree: TreeRequest = from_value(json!({
                "ref":"gốc", "maxDepth":n, "maxNodes":n, "interactiveOnly":true
            }))
            .unwrap();
            let find: FindRequest = from_value(json!({"nameContains":"Lưu", "limit":n})).unwrap();
            assert_eq!((tree.max_depth, tree.max_nodes, find.limit), expected);
            assert!(tree.interactive_only);
            assert_eq!(tree.r#ref.as_deref(), Some("gốc"));
            assert_eq!(find.name_contains.as_deref(), Some("Lưu"));
        }
    }

    #[test]
    fn shorten_cuts_by_characters_not_bytes() {
        assert_eq!(shorten("abc", 5), "abc");
        assert_eq!(shorten("xin chào các bạn", 6), "xin ch…");
        // Không cắt giữa ký tự nhiều byte
        assert_eq!(shorten("ệệệệ", 2), "ệệ…");
    }

    #[test]
    fn status_and_nodes_round_trip_camel_case() {
        let status = json!({
            "ok":true, "supported":true, "session":"wayland", "a11yEnabled":true,
            "capabilities":["tree"], "pointerEventsLast10Min":4, "pointerPolicy":"deny", "hints":[]
        });
        assert_eq!(
            to_value(from_value::<DesktopStatus>(status.clone()).unwrap()).unwrap(),
            status
        );
        let node = json!({
            "ref":"n", "role":"button", "name":"Lưu", "description":"",
            "states":[], "actions":["click"], "depth":1, "parentRef":"p", "childCount":0,
            "bounds":{"x":-5, "y":4, "w":45, "h":30, "space":"screen"}
        });
        assert_eq!(
            to_value(from_value::<NodeInfo>(node.clone()).unwrap()).unwrap(),
            node
        );
    }

    #[test]
    fn text_requires_ref_and_known_op() {
        for op in ["get", "set", "insert", "append", "clear"] {
            let input = json!({"ref":"n", "op":op});
            assert_eq!(
                to_value(from_value::<TextRequest>(input.clone()).unwrap()).unwrap(),
                input
            );
        }
        assert!(from_value::<TextRequest>(json!({"ref":"n","op":"other"})).is_err());
        assert!(from_value::<TextRequest>(json!({"op":"get"})).is_err());
    }
}
