//! Chỉ đọc tài liệu cấu hình do người dùng chọn. Tách bản trên đĩa khỏi bản
//! trả về UI để không vô tình gửi khóa thật trong raw, config hoặc sự kiện.
use crate::infra::paths::home_dir;
use serde::{
    de::{MapAccess, Visitor},
    Deserialize, Serialize,
};
use serde_json::{value::RawValue, Value};
use std::{
    collections::HashSet,
    env, fmt, fs,
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

const MASK: &str = "••••";

pub fn path() -> Result<PathBuf, String> {
    let var = |key| {
        env::var_os(key)
            .filter(|p| !p.is_empty())
            .map(PathBuf::from)
    };
    let path = var("OPENCODE_CONFIG").unwrap_or_else(|| {
        let dir = var("XDG_CONFIG_HOME")
            .unwrap_or_else(|| home_dir().join(".config"))
            .join("opencode");
        let json = dir.join("opencode.json");
        let jsonc = dir.join("opencode.jsonc");
        if !json.exists() && jsonc.is_file() {
            jsonc
        } else {
            json
        }
    });
    if path.file_name().is_none_or(|n| n == "service.json")
        || path
            .canonicalize()
            .ok()
            .and_then(|p| p.file_name().map(|n| n == "service.json"))
            .unwrap_or(false)
    {
        return Err("Đường dẫn cấu hình OpenCode không hợp lệ".into());
    }
    Ok(path)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Input<'a> {
    #[serde(borrow)]
    config: Option<&'a RawValue>,
    raw: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    path: PathBuf,
    exists: bool,
    raw: String,
    config: Box<RawValue>,
    providers: Vec<Provider>,
    model: Option<String>,
    small_model: Option<String>,
    pub warnings: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Provider {
    id: String,
    name: String,
    npm: Option<String>,
    base_url: Option<String>,
    has_api_key: bool,
    api_key_masked: Option<String>,
    models: Vec<Model>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Model {
    id: String,
    name: String,
    context_limit: Option<u64>,
    output_limit: Option<u64>,
}

fn providers(config: &Value) -> Result<Vec<Provider>, String> {
    let mut result = Vec::new();
    for field in ["provider", "providers"] {
        let Some(map) = config.get(field) else {
            continue;
        };
        for (id, p) in map
            .as_object()
            .ok_or("Danh sách provider phải là một đối tượng")?
        {
            if !p.is_object() {
                return Err("Mỗi provider phải là một đối tượng".into());
            }
            let option = |key: &str| {
                [&p["options"], &p["settings"], p]
                    .into_iter()
                    .find_map(|v| v[key].as_str())
                    .map(str::to_owned)
            };
            let api_key_masked = option("apiKey").filter(|s| !s.is_empty());
            let mut models = Vec::new();
            if let Some(entries) = p.get("models") {
                for (mid, m) in entries
                    .as_object()
                    .ok_or("Trường models của provider phải là một đối tượng")?
                {
                    models.push(Model {
                        id: mid.clone(),
                        name: m["name"].as_str().unwrap_or(mid).into(),
                        context_limit: m["limit"]["context"].as_u64(),
                        output_limit: m["limit"]["output"].as_u64(),
                    });
                }
            }
            result.push(Provider {
                id: id.clone(),
                name: p["name"].as_str().unwrap_or(id).into(),
                npm: p["npm"]
                    .as_str()
                    .or_else(|| p["package"].as_str())
                    .map(str::to_owned),
                base_url: option("baseURL").or_else(|| option("baseUrl")),
                has_api_key: api_key_masked.is_some(),
                api_key_masked,
                models,
            });
        }
    }
    Ok(result)
}

fn masked(key: &str) -> String {
    let len = key.chars().count();
    if len == 0 {
        return String::new();
    }
    if len <= 4 {
        return MASK.into();
    }
    format!("{MASK}{}", key.chars().skip(len - 4).collect::<String>())
}

fn invalid(e: serde_json::Error) -> String {
    format!("JSON không hợp lệ ở dòng {}, cột {}", e.line(), e.column())
}

// Thay chú thích và dấu phẩy cuối của JSONC bằng khoảng trắng để giữ nguyên
// vị trí byte. Chuỗi chứa URL, dấu ngoặc, escape... không bị thay đổi.
fn clean(text: &str, jsonc: bool) -> Result<String, String> {
    if !jsonc {
        return Ok(text.into());
    }
    jsonc_text(text, false)
}

fn jsonc_text(text: &str, for_ui: bool) -> Result<String, String> {
    let mut bytes = text.as_bytes().to_vec();
    // Chú thích có thể còn chứa dòng apiKey người dùng đã vô hiệu hóa.
    let hide = |comment: &str| !for_ui || comment.to_ascii_lowercase().contains("apikey");
    let mut i = 0;
    let mut comma = None;
    while i < bytes.len() {
        match bytes[i] {
            b'"' => {
                comma = None;
                i += 1;
                while i < bytes.len() && bytes[i] != b'"' {
                    i += if bytes[i] == b'\\' { 2 } else { 1 };
                }
            }
            b'/' if bytes.get(i + 1) == Some(&b'/') => {
                let start = i;
                while i < bytes.len() && !matches!(bytes[i], b'\r' | b'\n') {
                    i += 1;
                }
                if hide(&text[start..i]) {
                    bytes[start..i].fill(b' ');
                }
                continue;
            }
            b'/' if bytes.get(i + 1) == Some(&b'*') => {
                let end = text[i + 2..]
                    .find("*/")
                    .ok_or("Chú thích JSONC chưa đóng")?
                    + i
                    + 4;
                if hide(&text[i..end]) {
                    bytes[i..end].fill(b' ');
                }
                i = end;
                continue;
            }
            b',' if !for_ui => comma = Some(i),
            b'}' | b']' => {
                if let Some(pos) = comma.take() {
                    if matches!(
                        bytes[..pos].iter().rev().find(|b| !b.is_ascii_whitespace()),
                        Some(b'{' | b'[')
                    ) {
                        return Err("Dấu phẩy JSONC không hợp lệ".into());
                    }
                    bytes[pos] = b' ';
                }
            }
            c if c.is_ascii_whitespace() => {}
            _ => comma = None,
        }
        i += 1;
    }
    String::from_utf8(bytes).map_err(|_| "JSONC không hợp lệ".into())
}

// Mượn từng giá trị từ văn bản gốc để sửa đúng chỗ, không để Value sắp xếp
// lại khóa. Từ chối khóa trùng để không có hai cách hiểu cùng một apiKey.
struct Fields;
impl<'de> Visitor<'de> for Fields {
    type Value = Vec<(String, &'de RawValue)>;
    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("đối tượng JSON")
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut seen = HashSet::new();
        let mut entries = Vec::new();
        while let Some((key, val)) = map.next_entry::<String, &RawValue>()? {
            if !seen.insert(key.clone()) {
                return Err(serde::de::Error::custom("Khóa trùng"));
            }
            entries.push((key, val));
        }
        Ok(entries)
    }
}

fn fields(text: &str) -> Result<Vec<(String, &RawValue)>, String> {
    serde::Deserializer::deserialize_map(&mut serde_json::Deserializer::from_str(text), Fields)
        .map_err(invalid)
}

// In lại JSON nhiều dòng (thụt 2 khoảng trắng) mà vẫn giữ nguyên thứ tự khóa.
fn pretty(text: &str, depth: usize) -> Result<String, String> {
    let pad = "  ".repeat(depth + 1);
    let end = "  ".repeat(depth);
    match text.trim_start().as_bytes().first() {
        Some(b'{') => {
            let items = fields(text)?;
            if items.is_empty() {
                return Ok("{}".into());
            }
            let mut out = Vec::new();
            for (key, value) in items {
                out.push(format!(
                    "{pad}{}: {}",
                    Value::String(key),
                    pretty(value.get(), depth + 1)?
                ));
            }
            Ok(format!("{{\n{}\n{end}}}", out.join(",\n")))
        }
        Some(b'[') => {
            let items: Vec<&RawValue> = serde_json::from_str(text).map_err(invalid)?;
            if items.is_empty() {
                return Ok("[]".into());
            }
            let mut out = Vec::new();
            for item in items {
                out.push(format!("{pad}{}", pretty(item.get(), depth + 1)?));
            }
            Ok(format!("[\n{}\n{end}]", out.join(",\n")))
        }
        _ => Ok(text.trim().into()),
    }
}

// config là bản cập nhật theo trường. Giữ thứ tự và các trường không gửi
// lên. raw là tài liệu đầy đủ, cho phép xóa trường.
fn merge(old: &str, incoming: &str) -> Result<String, String> {
    if !old.trim_start().starts_with('{') || !incoming.starts_with('{') {
        return Ok(incoming.into());
    }
    let incoming = fields(incoming)?;
    let mut patch: std::collections::HashMap<_, _> = incoming
        .iter()
        .map(|(key, value)| (key.as_str(), *value))
        .collect();
    let mut parts = Vec::new();
    for (key, value) in fields(old)? {
        let next = if let Some(new) = patch.remove(key.as_str()) {
            merge(value.get(), new.get())?
        } else {
            value.get().into()
        };
        parts.push(format!("{}:{}", Value::String(key), next));
    }
    for (key, value) in &incoming {
        if patch.contains_key(key.as_str()) {
            parts.push(format!("{}:{}", Value::String(key.clone()), value.get()));
        }
    }
    Ok(format!("{{{}}}", parts.join(",")))
}

/// None che khóa cho UI. Some khôi phục giá trị cũ theo đúng đường dẫn.
fn secrets(
    text: &str,
    old: Option<&Value>,
    edits: &mut Vec<(usize, usize, String)>,
    base: usize,
) -> Result<(), String> {
    match text.trim_start().as_bytes().first() {
        Some(b'{') => {
            for (key, val) in fields(text)? {
                let previous = old.map(|v| &v[&key]);
                if !key.eq_ignore_ascii_case("apiKey") {
                    secrets(val.get(), previous, edits, base)?;
                    continue;
                }
                let value: Value = serde_json::from_str(val.get()).map_err(invalid)?;
                if value.is_null() {
                    continue;
                }
                let key = value.as_str().ok_or("apiKey phải là chuỗi")?;
                let replacement = match previous {
                    None => masked(key),
                    Some(v) if key.starts_with(MASK) => {
                        v.as_str().ok_or("Không có apiKey cũ để giữ lại")?.into()
                    }
                    Some(_) => continue,
                };
                let start = val.get().as_ptr() as usize - base;
                edits.push((
                    start,
                    start + val.get().len(),
                    Value::String(replacement).to_string(),
                ));
            }
        }
        Some(b'[') => {
            let items: Vec<&RawValue> = serde_json::from_str(text).map_err(invalid)?;
            for (i, item) in items.into_iter().enumerate() {
                secrets(item.get(), old.map(|v| &v[i]), edits, base)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn rewrite(raw: &str, jsonc: bool, old: Option<&Value>) -> Result<String, String> {
    let text = clean(raw, jsonc)?;
    let value: Value = serde_json::from_str(&text).map_err(invalid)?;
    if !value.is_object() {
        return Err("Cấu hình OpenCode phải là một đối tượng".into());
    }
    let mut edits = Vec::new();
    secrets(&text, old, &mut edits, text.as_ptr() as usize)?;
    let mut result = if jsonc && old.is_none() {
        jsonc_text(raw, true)?
    } else {
        raw.to_owned()
    };
    for (start, end, replacement) in edits.into_iter().rev() {
        result.replace_range(start..end, &replacement);
    }
    Ok(result)
}

fn is_jsonc(path: &Path) -> bool {
    path.extension().is_some_and(|ext| ext == "jsonc")
}

fn view(path: &Path, raw: Option<&str>) -> Result<View, String> {
    let jsonc = is_jsonc(path);
    let safe = rewrite(raw.unwrap_or("{}"), jsonc, None)?;
    let text = clean(&safe, jsonc)?;
    let config: Value = serde_json::from_str(&text).map_err(invalid)?;
    let providers = providers(&config)?;
    let model = config.get("model").and_then(|m| {
        m.as_str().map(str::to_owned).or_else(|| {
            Some(format!(
                "{}/{}",
                m["providerID"].as_str()?,
                m["model"].as_str()?
            ))
        })
    });
    let small_model = config["small_model"]
        .as_str()
        .or_else(|| config["smallModel"].as_str())
        .map(str::to_owned);
    let mut warnings = vec![];
    if config.get("model").is_some() {
        match model.as_deref().and_then(|id| id.split_once('/')) {
            Some((pid, mid)) if !pid.is_empty() && !mid.is_empty() => {
                if !providers.iter().any(|p| p.id == pid) {
                    warnings.push("Provider của model chưa có trong cấu hình".into());
                }
            }
            _ => warnings.push("Model cần có dạng provider/model".into()),
        }
    }
    Ok(View {
        path: path.into(),
        exists: raw.is_some(),
        raw: if raw.is_some() { safe } else { String::new() },
        config: RawValue::from_string(text).map_err(invalid)?,
        providers,
        model,
        small_model,
        warnings,
    })
}

fn load(path: &Path) -> Result<Option<String>, String> {
    match fs::read_to_string(path) {
        Ok(s) => Ok(Some(s)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err("Không đọc được cấu hình OpenCode".into()),
    }
}

/// Tên hiển thị và `baseURL` của provider tùy biến trong cấu hình hiện tại. None nếu provider không khai
/// báo `baseURL` (provider có sẵn của OpenCode) hoặc cấu hình không đọc được.
pub fn provider_endpoint(id: &str) -> Option<(String, String)> {
    let view = read().ok()?;
    let p = view.providers.iter().find(|p| p.id == id)?;
    let url = p.base_url.as_deref()?.trim();
    (!url.is_empty()).then(|| (p.name.clone(), url.to_owned()))
}

pub fn read() -> Result<View, String> {
    let path = path()?;
    view(&path, load(&path)?.as_deref())
}

fn atomic_write(path: &Path, text: &str) -> io::Result<()> {
    let temp = path.with_file_name(format!(".opencode-{}.tmp", uuid::Uuid::new_v4()));
    let mut file = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&temp)?;
    let result = file
        .write_all(text.as_bytes())
        .and_then(|_| file.sync_all())
        .and_then(|_| fs::rename(&temp, path));
    if result.is_err() {
        let _ = fs::remove_file(temp);
    }
    result
}

pub fn update(path: &Path, body: &[u8], save: bool) -> Result<View, String> {
    let input: Input = serde_json::from_slice(body).map_err(invalid)?;
    let old_raw = load(path)?;
    let old_text = clean(old_raw.as_deref().unwrap_or("{}"), is_jsonc(path));
    let (proposed, old) = match (input.config, input.raw) {
        (Some(obj), None) => {
            let text = old_text?;
            let old = serde_json::from_str(&text).map_err(invalid)?;
            let merged = merge(&text, obj.get())?;
            // merge() ghi lại các khóa đã chạm thành một dòng; tệp gốc nhiều dòng thì giữ nhiều dòng.
            let merged = if !is_jsonc(path) && text.contains('\n') {
                format!("{}\n", pretty(&merged, 0)?)
            } else {
                merged
            };
            (merged, old)
        }
        // Cho phép sửa một tệp hỏng bằng tài liệu đầy đủ. Nếu không đọc
        // được khóa cũ, rewrite vẫn từ chối mọi khóa đã che.
        (None, Some(raw)) => (
            raw,
            old_text
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or(Value::Null),
        ),
        _ => return Err("Hãy gửi một trong hai trường config hoặc raw".into()),
    };
    let restored = rewrite(&proposed, is_jsonc(path), Some(&old))?;
    let mut result = view(path, Some(&restored))?;
    if save {
        let write = || -> io::Result<()> {
            if let Some(dir) = path.parent() {
                fs::create_dir_all(dir)?;
            }
            if let Some(previous) = old_raw {
                let mut backup = path.as_os_str().to_owned();
                backup.push(".bak");
                atomic_write(Path::new(&backup), &previous)?;
            }
            atomic_write(path, &restored)
        };
        write().map_err(|_| "Không sao lưu hoặc ghi được cấu hình OpenCode")?;
    } else {
        result.exists = old_raw.is_some();
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::os::unix::fs::PermissionsExt;

    const SAMPLE: &str = r#"{"z":12,"provider":{"p":{"npm":"custom","name":"Demo","options":{"baseURL":"https://example.test","apiKey":"test-secret-9876","other":7},"models":{"a/b":{"name":"A","limit":{"context":120,"output":40}}}}},"model":"p/a/b","small_model":"p/tiny","a":false}"#;

    fn temp_config(test: impl FnOnce(&Path)) {
        let dir = env::temp_dir().join(format!("opencode-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        test(&dir.join("opencode.json"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn normalized_and_masked_everywhere() {
        let doc = view(Path::new("opencode.json"), Some(SAMPLE)).unwrap();
        let data = serde_json::to_value(doc).unwrap();
        assert!(!data.to_string().contains("test-secret"));
        assert_eq!(
            data["config"]["provider"]["p"]["options"]["apiKey"],
            "••••9876"
        );
        assert_eq!(
            data["providers"][0],
            json!({"id":"p","npm":"custom","name":"Demo","baseUrl":"https://example.test","hasApiKey":true,"apiKeyMasked":"••••9876","models":[{"id":"a/b","name":"A","contextLimit":120,"outputLimit":40}]})
        );
        assert_eq!(data["smallModel"], "p/tiny");
        assert_eq!(data["warnings"], json!([]));
        assert_eq!(masked("abcd"), MASK);
        assert_eq!(masked("1234😀"), "••••234😀");
    }

    #[test]
    fn multiline_file_stays_multiline_after_patch() {
        temp_config(|path| {
            let before = "{\n  \"a\": 1,\n  \"provider\": {\n    \"p\": {\"models\": {}}\n  }\n}\n";
            fs::write(path, before).unwrap();
            let body = json!({"config":{"mcp":{"servers":{"x":{"type":"local"}}}}});
            update(path, &serde_json::to_vec(&body).unwrap(), true).unwrap();
            let after = fs::read_to_string(path).unwrap();
            assert!(
                after.starts_with("{\n  \"a\": 1,\n  \"provider\": {"),
                "{after}"
            );
            assert!(
                after.contains("\n  \"mcp\": {\n    \"servers\": {"),
                "{after}"
            );
            assert!(after.ends_with("}\n"));
            assert!(serde_json::from_str::<Value>(&after).is_ok());
        });
    }

    #[test]
    fn saves_in_order_with_backup_and_keeps_secrets() {
        temp_config(|path| {
            fs::write(path, SAMPLE).unwrap();
            let body = json!({"config":{"model":"other/a","provider":{"p":{"options":{"apiKey":"••••abcd"}}}}});
            let doc = update(path, &serde_json::to_vec(&body).unwrap(), true).unwrap();
            assert_eq!(doc.warnings.len(), 1);
            let backup = path.with_extension("json.bak");
            assert_eq!(fs::read_to_string(&backup).unwrap(), SAMPLE);
            assert_eq!(
                fs::read_to_string(path).unwrap(),
                SAMPLE.replace("p/a/b", "other/a")
            );
            for file in [path, &backup] {
                assert_eq!(
                    fs::metadata(file).unwrap().permissions().mode() & 0o777,
                    0o600
                );
            }
            let body = json!({"raw":doc.raw.replace("••••9876","new-secret")});
            let saved = update(path, &serde_json::to_vec(&body).unwrap(), true).unwrap();
            assert!(fs::read_to_string(path).unwrap().contains("new-secret"));
            assert!(!serde_json::to_string(&saved)
                .unwrap()
                .contains("new-secret"));
        });
    }

    #[test]
    fn jsonc_roundtrip_masks_escaped_and_nested_keys() {
        temp_config(|path| {
            let path = path.with_extension("jsonc");
            let raw = r#"{
                // comment
                "providers":{"p":{"settings":{"baseURL":"https://example.test","apiKey":"hidden-key1",},},},
                "arr":[{"api\u004bey":"hidden-key2"},], /* test */
            }"#;
            fs::write(&path, raw).unwrap();
            let doc = view(&path, Some(raw)).unwrap();
            assert!(!doc.raw.contains("hidden"));
            assert_eq!(doc.providers[0].api_key_masked.as_deref(), Some("••••key1"));
            let body = json!({"raw":doc.raw});
            update(&path, &serde_json::to_vec(&body).unwrap(), true).unwrap();
            assert_eq!(fs::read_to_string(&path).unwrap(), raw);
        });
    }

    #[test]
    fn raw_can_repair_invalid_file_but_never_invent_a_key() {
        temp_config(|path| {
            fs::write(path, "{").unwrap();
            let masked = json!({"raw":r#"{"apiKey":"••••1234"}"#});
            assert!(update(path, &serde_json::to_vec(&masked).unwrap(), true).is_err());
            assert_eq!(fs::read_to_string(path).unwrap(), "{");
            update(path, br#"{"raw":"{}"}"#, true).unwrap();
            assert_eq!(
                fs::read_to_string(path.with_extension("json.bak")).unwrap(),
                "{"
            );
            assert_eq!(fs::read_to_string(path).unwrap(), "{}");
        });
    }

    #[test]
    fn jsonc_masks_disabled_keys_and_rejects_stray_comma() {
        let path = Path::new("opencode.jsonc");
        let raw = r#"{
            // "apiKey":"disabled-secret"
            "url":"http://localhost", /* apiKey=disabled-secret */
        }"#;
        let doc = view(path, Some(raw)).unwrap();
        assert!(!doc.raw.contains("disabled-secret"));
        assert!(doc.raw.contains("http://localhost"));
        assert!(view(path, Some("{,}")).is_err());
    }

    #[test]
    fn validation_never_writes() {
        temp_config(|path| {
            assert!(!view(path, None).unwrap().exists);
            for body in [
                json!({"config":{"provider":{"p":{"models":[]}}}}),
                json!({"raw":"{"}),
                json!({"config":[]}),
                json!({"raw":"{\"apiKey\":\"a\",\"apiKey\":\"b\"}"}),
                json!({"config":{"apiKey":"••••"}}),
            ] {
                assert!(update(path, &serde_json::to_vec(&body).unwrap(), false).is_err());
            }
            let doc = update(path, br#"{"config":{"model":"bad"}}"#, false).unwrap();
            assert_eq!(doc.warnings.len(), 1);
            assert!(!path.exists());
            assert!(!path.with_extension("json.bak").exists());
        });
    }
}
