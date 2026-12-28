use std::collections::HashMap;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use serde::{Deserialize, Serialize};
use serde_json::Value;

const ASK_TOOL: &str = "AskUserQuestion";
const PLAN_TOOL: &str = "ExitPlanMode";
const ASK_MARKER: &str = "Answer questions?";
const PLAN_MARKER: &str = "Exit plan mode?";
const KIND_QUESTION: &str = "question";
const KIND_PLAN: &str = "plan";
const APPROVE_PROMPT: &str = "approved";
const CANCEL_PROMPT: &str = "cancel plan";
const WRITE_TOOL: &str = "Write";
const EDIT_TOOL: &str = "Edit";
/// Plan dạng file: CLI ghi kế hoạch vào thư mục dùng chung này thay vì gọi ExitPlanMode
const PLAN_FILE_DIR: &str = "/.claude/plans/";

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeQuestionOption {
    pub label: String,
    pub description: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeQuestionItem {
    pub question: String,
    pub header: String,
    pub multi_select: bool,
    pub options: Vec<ClaudeQuestionOption>,
}

/// Tương tác đang chờ người dùng: câu hỏi (`kind = "question"`) hoặc kế hoạch cần duyệt (`kind = "plan"`)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingClaudeInteraction {
    pub conversation_id: String,
    pub tool_use_id: String,
    pub kind: &'static str,
    pub created_at: String,
    pub questions: Vec<ClaudeQuestionItem>,
    pub plan: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeQuestionAnswer {
    pub question: String,
    pub answer: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeInteractionResponse {
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub tool_use_id: String,
    #[serde(default)]
    pub project_path: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub answers: Vec<ClaudeQuestionAnswer>,
    #[serde(default)]
    pub decision: String,
    #[serde(default)]
    pub feedback: String,
}

fn str_field(v: &Value, key: &str) -> String {
    v.get(key)
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_string()
}

fn parse_questions(input: &Value) -> Vec<ClaudeQuestionItem> {
    input
        .get("questions")
        .and_then(|q| q.as_array())
        .map(|items| {
            items
                .iter()
                .map(|q| ClaudeQuestionItem {
                    question: str_field(q, "question"),
                    header: str_field(q, "header"),
                    multi_select: q
                        .get("multiSelect")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false),
                    options: q
                        .get("options")
                        .and_then(|o| o.as_array())
                        .map(|opts| {
                            opts.iter()
                                .map(|o| ClaudeQuestionOption {
                                    label: str_field(o, "label"),
                                    description: str_field(o, "description"),
                                })
                                .collect()
                        })
                        .unwrap_or_default(),
                })
                .collect()
        })
        .unwrap_or_default()
}

fn is_human_text(message: &Value) -> bool {
    match message.get("content") {
        Some(Value::String(s)) => !s.trim().is_empty(),
        Some(Value::Array(blocks)) => blocks.iter().any(|b| {
            b.get("type").and_then(|t| t.as_str()) == Some("text")
                && b.get("text")
                    .and_then(|t| t.as_str())
                    .map(|t| !t.trim().is_empty())
                    .unwrap_or(false)
        }),
        _ => false,
    }
}

fn result_text(block: &Value) -> String {
    match block.get("content") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|i| i.get("text").and_then(|t| t.as_str()))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

/// Plan dạng file đang chờ: đường dẫn file và thông tin tương tác (nội dung đọc khi quét xong)
struct FilePlan {
    path: PathBuf,
    interaction: PendingClaudeInteraction,
}

/// Đường dẫn plan nếu tool `Write`/`Edit` đang ghi vào thư mục plan của Claude
fn plan_file_path(input: &Value) -> Option<PathBuf> {
    let path = input.get("file_path")?.as_str()?;
    (path.contains(PLAN_FILE_DIR) && path.ends_with(".md")).then(|| PathBuf::from(path))
}

/// Ánh xạ đường dẫn file plan ghi trong transcript sang đường dẫn thật trên máy chủ theo HOME
/// của tài khoản:
/// - Main (`claude_home = None`): giữ nguyên đường dẫn ghi trong transcript (tương thích ngược).
/// - Sandbox (`claude_home = Some(home)`): trong `bwrap`, HOME riêng gắn cùng đường dẫn HOME thật,
///   nên transcript ghi `/home/<user>/.claude/plans/<rel>`; trên máy chủ file nằm ở
///   `<home>/.claude/plans/<rel>`. Từ chối đường dẫn chứa `..` hoặc thành phần tuyệt đối.
fn resolve_plan_path(raw: &Path, claude_home: Option<&Path>) -> Option<PathBuf> {
    let Some(home) = claude_home else {
        return Some(raw.to_path_buf());
    };
    let s = raw.to_str()?;
    let idx = s.find(PLAN_FILE_DIR)?;
    let rel = &s[idx + PLAN_FILE_DIR.len()..];
    if rel.is_empty() {
        return None;
    }
    let rel_path = Path::new(rel);
    if rel_path.components().any(|c| {
        matches!(
            c,
            std::path::Component::ParentDir
                | std::path::Component::RootDir
                | std::path::Component::Prefix(_)
        )
    }) {
        return None;
    }
    Some(home.join(".claude").join("plans").join(rel_path))
}

/// Tương tác đang chờ: tool_use gần nhất bị CLI từ chối ở chế độ `-p` (không có người trả lời)
/// và chưa có tin nhắn người dùng nào sau đó. Ngoài ra, plan ghi ra file trong lượt plan mode
/// được coi là đang chờ cho tới khi có tin nhắn người dùng tiếp theo.
#[cfg(test)]
fn scan_pending(path: &Path, conversation_id: &str) -> Option<PendingClaudeInteraction> {
    scan_pending_in_home(path, conversation_id, None)
}

/// Giống [`scan_pending`] nhưng đọc file plan (`/.claude/plans/...`) trong `claude_home` của tài khoản.
fn scan_pending_in_home(
    path: &Path,
    conversation_id: &str,
    claude_home: Option<&Path>,
) -> Option<PendingClaudeInteraction> {
    let file = File::open(path).ok()?;
    let mut candidate: Option<PendingClaudeInteraction> = None;
    let mut pending: Option<PendingClaudeInteraction> = None;
    let mut plan_mode = false;
    let mut file_plan: Option<FilePlan> = None;

    for line in BufReader::new(file).lines().map_while(Result::ok) {
        if line.trim().is_empty() {
            continue;
        }
        let Ok(row) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if row.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) {
            continue;
        }
        let Some(message) = row.get("message") else {
            continue;
        };
        let kind = row.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let blocks: &[Value] = message
            .get("content")
            .and_then(|c| c.as_array())
            .map(|v| v.as_slice())
            .unwrap_or(&[]);

        if kind == "assistant" {
            for b in blocks {
                if b.get("type").and_then(|t| t.as_str()) != Some("tool_use") {
                    continue;
                }
                let name = b.get("name").and_then(|t| t.as_str()).unwrap_or("");
                let input = b.get("input").unwrap_or(&Value::Null);
                if name == WRITE_TOOL || name == EDIT_TOOL {
                    if let (true, Some(plan_path)) = (plan_mode, plan_file_path(input)) {
                        let same_file = file_plan.as_ref().filter(|fp| fp.path == plan_path);
                        let (tool_use_id, created_at) = match same_file {
                            Some(fp) => (
                                fp.interaction.tool_use_id.clone(),
                                fp.interaction.created_at.clone(),
                            ),
                            None => (str_field(b, "id"), str_field(&row, "timestamp")),
                        };
                        file_plan = Some(FilePlan {
                            path: plan_path,
                            interaction: PendingClaudeInteraction {
                                conversation_id: conversation_id.to_string(),
                                tool_use_id,
                                kind: KIND_PLAN,
                                created_at,
                                questions: Vec::new(),
                                plan: String::new(),
                            },
                        });
                    }
                    continue;
                }
                let interaction_kind = match name {
                    ASK_TOOL => KIND_QUESTION,
                    PLAN_TOOL => KIND_PLAN,
                    _ => continue,
                };
                pending = None;
                file_plan = None;
                candidate = Some(PendingClaudeInteraction {
                    conversation_id: conversation_id.to_string(),
                    tool_use_id: str_field(b, "id"),
                    kind: interaction_kind,
                    created_at: str_field(&row, "timestamp"),
                    questions: parse_questions(input),
                    plan: str_field(input, "plan"),
                });
            }
        } else if kind == "user" {
            if let Some(mode) = row.get("permissionMode").and_then(|v| v.as_str()) {
                plan_mode = mode == "plan";
            }
            // Bản tóm tắt khi nén ngữ cảnh không phải tin người dùng: không hủy câu hỏi đang chờ
            if row
                .get("isCompactSummary")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
            {
                continue;
            }
            if is_human_text(message) {
                candidate = None;
                pending = None;
                file_plan = None;
                continue;
            }
            for b in blocks {
                if b.get("type").and_then(|t| t.as_str()) != Some("tool_result") {
                    continue;
                }
                let matches = candidate
                    .as_ref()
                    .map(|c| c.tool_use_id == str_field(b, "tool_use_id"))
                    .unwrap_or(false);
                if !matches {
                    continue;
                }
                let marker = match candidate.as_ref().map(|c| c.kind) {
                    Some(KIND_PLAN) => PLAN_MARKER,
                    _ => ASK_MARKER,
                };
                let is_error = b.get("is_error").and_then(|v| v.as_bool()).unwrap_or(false);
                if is_error && result_text(b).starts_with(marker) {
                    pending = candidate.take();
                } else {
                    candidate = None;
                }
            }
        }
    }

    let file_pending = file_plan.and_then(|fp| {
        let resolved = resolve_plan_path(&fp.path, claude_home)?;
        let plan = std::fs::read_to_string(&resolved).ok()?;
        (!plan.trim().is_empty()).then(|| PendingClaudeInteraction {
            plan,
            ..fp.interaction
        })
    });
    pending.or(file_pending)
}

type CacheKey = (PathBuf, Option<PathBuf>);
type CacheEntry = ((u64, u64), Option<PendingClaudeInteraction>);

static CACHE: OnceLock<Mutex<HashMap<CacheKey, CacheEntry>>> = OnceLock::new();

fn cache() -> &'static Mutex<HashMap<CacheKey, CacheEntry>> {
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn pending_for_file(
    path: &Path,
    session_id: &str,
    claude_home: Option<&Path>,
) -> Option<PendingClaudeInteraction> {
    let fp = crate::claude::code::fingerprint(path)?;
    let key = (path.to_path_buf(), claude_home.map(Path::to_path_buf));
    if let Ok(map) = cache().lock() {
        if let Some((cached_fp, cached)) = map.get(&key) {
            if *cached_fp == fp {
                return cached.clone();
            }
        }
    }
    let pending = scan_pending_in_home(path, session_id, claude_home);
    if let Ok(mut map) = cache().lock() {
        map.insert(key, (fp, pending.clone()));
    }
    pending
}

/// Tương tác đang chờ của `session_id` (tự dò gốc theo tài khoản liên kết, rồi Main và sandbox).
pub fn pending_for_session(session_id: &str) -> Option<PendingClaudeInteraction> {
    let (root, path) = crate::claude::code::resolve_root_of(session_id)?;
    let claude_home = if root.is_main() {
        None
    } else {
        crate::claude::code::claude_home_from_projects_root(&root.root)
            .or_else(|| crate::claude::code::claude_home_for(root.account_id.as_deref()))
    };
    pending_for_file(&path, session_id, claude_home.as_deref())
}

/// Tương tác đang chờ của `session_id` theo đúng tài khoản (`None` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub fn pending_for_session_for(
    account: Option<&str>,
    session_id: &str,
) -> Option<PendingClaudeInteraction> {
    let home = crate::claude::code::claude_home_for(account)?;
    let projects_root = home.join(".claude/projects");
    let path = crate::claude::code::find_session_file_in_root(&projects_root, session_id)?;
    let claude_home = crate::claude::code::projects_dir()
        .ne(&projects_root)
        .then_some(home.as_path());
    pending_for_file(&path, session_id, claude_home)
}

/// Tương tác đang chờ của `session_id` tại gốc `projects_root` và HOME `claude_home` chỉ định.
#[allow(dead_code)]
pub fn pending_for_session_in_root(
    projects_root: &Path,
    claude_home: Option<&Path>,
    session_id: &str,
) -> Option<PendingClaudeInteraction> {
    let path = crate::claude::code::find_session_file_in_root(projects_root, session_id)?;
    pending_for_file(&path, session_id, claude_home)
}

fn format_answer_prompt(
    questions: &[ClaudeQuestionItem],
    answers: &[ClaudeQuestionAnswer],
) -> String {
    let mut lines = vec!["Trả lời các câu hỏi bạn vừa đặt:".to_string()];
    for q in questions {
        let answer = answers
            .iter()
            .find(|a| a.question == q.question)
            .map(|a| a.answer.trim())
            .unwrap_or("");
        lines.push(format!("- {}\n  Trả lời: {}", q.question, answer));
    }
    lines.join("\n")
}

/// Prompt gửi lại cho Claude CLI (`--resume`) để tiếp tục lượt đã dừng ở tương tác đang chờ
pub fn build_response_prompt(
    pending: &PendingClaudeInteraction,
    req: &ClaudeInteractionResponse,
) -> Result<String, &'static str> {
    if pending.kind == KIND_PLAN {
        match req.decision.as_str() {
            "approve" => return Ok(APPROVE_PROMPT.to_string()),
            "cancel" => return Ok(CANCEL_PROMPT.to_string()),
            _ => {}
        }
        let feedback = req.feedback.trim();
        if feedback.is_empty() {
            return Err("Thiếu nội dung góp ý");
        }
        return Ok(format!(
            "/plan Góp ý cho kế hoạch vừa trình, hãy cập nhật kế hoạch theo góp ý rồi trình lại. Chưa thực hiện thay đổi nào:\n{}",
            feedback
        ));
    }
    let complete = pending.questions.iter().all(|q| {
        req.answers
            .iter()
            .any(|a| a.question == q.question && !a.answer.trim().is_empty())
    });
    if !complete {
        return Err("Thiếu câu trả lời cho một hoặc nhiều câu hỏi");
    }
    Ok(format_answer_prompt(&pending.questions, &req.answers))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_transcript(name: &str, rows: &[&str]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("muop-claude-q-{}", name));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("session.jsonl");
        std::fs::write(&path, rows.join("\n")).unwrap();
        path
    }

    fn plan_file(name: &str, body: &str) -> PathBuf {
        let dir = std::env::temp_dir()
            .join(format!("muop-claude-q-{}", name))
            .join(".claude/plans");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("plan.md");
        std::fs::write(&path, body).unwrap();
        path
    }

    fn user_text(mode: &str, text: &str) -> String {
        format!(
            r#"{{"type":"user","permissionMode":"{}","timestamp":"t","message":{{"role":"user","content":"{}"}}}}"#,
            mode, text
        )
    }

    fn write_plan(path: &Path) -> String {
        format!(
            r#"{{"type":"assistant","timestamp":"t","message":{{"role":"assistant","content":[{{"type":"tool_use","id":"toolu_w1","name":"Write","input":{{"file_path":"{}","content":"x"}}}}]}}}}"#,
            path.display()
        )
    }

    #[test]
    fn plan_mode_file_write_is_pending_until_human_reply() {
        let plan = plan_file("pending", "# Kế hoạch\n- bước 1");
        let rows = [user_text("plan", "lập plan"), write_plan(&plan)];
        let transcript = write_transcript(
            "pending",
            &rows.iter().map(|s| s.as_str()).collect::<Vec<_>>(),
        );
        let found = scan_pending(&transcript, "cid").expect("plan should be pending");
        assert_eq!(found.kind, KIND_PLAN);
        assert_eq!(found.tool_use_id, "toolu_w1");
        assert!(found.plan.contains("bước 1"));
    }

    #[test]
    fn non_plan_mode_write_is_ignored() {
        let plan = plan_file("normal", "# Ghi chú");
        let rows = [user_text("normal", "làm đi"), write_plan(&plan)];
        let transcript = write_transcript(
            "normal",
            &rows.iter().map(|s| s.as_str()).collect::<Vec<_>>(),
        );
        assert!(scan_pending(&transcript, "cid").is_none());
    }

    #[test]
    fn human_reply_clears_file_plan() {
        let plan = plan_file("cleared", "# Kế hoạch");
        let rows = [
            user_text("plan", "lập plan"),
            write_plan(&plan),
            user_text("normal", "approved"),
        ];
        let transcript = write_transcript(
            "cleared",
            &rows.iter().map(|s| s.as_str()).collect::<Vec<_>>(),
        );
        assert!(scan_pending(&transcript, "cid").is_none());
    }

    #[test]
    fn sandbox_plan_reads_from_account_home_and_never_falls_back_to_main() {
        let base = std::env::temp_dir().join(format!(
            "muop-claude-q-sb-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let host_home = base.join("host-home");
        let sb_home = base.join("sb-home");
        let host_plan = host_home.join(".claude/plans/sprint.md");
        let sb_plan = sb_home.join(".claude/plans/sprint.md");
        std::fs::create_dir_all(host_plan.parent().unwrap()).unwrap();
        std::fs::create_dir_all(sb_plan.parent().unwrap()).unwrap();
        std::fs::write(&host_plan, "# Main plan").unwrap();
        std::fs::write(&sb_plan, "# Sandbox plan\n- bước sandbox").unwrap();

        // Trong bwrap, HOME riêng gắn cùng đường dẫn host_home nên transcript ghi host_plan
        let rows = [user_text("plan", "lập plan"), write_plan(&host_plan)];
        let sb_projects = sb_home.join(".claude/projects");
        let transcript = sb_projects.join("proj").join("conv-sb.jsonl");
        std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
        std::fs::write(&transcript, rows.join("\n")).unwrap();

        let found = pending_for_session_in_root(&sb_projects, Some(&sb_home), "conv-sb")
            .expect("phải đọc được plan trong HOME sandbox");
        assert_eq!(found.kind, KIND_PLAN);
        assert!(found.plan.contains("bước sandbox"));
        assert!(!found.plan.contains("Main plan"));

        // Nếu file plan thiếu trong sandbox: KHÔNG rơi về file của Main
        std::fs::remove_file(&sb_plan).unwrap();
        assert!(scan_pending_in_home(&transcript, "conv-sb", Some(&sb_home)).is_none());

        // Đường dẫn chứa traversal (`..`) bị từ chối
        let evil = PathBuf::from("/home/u/.claude/plans/../../etc/passwd.md");
        assert!(resolve_plan_path(&evil, Some(&sb_home)).is_none());

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn ask_user_question_pending_and_response_work_in_sandbox_root() {
        let base = std::env::temp_dir().join(format!(
            "muop-claude-q-ask-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let sb_home = base.join("sb-home");
        let sb_projects = sb_home.join(".claude/projects");
        let transcript = sb_projects.join("proj").join("conv-ask.jsonl");
        std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
        let rows = [
            user_text("normal", "hỏi tôi đi"),
            serde_json::json!({
                "type": "assistant",
                "timestamp": "2026-12-28T10:00:00Z",
                "message": {
                    "role": "assistant",
                    "content": [{
                        "type": "tool_use",
                        "id": "toolu_ask1",
                        "name": "AskUserQuestion",
                        "input": {
                            "questions": [{
                                "question": "Chọn môi trường?",
                                "header": "Env",
                                "multiSelect": false,
                                "options": [{"label": "Dev", "description": "Thử nghiệm"}]
                            }]
                        }
                    }]
                }
            })
            .to_string(),
            serde_json::json!({
                "type": "user",
                "timestamp": "2026-12-28T10:00:01Z",
                "message": {
                    "role": "user",
                    "content": [{
                        "type": "tool_result",
                        "tool_use_id": "toolu_ask1",
                        "is_error": true,
                        "content": "Answer questions? (waiting)"
                    }]
                }
            })
            .to_string(),
        ];
        std::fs::write(&transcript, rows.join("\n")).unwrap();

        let pending = pending_for_session_in_root(&sb_projects, Some(&sb_home), "conv-ask")
            .expect("AskUserQuestion phải đang chờ");
        assert_eq!(pending.kind, KIND_QUESTION);
        assert_eq!(pending.questions.len(), 1);
        assert_eq!(pending.questions[0].question, "Chọn môi trường?");

        let req = ClaudeInteractionResponse {
            conversation_id: "conv-ask".into(),
            tool_use_id: "toolu_ask1".into(),
            project_path: "/work/proj".into(),
            model: "claude-cli:claude-sonnet-5-5@sb-111122223333".into(),
            answers: vec![ClaudeQuestionAnswer {
                question: "Chọn môi trường?".into(),
                answer: "Dev".into(),
            }],
            decision: String::new(),
            feedback: String::new(),
        };
        let prompt = build_response_prompt(&pending, &req).expect("response prompt");
        assert!(prompt.contains("Chọn môi trường?"));
        assert!(prompt.contains("Dev"));

        let _ = std::fs::remove_dir_all(&base);
    }
}
