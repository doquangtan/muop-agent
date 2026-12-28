//! Chỉ lưu vị trí dòng có ảnh trong chỉ mục, không chép base64 vào SQLite hay snapshot.
use super::{load_state, read_line_at, resolve_path, str_field};
use crate::chat::attachments::{
    agy_attachment_url, is_image_path, pct_encode, ATTACHMENT_URL_PREFIX, MAX_IMAGE_BYTES,
};
use crate::models::AgentStep;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{collections::HashMap, fs::File, path::Path};

#[derive(Default, Clone, Serialize, Deserialize, Debug)]
pub(super) struct Index {
    lines: HashMap<String, Line>,
    // Codex ghi bản ảnh gửi cho model ngay trước sự kiện UserMessage.
    user_input: Option<Line>,
    // ImageView của exec có id riêng, khác call_id của kết quả.
    exec: Option<String>,
    views: HashMap<String, Vec<String>>,
}

#[derive(Clone, Serialize, Deserialize, Debug)]
struct Line {
    offset: u64,
    len: usize,
    // Giữ thứ tự khi một tin có cả đường dẫn tệp lẫn dữ liệu nhúng.
    images: Vec<Image>,
}

#[derive(Clone, Serialize, Deserialize, Debug)]
enum Image {
    Embedded(usize),
    Local(String),
}

pub(super) fn local_path(value: &str, cwd: &str) -> Option<String> {
    let path = if value.starts_with("file:") {
        reqwest::Url::parse(value)
            .ok()?
            .to_file_path()
            .ok()?
            .to_str()?
            .to_owned()
    } else if value.contains("://") || value.starts_with("data:") {
        return None;
    } else {
        resolve_path(value, cwd)
    };
    let file = Path::new(&path);
    (file.is_absolute() && is_image_path(file)).then_some(path)
}

pub(super) fn user_blocks(p: &Value) -> impl Iterator<Item = &Value> {
    let blocks = match str_field(p, "type") {
        Some("user_message") => p["images"].as_array(),
        Some("item_completed") if p["item"]["type"] == "UserMessage" => {
            p["item"]["content"].as_array()
        }
        _ => None,
    };
    blocks
        .into_iter()
        .flatten()
        .filter(|b| {
            b.is_string()
                || matches!(
                    str_field(b, "type"),
                    Some("image" | "input_image" | "local_image" | "localImage")
                )
        })
        .chain(p["local_images"].as_array().into_iter().flatten())
}

pub(super) fn source(b: &Value) -> Option<&str> {
    b.as_str()
        .or_else(|| str_field(b, "path"))
        .or_else(|| str_field(b, "image_url"))
        .or_else(|| str_field(b, "url"))
}

fn image_sources(v: &Value) -> impl Iterator<Item = &str> {
    let p = &v["payload"];
    let blocks = match (str_field(v, "type"), str_field(p, "type")) {
        (Some("response_item"), Some("message")) if p["role"] == "user" => p["content"].as_array(),
        (Some("response_item"), Some(t)) if t.ends_with("_output") => p["output"]
            .as_array()
            .or_else(|| p["output"]["content"].as_array()),
        _ => None,
    };
    blocks
        .into_iter()
        .flatten()
        .filter(|b| {
            matches!(
                str_field(b, "type"),
                Some("image" | "input_image" | "output_image")
            )
        })
        .chain(user_blocks(p))
        .filter_map(source)
}

impl Index {
    pub(super) fn nested_view(&self, v: &Value) -> bool {
        self.exec.is_some() && v["payload"]["item"]["type"] == "ImageView"
    }

    pub(super) fn record(&mut self, v: &Value, offset: u64, len: usize, step: usize, cwd: &str) {
        let p = &v["payload"];
        let pending = self.user_input.take();
        let line = || {
            let images: Vec<_> = image_sources(v)
                .enumerate()
                .filter_map(|(i, raw)| {
                    if raw.starts_with("data:image/") {
                        Some(Image::Embedded(i))
                    } else {
                        local_path(raw, cwd).map(|path| Image::Local(agy_attachment_url(&path)))
                    }
                })
                .collect();
            (!images.is_empty()).then_some(Line {
                offset,
                len,
                images,
            })
        };
        match (str_field(v, "type"), str_field(p, "type")) {
            (Some("response_item"), Some("message")) if p["role"] == "user" => {
                self.user_input = line();
            }
            (Some("event_msg"), Some("user_message" | "item_completed"))
                if p["type"] == "user_message" || p["item"]["type"] == "UserMessage" =>
            {
                let count = user_blocks(p).count();
                if let Some(img) = pending
                    .filter(|img| img.images.len() == count)
                    .or_else(line)
                {
                    self.lines.insert(format!("user-{step}"), img);
                }
            }
            (Some("response_item"), Some("custom_tool_call")) if p["name"] == "exec" => {
                self.exec = str_field(p, "call_id").map(str::to_owned);
            }
            (Some("event_msg"), Some("item_completed")) if p["item"]["type"] == "ImageView" => {
                if let (Some(id), Some(path)) = (
                    &self.exec,
                    str_field(&p["item"], "path").and_then(|s| local_path(s, cwd)),
                ) {
                    self.views
                        .entry(id.clone())
                        .or_default()
                        .push(agy_attachment_url(&path));
                }
            }
            (Some("response_item"), Some(t)) if t.ends_with("_output") => {
                let Some(id) = str_field(p, "call_id") else {
                    return;
                };
                if self.exec.as_deref() == Some(id) {
                    self.exec = None;
                }
                if let Some(img) = line() {
                    self.views.remove(id);
                    self.lines.insert(format!("tool-{id}"), img);
                }
            }
            (Some("event_msg"), Some("task_complete" | "task_started" | "turn_aborted")) => {
                self.exec = None
            }
            _ => {}
        }
    }

    pub(super) fn attach(&self, step: &mut AgentStep, cid: &str) {
        let key = if step.step_type == "USER_INPUT" {
            format!("user-{}", step.step_index)
        } else if let Some(call) = step.tool_calls.first() {
            if let Some(urls) = self.views.get(&call.tool_use_id) {
                step.image_urls.clone_from(urls);
            }
            format!("tool-{}", call.tool_use_id)
        } else {
            return;
        };
        if let Some(line) = self.lines.get(&key) {
            let base = format!(
                "{ATTACHMENT_URL_PREFIX}?cid={}&codex={}",
                pct_encode(cid),
                pct_encode(&key)
            );
            step.image_urls = line
                .images
                .iter()
                .map(|image| match image {
                    Image::Embedded(i) => format!("{base}&i={i}"),
                    Image::Local(url) => url.clone(),
                })
                .collect();
        }
        step.image_count = step.image_count.max(step.image_urls.len());
    }
}

fn decode(v: &Value, index: usize) -> Option<(Vec<u8>, String)> {
    let uri = image_sources(v).nth(index)?.strip_prefix("data:image/")?;
    let (header, data) = uri.split_once(',')?;
    if !header.ends_with(";base64") || data.len() > MAX_IMAGE_BYTES.div_ceil(3) * 4 {
        return None;
    }
    let bytes = STANDARD.decode(data).ok()?;
    let mime = match image::guess_format(&bytes).ok()? {
        image::ImageFormat::Jpeg => "image/jpeg",
        image::ImageFormat::Png => "image/png",
        image::ImageFormat::WebP => "image/webp",
        _ => return None,
    };
    Some((bytes, mime.to_owned()))
}

fn read_image_from_key_and_path(
    db_key: &str,
    path: &Path,
    key: &str,
    index: usize,
) -> Option<(Vec<u8>, String)> {
    let st = load_state(db_key)?;
    let line = st.images.lines.get(key)?;
    if !line
        .images
        .iter()
        .any(|img| matches!(img, Image::Embedded(i) if *i == index))
    {
        return None;
    }
    let mut file = File::open(path).ok()?;
    let raw = read_line_at(&mut file, line.offset, line.len)?;
    decode(&serde_json::from_slice(&raw).ok()?, index)
}

/// Chỉ tra dòng ảnh đã được lập chỉ mục của session tại đúng gốc `root`.
#[allow(dead_code)]
pub fn read_image_in_root(
    root: &Path,
    account_id: Option<&str>,
    cid: &str,
    key: &str,
    index: usize,
) -> Option<(Vec<u8>, String)> {
    let path = super::path_of_in_root(root, cid)?;
    let (_, db_key) = super::resolve_key(root, cid, account_id);
    read_image_from_key_and_path(&db_key, &path, key, index)
}

/// Chỉ tra dòng ảnh đã được lập chỉ mục của session, không nhận vị trí byte từ client.
pub fn read_image(cid: &str, key: &str, index: usize) -> Option<(Vec<u8>, String)> {
    let (root, path) = super::resolve_root_of(cid)?;
    let db_key = root.index_key(cid);
    read_image_from_key_and_path(&db_key, &path, key, index)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scanner::codex_rollout::{index_reader, steps_for_rows, CodexState};
    use serde_json::json;

    #[test]
    fn indexed_user_and_tool_images_survive_resume_and_paging() {
        let png = "data:image/png;base64,iVBORw0KGgo=";
        let picture = json!({"type":"input_image","image_url":png});
        let user = json!({"type":"response_item","payload":{"type":"message","role":"user","content":[picture]}});
        let event = json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[
            {"type":"local_image","path":"/tmp/gone.jpg"},{"type":"mention","name":"test"}]}}});
        let call = json!({"type":"response_item","payload":{"type":"custom_tool_call","call_id":"c1","name":"exec","input":"view_image()"}});
        let view = json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"ImageView","path":"file:///tmp/screen%201.png"}}});
        let output = json!({"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c1","output":[
            {"type":"input_text","text":"ok"},picture,picture]}});
        let mut data = String::new();
        let mut st = CodexState {
            session_id: "s".into(),
            ..Default::default()
        };
        let mut rows = Vec::new();
        for record in [user, event, call, view, output] {
            let offset = data.len();
            data.push_str(&format!("{record}\n"));
            rows.extend(index_reader(
                &mut st,
                &data.as_bytes()[offset..],
                offset as u64,
            ));
            let state = serde_json::to_string(&st).unwrap();
            assert!(!state.contains("base64"));
            st = serde_json::from_str(&state).unwrap();
        }
        assert_eq!(rows.len(), 2);
        let read =
            |offset: u64, len: usize| Some(data.as_bytes()[offset as usize..][..len].to_vec());
        let user = steps_for_rows(&st, &rows[..1], read).remove(0);
        assert_eq!(user.image_count, 1);
        assert_eq!(
            user.image_urls,
            ["/api/chat/attachment?cid=s&codex=user-0&i=0"]
        );
        let tool = steps_for_rows(&st, &rows[1..], read).remove(0);
        assert_eq!(tool.image_count, 2);
        assert_eq!(
            tool.image_urls,
            [
                "/api/chat/attachment?cid=s&codex=tool-c1&i=0",
                "/api/chat/attachment?cid=s&codex=tool-c1&i=1"
            ]
        );
        let line = &st.images.lines["tool-c1"];
        let v = serde_json::from_slice(&read(line.offset, line.len).unwrap()).unwrap();
        assert_eq!(decode(&v, 1).unwrap().1, "image/png");
        assert!(decode(&v, 2).is_none());
    }

    #[test]
    fn local_images_and_view_paths_are_encoded_once() {
        let data = concat!(
            r#"{"type":"event_msg","payload":{"type":"user_message","message":"","local_images":["/tmp/a b.png"]}}"#,
            "\n",
            r#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"ImageView","path":"file:///tmp/a%20b.png"}}}"#,
            "\n",
            r#"{"type":"response_item","payload":{"type":"function_call","name":"view_image","arguments":{"path":"shots/2.jpg"}}}"#,
            "\n",
        );
        let mut st = CodexState {
            cwd: "/project".into(),
            ..Default::default()
        };
        let rows = index_reader(&mut st, data.as_bytes(), 0);
        let steps = steps_for_rows(&st, &rows, |offset, len| {
            Some(data.as_bytes()[offset as usize..][..len].to_vec())
        });
        assert_eq!(
            steps[0].image_urls,
            ["/api/chat/attachment?path=/tmp/a%20b.png"]
        );
        assert_eq!(
            steps[1].tool_calls[0].target_path.as_deref(),
            Some("/tmp/a b.png")
        );
        assert_eq!(
            steps[2].tool_calls[0].target_path.as_deref(),
            Some("/project/shots/2.jpg")
        );
        assert!(local_path("file:///tmp/file.txt", "/").is_none());
        assert!(local_path("https://example.org/a.jpg", "/").is_none());
    }
}
