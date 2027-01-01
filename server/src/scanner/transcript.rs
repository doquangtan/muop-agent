use super::*;
use serde::Deserialize;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};

/// Đổi phiên bản khi cần dựng lại cả metadata, lịch sử đồng bộ và cache transcript con.
pub(super) const AGY_INDEX_VERSION: u32 = 5;

/// Chuỗi là JSON mảng hoặc đối tượng hợp lệ (tham số có cấu trúc đã được agy mã hóa thành chuỗi)
fn is_json_container(s: &str) -> bool {
    matches!(
        serde_json::from_str::<Value>(s.trim()),
        Ok(Value::Array(_)) | Ok(Value::Object(_))
    )
}

/// Chỉ đọc tiêu đề thời gian ở đầu kết quả. Bản agy cũ có thể lặp lại cùng một tiêu đề.
/// Không cắt các mốc thời gian của log được công cụ trả về trong phần thân.
pub(super) fn split_agy_result(content: &str) -> Option<(crate::models::AgyToolResult, &str)> {
    fn field<'a>(text: &'a str, label: &str) -> Option<(&'a str, &'a str)> {
        let line = text.strip_prefix(label)?;
        let (value, rest) = line.split_once('\n').unwrap_or((line, ""));
        Some((value.trim(), rest))
    }
    let (start, mut body) = field(content.trim_start(), "Created At:")?;
    DateTime::parse_from_rfc3339(start).ok()?;
    let mut meta = crate::models::AgyToolResult::default();
    loop {
        if let Some((end, rest)) = field(body, "Completed At:") {
            if DateTime::parse_from_rfc3339(end).is_ok() {
                meta.completed_at = end.to_owned();
                body = rest;
            }
        }
        if let Some((duration, rest)) = field(body, "Duration:") {
            if duration.ends_with('s') && duration.starts_with(|c: char| c.is_ascii_digit()) {
                meta.duration = duration.to_owned();
                body = rest;
            }
        }
        match field(body, "Created At:") {
            Some((duplicate, rest)) if duplicate == start => body = rest,
            _ => break,
        }
    }
    Some((meta, body))
}

pub(super) fn parse_single_agent_step(
    map: &Value,
    step_index: usize,
    file_modified: DateTime<Utc>,
) -> AgentStep {
    let source = map
        .get("source")
        .and_then(|v| v.as_str())
        .unwrap_or("MODEL")
        .to_string();
    let step_type = map
        .get("type")
        .and_then(|v| v.as_str())
        .unwrap_or("GENERIC")
        .to_string();
    let status = map
        .get("status")
        .and_then(|v| v.as_str())
        .unwrap_or("DONE")
        .to_string();
    let content = map
        .get("content")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let thinking = map
        .get("thinking")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    let step_time = map
        .get("created_at")
        .and_then(|v| v.as_str())
        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
        .map(|dt| dt.with_timezone(&Utc))
        .unwrap_or(file_modified);

    let mut in_tok = map
        .get("input_tokens")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let mut out_tok = map
        .get("output_tokens")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let mut cache_tok = map
        .get("cache_read_tokens")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);

    if in_tok == 0 && out_tok == 0 {
        let char_len = (content.len() + thinking.len()) as u64;
        if step_type == "PLANNER_RESPONSE" {
            out_tok = (char_len / 4).max(48);
            in_tok = 950 + (step_index as u64) * 210;
            cache_tok = (step_index as u64) * 640;
        } else {
            in_tok = (char_len / 4).max(32);
        }
    }

    let mut tool_calls = Vec::new();
    if let Some(Value::Array(raw_calls)) = map.get("tool_calls") {
        for item in raw_calls {
            let t_name = item
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let mut args_map: HashMap<String, Value> = HashMap::new();
            if let Some(Value::Object(raw_args)) = item.get("args") {
                for (k, v) in raw_args {
                    let str_val = match v {
                        // agy ghi tham số có cấu trúc (ví dụ `questions`) thành chuỗi JSON đã escape:
                        // giữ nguyên, làm sạch `\"` trên cả chuỗi sẽ làm hỏng dấu ngoặc kép bên trong
                        Value::String(s) if is_json_container(s) => s.clone(),
                        Value::String(s) => clean_quoted_string(s),
                        other => other.to_string(),
                    };
                    args_map.insert(k.clone(), Value::String(str_val));
                }
            }

            let path_arg = args_map
                .get("Path")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());
            let repo_tag = classify_repo_from_path(path_arg.as_deref().unwrap_or(""));
            let summary_label = build_tool_summary_label(&t_name, &args_map);

            tool_calls.push(ToolCallInfo {
                name: t_name,
                args: args_map,
                summary_label,
                target_path: path_arg,
                repo_tag,
                tool_use_id: String::new(),
                result_brief: String::new(),
                image_urls: Vec::new(),
            });
        }
    }

    // Giữ số token ước lượng trên dữ liệu gốc, tách tiêu đề trước khi dựng nhãn và nội dung.
    let (agy_result, content) = match (step_type.as_str(), source.as_str()) {
        ("GENERIC", "MODEL") => split_agy_result(&content)
            .map(|(meta, body)| (Some(meta), body))
            .unwrap_or((None, content.as_str())),
        _ => (None, content.as_str()),
    };
    let phase = determine_step_phase(&step_type, &tool_calls, content);
    let (vn_title, vn_detail) =
        describe_step_vietnamese(&step_type, &tool_calls, content, &thinking);
    let step_agent = classify_step_agent(&step_type, &tool_calls, content, &thinking);
    // Agy ghi khối ảnh đính kèm vào prompt: tách ra để hiển thị chữ sạch và đếm số ảnh
    let (user_content, image_paths, file_names, hidden_handoff) = if step_type == "USER_INPUT" {
        let (text, paths) = crate::chat::attachments::split_agy_attachments(
            &clean_user_request_envelope(&step_type, content),
        );
        // Khối `[Tệp đính kèm]` nằm trước khối ảnh nên còn lại sau bước tách ảnh
        let (clean, files) = crate::chat::attachments::split_file_block(&text);
        let (clean, hidden) = crate::chat::attachments::split_handoff_context(&clean);
        (
            clean,
            paths,
            crate::chat::attachments::file_names_of(&files),
            hidden,
        )
    } else {
        (
            clean_user_request_envelope(&step_type, content),
            Vec::new(),
            Vec::new(),
            String::new(),
        )
    };
    let image_count = image_paths.len();
    let image_urls = image_paths
        .iter()
        .map(|p| crate::chat::attachments::agy_attachment_url(p))
        .collect();

    AgentStep {
        step_index,
        source,
        step_type: step_type.clone(),
        status,
        created_at: step_time.to_rfc3339(),
        content: user_content,
        image_count,
        image_urls,
        file_names,
        agy_result,
        thinking,
        tool_calls,
        input_tokens: in_tok,
        output_tokens: out_tok,
        cache_read_tokens: cache_tok,
        agent_name: step_agent,
        phase,
        vietnamese_title: vn_title,
        vietnamese_detail: vn_detail,
        model: String::new(),
        model_effort: String::new(),
        provider: String::new(),
        pm_mode: false,
        hidden_pm_context: hidden_handoff,
    }
}

/// Đường dẫn transcript của một conversation agy
pub(crate) fn transcript_path(id: &str) -> PathBuf {
    brain_root()
        .join(id)
        .join(".system_generated/logs/transcript.jsonl")
}

/// Trường agy có thể cắt bớt trong `transcript.jsonl` (liệt kê ở `truncated_fields`)
const RESTORABLE_FIELDS: [&str; 2] = ["content", "thinking"];

/// Bước có gọi tool hỏi người dùng (`ask_question` / `AskUserQuestion`) không
fn has_ask_question_tool(map: &Value) -> bool {
    map.get("tool_calls")
        .and_then(|v| v.as_array())
        .is_some_and(|calls| {
            calls.iter().any(|c| {
                matches!(
                    c.get("name").and_then(|v| v.as_str()),
                    Some("ask_question" | "AskUserQuestion")
                )
            })
        })
}

/// Bước có tool `update_steps` bị cắt bớt tham số `steps` không (chỉ cần đọc bản đầy đủ khi `steps` không còn là JSON hợp lệ)
fn has_truncated_update_steps_tool(map: &Value) -> bool {
    map.get("tool_calls")
        .and_then(|v| v.as_array())
        .is_some_and(|calls| {
            calls.iter().any(|c| {
                c.get("name").and_then(|v| v.as_str()) == Some("update_steps")
                    && c.get("args")
                        .and_then(|a| a.get("steps"))
                        .and_then(|s| s.as_str())
                        .is_some_and(|s| !is_json_container(s))
            })
        })
}

/// agy có thể ghi lại cùng step_index cho nhiều lượt xen kẽ, kể cả trong cùng giây.
#[derive(Deserialize, PartialEq, Eq, Hash)]
struct StepIdentity {
    step_index: usize,
    source: Option<String>,
    #[serde(rename = "type")]
    step_type: Option<String>,
    created_at: Option<String>,
}

/// Chỉ lưu vị trí byte trong một lần đọc. Nếu khóa vẫn trùng, giữ nguyên bản rút gọn.
struct FullStepIndex {
    file: fs::File,
    offsets: HashMap<StepIdentity, Option<(u64, usize)>>,
}

impl FullStepIndex {
    fn open(path: &Path) -> Option<Self> {
        let file = fs::File::open(path.with_file_name("transcript_full.jsonl")).ok()?;
        let mut reader = BufReader::new(&file);
        let mut offsets = HashMap::new();
        let mut line = Vec::new();
        let mut offset = 0;
        loop {
            line.clear();
            let len = reader.read_until(b'\n', &mut line).ok()?;
            if len == 0 {
                break;
            }
            if let Ok(key) = serde_json::from_slice::<StepIdentity>(&line) {
                offsets
                    .entry(key)
                    .and_modify(|v| *v = None)
                    .or_insert(Some((offset, len)));
            }
            offset += len as u64;
        }
        Some(Self { file, offsets })
    }
}

pub(super) struct FullTranscript<'a> {
    path: &'a Path,
    index: std::cell::OnceCell<Option<FullStepIndex>>,
}

impl<'a> FullTranscript<'a> {
    pub(super) fn new(path: &'a Path) -> Self {
        Self {
            path,
            index: Default::default(),
        }
    }

    fn full_step(&self, map: &Value) -> Option<Value> {
        let key = StepIdentity::deserialize(map).ok()?;
        let index = self
            .index
            .get_or_init(|| FullStepIndex::open(self.path))
            .as_ref()?;
        let &(offset, len) = index.offsets.get(&key)?.as_ref()?;
        let mut file = &index.file;
        file.seek(SeekFrom::Start(offset)).ok()?;
        let mut buf = vec![0; len];
        file.read_exact(&mut buf).ok()?;
        // File có thể bị ghi lại sau khi lập chỉ mục.
        let full: Value = serde_json::from_slice(&buf).ok()?;
        (StepIdentity::deserialize(&full).ok()? == key).then_some(full)
    }

    /// Khôi phục nội dung agy đã cắt bớt trong `transcript.jsonl`.
    ///
    /// Khi nội dung dài (ví dụ kế hoạch gần 10.000 ký tự, hoặc danh sách câu hỏi `ask_question` dài),
    /// agy ghi `truncated_fields` và giữ bản đầy đủ trong `transcript_full.jsonl` cùng thư mục.
    /// Không có bản đầy đủ thì giữ nguyên bản đã cắt.
    pub(super) fn restore(&self, map: &mut Value) {
        let wanted: Vec<&str> = match map.get("truncated_fields").and_then(|v| v.as_array()) {
            Some(list) => {
                let truncated: Vec<&str> = list.iter().filter_map(|v| v.as_str()).collect();
                let mut fields: Vec<&str> = RESTORABLE_FIELDS
                    .into_iter()
                    .filter(|f| truncated.contains(f))
                    .collect();
                // Chỉ khôi phục `tool_calls` bị cắt cho bước hỏi người dùng hoặc `update_steps` bị cắt JSON,
                // tránh đọc file đầy đủ và phình payload cho các bước write_file/edit_file lớn.
                if truncated.contains(&"tool_calls")
                    && (has_ask_question_tool(map) || has_truncated_update_steps_tool(map))
                {
                    fields.push("tool_calls");
                }
                fields
            }
            None => return,
        };
        if wanted.is_empty() {
            return;
        }
        let Some(Value::Object(mut full)) = self.full_step(map) else {
            return;
        };
        let Some(obj) = map.as_object_mut() else {
            return;
        };
        for field in wanted {
            if let Some(value) = full.remove(field) {
                obj.insert(field.to_string(), value);
            }
        }
    }
}

#[cfg(test)]
mod file_block_tests {
    use super::*;
    use crate::chat::attachments::{agy_prompt, FILE_BLOCK_HEADER};

    #[test]
    fn agy_user_step_hides_file_block_and_lists_file_names() {
        let prompt = format!(
            "Tóm tắt giúp\n\n{FILE_BLOCK_HEADER}\n- báo cáo.pdf (1.5 KB) -> /u/files/1/bao cao.pdf\n- ghi chú.txt (12 B) -> /u/files/2/ghi chu.txt\nHãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời."
        );
        let prompt = agy_prompt(&prompt, &[]);
        let map = serde_json::json!({
            "source": "USER",
            "type": "USER_INPUT",
            "status": "DONE",
            "content": prompt,
        });
        let step = parse_single_agent_step(&map, 3, Utc::now());
        assert_eq!(step.content, "Tóm tắt giúp");
        assert_eq!(step.file_names, vec!["báo cáo.pdf", "ghi chú.txt"]);
        assert_eq!(step.image_count, 0);
    }

    #[test]
    fn agy_user_step_without_files_has_no_file_names() {
        let map = serde_json::json!({
            "source": "USER", "type": "USER_INPUT", "status": "DONE", "content": "Xin chào",
        });
        let step = parse_single_agent_step(&map, 0, Utc::now());
        assert_eq!(step.content, "Xin chào");
        assert!(step.file_names.is_empty());
    }
}

#[cfg(test)]
mod tool_args_tests {
    use super::*;

    #[test]
    fn structured_tool_args_stay_valid_json_with_quotes_inside() {
        // Đúng dạng agy ghi: `questions` là chuỗi JSON đã escape `\"`
        let questions = r#"[{"is_multi_select":false,"options":["(Recommended) xem \"Lịch tuần\" trong màn hình","Riêng"],"question":"Chọn?"}]"#;
        let map = serde_json::json!({
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "",
            "tool_calls": [{
                "name": "ask_question",
                "args": { "questions": questions }
            }]
        });
        let step = parse_single_agent_step(&map, 1, Utc::now());
        let raw = step.tool_calls[0]
            .args
            .get("questions")
            .and_then(|v| v.as_str())
            .expect("questions là chuỗi JSON");
        let parsed: Value = serde_json::from_str(raw).expect("JSON hợp lệ");
        assert_eq!(
            parsed[0]["options"][0],
            "(Recommended) xem \"Lịch tuần\" trong màn hình"
        );
        assert_eq!(parsed[0]["question"], "Chọn?");
    }
}

#[cfg(test)]
mod restore_truncated_tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    /// Thư mục tạm riêng cho mỗi test, giả lập `.system_generated/logs/`
    fn logs_dir() -> PathBuf {
        static N: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "muop-restore-{}-{}",
            std::process::id(),
            N.fetch_add(1, Ordering::SeqCst)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn agy_result_headers_are_separate_from_payload_only_for_tool_output() {
        let header =
            "Created At: 2026-12-25T19:48:34+07:00\r\nCompleted At: 2026-12-25T19:48:37+07:00\r\n";
        let payload = "Report\nCreated At: 2025-01-01T00:00:00Z\nDuration: 3s";
        let raw = format!("{header}{header}Duration: 3s\n{payload}");
        let mut row = serde_json::json!({
            "step_index":112,"type":"GENERIC","source":"MODEL","content":raw,
            "created_at":"2026-12-25T12:48:34Z"
        });
        let step = parse_single_agent_step(&row, 112, Utc::now());
        assert_eq!(step.content, payload);
        let json = serde_json::to_value(step).unwrap();
        assert_eq!(
            json["agyResult"]["completedAt"],
            "2026-12-25T19:48:37+07:00"
        );
        assert_eq!(json["agyResult"]["duration"], "3s");
        assert!(!json["vietnameseDetail"]
            .as_str()
            .unwrap()
            .starts_with("Created At:"));
        for kind in ["USER_INPUT", "PLANNER_RESPONSE", "SYSTEM_MESSAGE"] {
            row["type"] = kind.into();
            let step = parse_single_agent_step(&row, 112, Utc::now());
            assert!(step.agy_result.is_none());
            assert_eq!(step.content, raw);
        }
        let (running, body) =
            split_agy_result("Created At: 2026-12-25T12:48:34Z\nWorking").unwrap();
        assert_eq!(body, "Working");
        assert!(running.completed_at.is_empty());
        assert!(split_agy_result("Created At: test\nbody").is_none());
    }

    #[test]
    fn restores_truncated_content_from_full_file() {
        let dir = logs_dir();
        let transcript = dir.join("transcript.jsonl");
        std::fs::write(
            dir.join("transcript_full.jsonl"),
            "{\"step_index\": 1, \"content\": \"ngắn\"}\n{\"step_index\": 2, \"content\": \"ĐẦY ĐỦ\"}\n",
        )
        .unwrap();
        let mut map = serde_json::json!({
            "step_index": 2,
            "content": "ĐẦ",
            "truncated_fields": ["content"]
        });
        FullTranscript::new(&transcript).restore(&mut map);
        assert_eq!(map["content"], "ĐẦY ĐỦ");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn duplicate_step_index_does_not_copy_tool_output_into_pm_prompt() {
        let dir = logs_dir();
        let transcript = dir.join("transcript.jsonl");
        let mut event = serde_json::json!({
            "step_index":108, "source":"USER_EXPLICIT", "type":"USER_INPUT",
            "created_at":"2026-12-25T12:48:10Z",
            "content":"<USER_REQUEST>\n<muop-pm-context>PM</muop-pm-context>\n<muop-pm-event version=\"1\" fromSeq=\"53399\" toSeq=\"53399\">[{\"seq\":53399}]</muop-pm-event>\n</USER_REQUEST>"
        });
        let result = serde_json::json!({
            "step_index":108, "source":"MODEL", "type":"GENERIC",
            "created_at":"2026-12-25T12:48:11Z",
            "content":"Created At: 2026-12-25T19:48:11+07:00\n{\"nextSeq\":53399}"
        });
        std::fs::write(
            dir.join("transcript_full.jsonl"),
            format!("{event}\n{result}\n"),
        )
        .unwrap();
        event["truncated_fields"] = serde_json::json!(["content"]);
        event["content"] = serde_json::json!("<USER_REQUEST>\n<muop-pm-context>...");
        std::fs::write(&transcript, format!("{event}\n{result}\n")).unwrap();
        let page = read_steps_page_from_file(&transcript, "pm", None, 10, 2, Utc::now()).unwrap();
        assert_eq!(page.steps.len(), 2);
        assert_eq!(page.steps[0].step_type, "PM_EVENT");
        assert_eq!(page.steps[0].content, r#"[{"seq":53399}]"#);
        assert_eq!(page.steps[1].step_type, "GENERIC");
        assert_eq!(page.steps[1].content, r#"{"nextSeq":53399}"#);
        assert!(page.steps[1].agy_result.is_some());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn restore_requires_one_match_including_source_type_and_time() {
        let dir = logs_dir();
        let transcript = dir.join("transcript.jsonl");
        let mut row = serde_json::json!({
            "step_index":8, "source":"USER_EXPLICIT", "type":"USER_INPUT",
            "created_at":"2026-12-25T12:48:10Z", "content":"Tin đầy đủ"
        });
        let mut full = format!("{row}\n");
        for (field, value) in [
            ("source", "MODEL"),
            ("type", "GENERIC"),
            ("created_at", "2026-12-25T12:48:11Z"),
        ] {
            let mut other = row.clone();
            other[field] = value.into();
            other["content"] = "Dòng khác".into();
            full.push_str(&format!("{other}\n"));
        }
        let path = dir.join("transcript_full.jsonl");
        std::fs::write(&path, &full).unwrap();
        let mut short = row.clone();
        short["truncated_fields"] = serde_json::json!(["content"]);
        short["content"] = "Tin...".into();
        FullTranscript::new(&transcript).restore(&mut short);
        assert_eq!(short["content"], "Tin đầy đủ");

        row["content"] = "Không rõ dòng nào".into();
        std::fs::write(path, format!("{full}{row}\n")).unwrap();
        short["content"] = "Tin...".into();
        FullTranscript::new(&transcript).restore(&mut short);
        assert_eq!(short["content"], "Tin...");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn keeps_truncated_content_without_full_file() {
        let dir = logs_dir();
        let mut map = serde_json::json!({
            "step_index": 2,
            "content": "cắt",
            "truncated_fields": ["content"]
        });
        FullTranscript::new(&dir.join("transcript.jsonl")).restore(&mut map);
        assert_eq!(map["content"], "cắt");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn untruncated_step_is_not_touched() {
        let dir = logs_dir();
        std::fs::write(
            dir.join("transcript_full.jsonl"),
            "{\"step_index\": 3, \"content\": \"khác\"}\n",
        )
        .unwrap();
        let mut map = serde_json::json!({ "step_index": 3, "content": "gốc" });
        FullTranscript::new(&dir.join("transcript.jsonl")).restore(&mut map);
        assert_eq!(map["content"], "gốc");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn restores_truncated_ask_question_tool_calls_from_full_file() {
        let dir = logs_dir();
        let transcript = dir.join("transcript.jsonl");
        let full_line = serde_json::json!({
            "step_index": 61,
            "type": "PLANNER_RESPONSE",
            "tool_calls": [{
                "name": "ask_question",
                "args": {
                    "questions": [{
                        "question": "Phạm vi là gì?",
                        "options": ["Phương án A", "Phương án B"],
                        "is_multi_select": false
                    }]
                }
            }]
        });
        std::fs::write(dir.join("transcript_full.jsonl"), format!("{full_line}\n")).unwrap();
        let mut map = serde_json::json!({
            "step_index": 61,
            "type": "PLANNER_RESPONSE",
            "tool_calls": [{
                "name": "ask_question",
                "args": {
                    "questions": "[{\"question\":\"Phạm vi...\n<truncated 109 bytes>"
                }
            }],
            "truncated_fields": ["tool_calls"]
        });
        FullTranscript::new(&transcript).restore(&mut map);
        let step = parse_single_agent_step(&map, 61, Utc::now());
        let raw = step.tool_calls[0]
            .args
            .get("questions")
            .and_then(|v| v.as_str())
            .expect("questions là chuỗi JSON");
        let parsed: Value = serde_json::from_str(raw).expect("JSON hợp lệ sau khi khôi phục");
        assert_eq!(parsed[0]["question"], "Phạm vi là gì?");
        assert_eq!(parsed[0]["options"][1], "Phương án B");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn does_not_restore_truncated_non_ask_tool_calls() {
        let dir = logs_dir();
        let transcript = dir.join("transcript.jsonl");
        std::fs::write(
            dir.join("transcript_full.jsonl"),
            "{\"step_index\": 10, \"tool_calls\": [{\"name\": \"write_file\", \"args\": {\"Content\": \"FULL\"}}]}\n",
        )
        .unwrap();
        let mut map = serde_json::json!({
            "step_index": 10,
            "tool_calls": [{"name": "write_file", "args": {"Content": "CUT\n<truncated 99 bytes>"}}],
            "truncated_fields": ["tool_calls"]
        });
        FullTranscript::new(&transcript).restore(&mut map);
        assert_eq!(
            map["tool_calls"][0]["args"]["Content"],
            "CUT\n<truncated 99 bytes>"
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn restores_truncated_update_steps_tool_calls_from_full_file() {
        let dir = logs_dir();
        let transcript = dir.join("transcript.jsonl");
        let full = serde_json::json!({
            "step_index": 72,
            "type": "PLANNER_RESPONSE",
            "tool_calls": [{
                "name": "update_steps",
                "args": {
                    "steps": "[{\"status\":\"done\",\"title\":\"Bước 1\"},{\"status\":\"in_progress\",\"title\":\"Bước 2\"}]"
                }
            }]
        });
        std::fs::write(dir.join("transcript_full.jsonl"), format!("{full}\n")).unwrap();

        let mut map = serde_json::json!({
            "step_index": 72,
            "type": "PLANNER_RESPONSE",
            "tool_calls": [{
                "name": "update_steps",
                "args": {
                    "steps": "[{\"status\":\"done\",\"title\":\"Bước 1...\n<truncated 80 bytes>"
                }
            }],
            "truncated_fields": ["tool_calls"]
        });
        FullTranscript::new(&transcript).restore(&mut map);
        let step = parse_single_agent_step(&map, 72, Utc::now());
        let raw = step.tool_calls[0]
            .args
            .get("steps")
            .and_then(|v| v.as_str())
            .expect("steps là chuỗi JSON");
        let parsed: Value = serde_json::from_str(raw).expect("JSON hợp lệ sau khi khôi phục");
        assert_eq!(parsed[0]["status"], "done");
        assert_eq!(parsed[1]["status"], "in_progress");
        assert_eq!(parsed[1]["title"], "Bước 2");
        std::fs::remove_dir_all(&dir).ok();
    }
}

/// Trạng thái và pha của lượt agy theo bước cuối và thời điểm hiện tại (không cache: phụ thuộc thời gian).
pub(super) fn derive_status(
    last: Option<&LastStepMeta>,
    updated_at: DateTime<Utc>,
    has_verify: bool,
    has_edit_or_parallel: bool,
    now: DateTime<Utc>,
) -> (String, String) {
    let mut session_status = "completed".to_string();
    let mut current_phase = "completed".to_string();
    if let Some(last) = last {
        // Đánh giá trạng thái chính xác theo tiến trình thực tế trong transcript:
        // 1. Nếu bước cuối cùng là PLANNER_RESPONSE và không còn tool_calls -> ĐÃ HOÀN TẤT LƯỢT TRẢ LỜI
        if last.step_type == "PLANNER_RESPONSE" && !last.has_tool_calls {
            session_status = "completed".to_string();
        } else if last.status != "DONE" || last.has_tool_calls {
            // Chỉ coi là đang chạy nếu file vừa được ghi log gần đây (dưới 20 giây)
            let age_secs = (now - updated_at).num_seconds().abs();
            session_status = if age_secs < 20 {
                "running".to_string()
            } else {
                "interrupted".to_string()
            };
        } else {
            // Bước cuối là GENERIC hoặc USER_INPUT: chỉ đang chạy nếu phát sinh rất gần (dưới 15 giây)
            let age_secs = (now - updated_at).num_seconds().abs();
            session_status = if age_secs < 15
                && (last.step_type == "GENERIC" || last.step_type == "USER_INPUT")
            {
                "running".to_string()
            } else {
                "completed".to_string()
            };
        }

        current_phase = if session_status == "completed" {
            "completed".to_string()
        } else if has_verify {
            "crossVerification".to_string()
        } else if has_edit_or_parallel {
            "parallelExecution".to_string()
        } else {
            "contractDiscovery".to_string()
        };
    }
    (session_status, current_phase)
}

/// Gắn metadata với DB (tiêu đề, project) và tính trạng thái theo thời điểm hiện tại.
/// `steps`, `files_touched`, `commands_run` rỗng khi chỉ cần metadata (session không active).
pub(super) fn finish(
    id: &str,
    meta: &TranscriptMeta,
    steps: Vec<AgentStep>,
    files_touched: Vec<FileTouchRecord>,
    commands_run: Vec<CommandExecutionRecord>,
    db_meta: Option<&DbConversationMeta>,
) -> ParsedTranscript {
    let created_at = DateTime::parse_from_rfc3339(&meta.created_at)
        .map(|d| d.with_timezone(&Utc))
        .unwrap_or_else(|_| Utc::now());
    let updated_at = DateTime::parse_from_rfc3339(&meta.updated_at)
        .map(|d| d.with_timezone(&Utc))
        .unwrap_or_else(|_| Utc::now());

    let mut title = db_meta
        .filter(|m| !m.title.is_empty())
        .map(|m| m.title.clone())
        .unwrap_or_else(|| format!("Phiên #{}", id));
    if title.starts_with("Phiên #") && !meta.first_prompt_title.is_empty() {
        title = meta.first_prompt_title.clone();
    }

    let mut project_name = db_meta.map(|m| m.project_name.clone()).unwrap_or_default();
    let mut project_path = db_meta.map(|m| m.project_path.clone()).unwrap_or_default();
    // Project đã ghi lúc bắt đầu lượt được ưu tiên: agy có thể không ghi thư mục làm việc
    if let Some((name, path)) = crate::infra::store::conversation_project(id) {
        project_name = name;
        project_path = path;
    }
    if project_name.is_empty() {
        if !meta.fallback_repo.is_empty() {
            project_name = meta.fallback_repo.clone();
            project_path = crate::setup::workspace_root()
                .map(|r| r.join(&meta.fallback_repo).to_string_lossy().into_owned())
                .unwrap_or_default();
        } else {
            project_name = "(không rõ project)".to_string();
        }
    }

    let (status, phase) = derive_status(
        meta.last_step.as_ref(),
        updated_at,
        meta.has_verify,
        meta.has_edit_or_parallel,
        Utc::now(),
    );

    ParsedTranscript {
        id: id.to_string(),
        title,
        created_at,
        updated_at,
        status,
        current_phase: phase,
        steps,
        files_touched,
        commands_run,
        spawned_subagents: meta.spawned_subagents.clone(),
        turn_spawn_start: meta.turn_spawn_start,
        total_input_tokens: meta.total_input_tokens,
        total_output_tokens: meta.total_output_tokens,
        total_cache_tokens: meta.total_cache_tokens,
        project_name,
        project_path,
        total_steps: meta.total_steps,
        last_step_type: meta.last_step.as_ref().map(|s| s.step_type.clone()),
        referenced_ids: meta.referenced_ids.clone(),
    }
}

/// Dấu hiệu thay đổi của transcript gồm phiên bản chỉ mục, mtime (nano giây) và độ dài file.
pub(super) fn transcript_fingerprint(path: &Path) -> Option<String> {
    let m = fs::metadata(path).ok()?;
    let nanos = m
        .modified()
        .ok()?
        .duration_since(SystemTime::UNIX_EPOCH)
        .ok()?
        .as_nanos();
    Some(format!("v{AGY_INDEX_VERSION}:{nanos}:{}", m.len()))
}

/// Parse đầy đủ một transcript cho session đang xem chi tiết hoặc đang chạy: metadata + tối đa
/// `TAIL_STEPS` bước cuối (đọc theo chỉ mục) + tệp/lệnh gần nhất. Không giữ kết quả trong RAM.
pub(super) fn parse_transcript_file(
    id: &str,
    file_modified: DateTime<Utc>,
    db_meta: Option<&DbConversationMeta>,
) -> Option<ParsedTranscript> {
    super::transcript_index::load_parsed(
        id,
        file_modified,
        db_meta,
        super::transcript_index::TAIL_STEPS,
        true,
    )
}

/// Chỉ metadata của transcript (không có bước, tệp, lệnh) cho danh sách conversation.
pub(super) fn parse_transcript_shell(
    id: &str,
    file_modified: DateTime<Utc>,
    db_meta: Option<&DbConversationMeta>,
) -> Option<ParsedTranscript> {
    super::transcript_index::load_parsed(id, file_modified, db_meta, 0, false)
}

#[cfg(test)]
mod meta_tests {
    use super::*;

    fn last(step_type: &str, status: &str, has_tool_calls: bool) -> LastStepMeta {
        LastStepMeta {
            step_type: step_type.to_string(),
            status: status.to_string(),
            has_tool_calls,
        }
    }

    #[test]
    fn planner_response_without_tools_is_completed() {
        let now = Utc::now();
        let (status, phase) = derive_status(
            Some(&last("PLANNER_RESPONSE", "DONE", false)),
            now,
            false,
            false,
            now,
        );
        assert_eq!(
            (status.as_str(), phase.as_str()),
            ("completed", "completed")
        );
    }

    #[test]
    fn recent_tool_call_is_running_and_old_one_is_interrupted() {
        let now = Utc::now();
        let (running, _) = derive_status(
            Some(&last("PLANNER_RESPONSE", "DONE", true)),
            now - chrono::Duration::seconds(5),
            false,
            false,
            now,
        );
        assert_eq!(running, "running");
        let (interrupted, _) = derive_status(
            Some(&last("PLANNER_RESPONSE", "DONE", true)),
            now - chrono::Duration::seconds(60),
            false,
            false,
            now,
        );
        assert_eq!(interrupted, "interrupted");
    }

    #[test]
    fn user_input_runs_only_for_a_few_seconds() {
        let now = Utc::now();
        let (recent, _) = derive_status(
            Some(&last("USER_INPUT", "DONE", false)),
            now - chrono::Duration::seconds(5),
            false,
            false,
            now,
        );
        assert_eq!(recent, "running");
        let (old, _) = derive_status(
            Some(&last("USER_INPUT", "DONE", false)),
            now - chrono::Duration::seconds(30),
            false,
            false,
            now,
        );
        assert_eq!(old, "completed");
    }

    #[test]
    fn phase_follows_flags_only_when_not_completed() {
        let now = Utc::now();
        let stale = now - chrono::Duration::seconds(60);
        let (_, verify) = derive_status(
            Some(&last("PLANNER_RESPONSE", "DONE", true)),
            stale,
            true,
            false,
            now,
        );
        assert_eq!(verify, "crossVerification");
        let (_, parallel) = derive_status(
            Some(&last("PLANNER_RESPONSE", "DONE", true)),
            stale,
            false,
            true,
            now,
        );
        assert_eq!(parallel, "parallelExecution");
        let (_, base) = derive_status(
            Some(&last("PLANNER_RESPONSE", "DONE", true)),
            stale,
            false,
            false,
            now,
        );
        assert_eq!(base, "contractDiscovery");
    }

    #[test]
    fn empty_transcript_is_completed() {
        let now = Utc::now();
        assert_eq!(
            derive_status(None, now, false, false, now),
            ("completed".to_string(), "completed".to_string())
        );
    }

    #[test]
    fn meta_round_trips_through_json_without_steps() {
        let meta = TranscriptMeta {
            first_prompt_title: "Hỏi về lỗi".into(),
            created_at: "2026-11-26T10:00:00+00:00".into(),
            updated_at: "2026-11-26T10:05:00+00:00".into(),
            last_step: Some(last("PLANNER_RESPONSE", "DONE", false)),
            has_verify: true,
            has_edit_or_parallel: false,
            spawned_subagents: vec![SpawnedSubagentMeta {
                id: "sub-1".into(),
                name: "Worker".into(),
                role: "Worker".into(),
                prompt: "p".into(),
                step_index: 3,
                created_at: String::new(),
                status: "completed".into(),
                last_action: "ok".into(),
                tool_name: "invoke_subagent".into(),
                model: String::new(),
            }],
            turn_spawn_start: 0,
            total_input_tokens: 10,
            total_output_tokens: 20,
            total_cache_tokens: 30,
            total_steps: 42,
            fallback_repo: "muop-agent".into(),
            referenced_ids: vec!["sub-1".into()],
        };
        let json = serde_json::to_string(&meta).unwrap();
        let back: TranscriptMeta = serde_json::from_str(&json).unwrap();
        assert_eq!(back.total_steps, 42);
        assert_eq!(back.spawned_subagents[0].id, "sub-1");
        assert_eq!(back.referenced_ids, vec!["sub-1".to_string()]);
        assert_eq!(back.last_step.unwrap().step_type, "PLANNER_RESPONSE");
    }
}
