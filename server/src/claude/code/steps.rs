use super::*;

pub(super) fn line_count(s: &str) -> usize {
    if s.is_empty() {
        0
    } else {
        s.lines().count()
    }
}

pub(super) fn tool_summary(name: &str, args: &HashMap<String, Value>) -> String {
    match name {
        "TodoWrite" => {
            if let Some(items) = args.get("todos").and_then(|v| v.as_array()) {
                let done = items
                    .iter()
                    .filter(|i| i.get("status").and_then(|s| s.as_str()) == Some("completed"))
                    .count();
                return format!("Cập nhật checklist ({done}/{})", items.len());
            }
            return "Cập nhật checklist".to_string();
        }
        "TaskCreate" => {
            if let Some(subject) = args.get("subject").and_then(|v| v.as_str()) {
                let short: String = subject.chars().take(70).collect();
                return format!("Tạo task: {short}");
            }
            return "Tạo task".to_string();
        }
        "TaskUpdate" => {
            let id = args.get("taskId").and_then(|v| v.as_str()).unwrap_or("");
            let status = args.get("status").and_then(|v| v.as_str()).unwrap_or("");
            return match (id.is_empty(), status.is_empty()) {
                (false, false) => format!("Cập nhật task #{id} ({status})"),
                (false, true) => format!("Cập nhật task #{id}"),
                _ => "Cập nhật task".to_string(),
            };
        }
        _ => {}
    }
    let detail = ["file_path", "path", "command", "pattern", "description"]
        .iter()
        .find_map(|k| args.get(*k).and_then(|v| v.as_str()))
        .unwrap_or("");
    let detail: String = detail.chars().take(80).collect();
    if detail.is_empty() {
        name.to_string()
    } else {
        format!("{}: {}", name, detail)
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn make_step(
    index: usize,
    step_type: &str,
    source: &str,
    agent_name: &str,
    timestamp: String,
    content: String,
    thinking: String,
    tool_calls: Vec<ToolCallInfo>,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
) -> AgentStep {
    let (vi_title, vi_detail) = if step_type == "USER_INPUT" {
        ("Yêu cầu của người dùng", "")
    } else if step_type == "SYSTEM_MESSAGE" {
        ("Thông báo hệ thống", "")
    } else {
        ("Phản hồi của Claude Code", "")
    };
    AgentStep {
        step_index: index,
        source: source.to_string(),
        step_type: step_type.to_string(),
        status: "DONE".to_string(),
        created_at: timestamp,
        content,
        thinking,
        tool_calls,
        input_tokens,
        output_tokens,
        cache_read_tokens,
        agent_name: agent_name.to_string(),
        phase: "completed".to_string(),
        vietnamese_title: vi_title.to_string(),
        vietnamese_detail: vi_detail.to_string(),
        model: String::new(),
        model_effort: String::new(),
        provider: String::new(),
        image_count: 0,
        image_urls: Vec::new(),
        file_names: Vec::new(),
        agy_result: None,
        pm_mode: false,
        hidden_pm_context: String::new(),
    }
}

#[cfg(test)]
mod tool_summary_tests {
    use super::*;

    #[test]
    fn summarizes_todo_write_and_task_tools() {
        let mut todo_args = HashMap::new();
        todo_args.insert(
            "todos".to_string(),
            serde_json::json!([
                {"content": "Bước 1", "activeForm": "Đang làm 1", "status": "completed"},
                {"content": "Bước 2", "activeForm": "Đang làm 2", "status": "in_progress"}
            ]),
        );
        assert_eq!(
            tool_summary("TodoWrite", &todo_args),
            "Cập nhật checklist (1/2)"
        );

        let mut create_args = HashMap::new();
        create_args.insert("subject".to_string(), serde_json::json!("Sửa parser"));
        assert_eq!(
            tool_summary("TaskCreate", &create_args),
            "Tạo task: Sửa parser"
        );

        let mut update_args = HashMap::new();
        update_args.insert("taskId".to_string(), serde_json::json!("3"));
        update_args.insert("status".to_string(), serde_json::json!("completed"));
        assert_eq!(
            tool_summary("TaskUpdate", &update_args),
            "Cập nhật task #3 (completed)"
        );
    }
}
