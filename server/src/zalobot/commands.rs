//! Lệnh trong chat riêng với bot:
//! - `/dir`: liệt kê các thư mục project trong thư mục project đã chọn trên máy chủ (đánh số từ 1).
//! - `/s <số | tên>`: chọn project cho các lượt sau. Nếu danh sách gần nhất là `/l` thì số là
//!   chọn conversation trong danh sách đó; tên luôn là chọn project.
//! - `/l`: liệt kê các conversation của project đang chọn (đánh số từ 1).
//! - `/new`: bắt đầu một conversation mới cho tin nhắn tiếp theo.
//! - `/m`: liệt kê nhóm model; `/s <số>` chọn nhóm, rồi `/s <số>` chọn mức suy nghĩ và lưu model.
//! - `/next` (`/n`), `/prev` (`/p`): chuyển trang của danh sách gần nhất (mỗi trang tối đa 10 mục).
//! - `/h`: danh sách lệnh, kèm thư mục và conversation đang chọn.
//!
//! Chưa chọn project thì lượt chat làm việc trong thư mục `ZaloBot_<id>` của chat đó.
//! Mỗi câu trả lời của bot có dạng:
//! ```text
//! [Tên Project]
//! nội dung
//! @Tên model - Mức suy nghĩ
//! ```

use super::html::{b, esc, i, line, notice};
use crate::chat::provider::{qualify_account, split_account};
use crate::chat::{CLAUDE_PREFIX, CODEX_PREFIX};
use crate::scanner::{SandboxCliModel, SandboxCliModels};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::Path;

/// Mức suy nghĩ của model, từ thấp đến cao (khớp với id model `...-<mức>`)
const EFFORT_LEVELS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

/// Số conversation tối đa lấy cho `/l`
pub const LIST_MAX_CONVERSATIONS: usize = 30;

/// Số mục tối đa trong một tin danh sách; phần còn lại xem bằng `/next` và `/prev`
pub const PAGE_SIZE: usize = 10;

/// Số trang của danh sách `len` mục (luôn ít nhất 1)
pub fn page_count(len: usize) -> usize {
    len.div_ceil(PAGE_SIZE).max(1)
}

/// Trang hợp lệ (từ 1 đến số trang) của danh sách `len` mục
pub fn clamp_page(page: usize, len: usize) -> usize {
    page.clamp(1, page_count(len))
}

/// Chỉ số (từ 0) của các mục thuộc trang `page` (từ 1)
pub fn page_range(len: usize, page: usize) -> std::ops::Range<usize> {
    let start = (clamp_page(page, len) - 1) * PAGE_SIZE;
    start..(start + PAGE_SIZE).min(len)
}

/// Dòng chỉ dẫn trang; không có khi danh sách chỉ một trang
fn page_footer(page: usize, len: usize) -> Option<String> {
    let total = page_count(len);
    (total > 1).then(|| {
        line(&i(&format!(
            "Trang {}/{total} · /n trang sau, /p trang trước",
            clamp_page(page, len)
        )))
    })
}

/// Lệnh người dùng gửi trong chat riêng
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Dir,
    /// Đối số sau `/s` (số hoặc tên), có thể rỗng
    Select(String),
    List,
    /// `/m`: liệt kê nhóm model; `/s <số>` chọn nhóm rồi mức suy nghĩ
    Model,
    New,
    /// `/next`: trang sau của danh sách gần nhất
    Next,
    /// `/prev`: trang trước của danh sách gần nhất
    Prev,
    Help,
}

/// Một conversation trong danh sách `/l`
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConvEntry {
    pub id: String,
    pub title: String,
}

/// Một model trong danh sách `/m`
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelEntry {
    pub id: String,
    pub label: String,
}

/// Nhận diện lệnh từ nội dung tin nhắn. `/dir@ten_bot` cũng được chấp nhận.
pub fn parse(text: &str) -> Option<Command> {
    let trimmed = text.trim();
    let (head, arg) = match trimmed.split_once(char::is_whitespace) {
        Some((h, a)) => (h, a.trim()),
        None => (trimmed, ""),
    };
    let head = head.split('@').next().unwrap_or("").to_lowercase();
    match head.as_str() {
        "/dir" | "/d" => Some(Command::Dir),
        "/s" | "/select" => Some(Command::Select(arg.to_string())),
        "/l" | "/list" => Some(Command::List),
        "/m" | "/model" => Some(Command::Model),
        "/new" => Some(Command::New),
        "/next" | "/n" => Some(Command::Next),
        "/prev" | "/p" => Some(Command::Prev),
        "/h" | "/help" => Some(Command::Help),
        _ => None,
    }
}

/// Thư mục hiển thị trong danh sách project: bỏ thư mục ẩn và thư mục do bot tạo (`ZaloBot_*`)
pub fn is_project_name(name: &str) -> bool {
    !name.is_empty() && !name.starts_with('.') && !name.starts_with("ZaloBot_")
}

/// Các thư mục project trực tiếp trong `root`, sắp theo tên (không phân biệt hoa thường)
pub fn list_project_names(root: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(root)
        .map(|entries| {
            entries
                .filter_map(|e| e.ok())
                .filter(|e| e.path().is_dir())
                .filter_map(|e| e.file_name().into_string().ok())
                .filter(|n| is_project_name(n))
                .collect()
        })
        .unwrap_or_default();
    names.sort_by_key(|n| n.to_lowercase());
    names
}

/// Nội dung trả lời của `/dir`, trang `page` (từ 1). `selected` là tên project đang chọn (rỗng = chưa chọn).
pub fn format_list(
    names: &[String],
    selected: &str,
    root: &str,
    default_folder: &str,
    page: usize,
) -> String {
    if names.is_empty() {
        return notice(&format!("Chưa có thư mục project nào trong {root}."));
    }
    let page = clamp_page(page, names.len());
    let mut lines = vec![
        line(&b("📂 Danh sách project")),
        line(&i("Chọn bằng /s số hoặc tên")),
    ];
    for idx in page_range(names.len(), page) {
        let name = &names[idx];
        if !selected.is_empty() && name == selected {
            lines.push(line(&format!("✅ {}. {}", idx + 1, b(name))));
        } else {
            lines.push(line(&format!("{}. {}", idx + 1, esc(name))));
        }
    }
    lines.extend(page_footer(page, names.len()));
    let current = if selected.is_empty() {
        format!("chưa chọn, đang làm việc trong {default_folder}")
    } else {
        selected.to_string()
    };
    lines.push(line(&format!("📍 Đang chọn: {}", b(&current))));
    lines.join("\n")
}

/// Chọn project theo đối số của `/s`.
/// - Số: chỉ số trong danh sách của `/dir` gần nhất (`stored`), bắt đầu từ 1.
/// - Tên: thư mục có tên trùng (không phân biệt hoa thường) trong `available`.
pub fn resolve_select(
    arg: &str,
    stored: &[String],
    available: &[String],
) -> Result<String, String> {
    let arg = arg.trim();
    if arg.is_empty() {
        return Err("Cú pháp: /s <số hoặc tên project>. Gõ /dir để xem danh sách.".to_string());
    }
    if let Ok(n) = arg.parse::<usize>() {
        if stored.is_empty() {
            return Err("Chưa có danh sách project. Gõ /dir trước.".to_string());
        }
        if n == 0 || n > stored.len() {
            return Err(format!(
                "Số {n} không có trong danh sách (từ 1 đến {}). Gõ /dir để cập nhật.",
                stored.len()
            ));
        }
        let name = &stored[n - 1];
        return available
            .iter()
            .find(|a| *a == name)
            .cloned()
            .ok_or_else(|| {
                "Project này không còn tồn tại. Gõ /dir để cập nhật danh sách.".to_string()
            });
    }
    available
        .iter()
        .find(|a| a.to_lowercase() == arg.to_lowercase())
        .cloned()
        .ok_or_else(|| format!("Không tìm thấy project \"{arg}\". Gõ /dir để xem danh sách."))
}

/// Nội dung trả lời của `/l`, trang `page` (từ 1). Conversation đánh số theo thứ tự hiện tại (mới nhất trước).
/// `selected_id` là conversation đang chọn (rỗng = chưa chọn), được đánh dấu trong danh sách.
pub fn format_conversations(
    entries: &[ConvEntry],
    selected_id: &str,
    project: &str,
    page: usize,
) -> String {
    if entries.is_empty() {
        return notice(&format!(
            "Project {project} chưa có cuộc trò chuyện nào. Gửi tin để bắt đầu, hoặc /new để tạo mới."
        ));
    }
    let page = clamp_page(page, entries.len());
    let mut lines = vec![
        line(&b("💬 Cuộc trò chuyện")),
        line(&i(&format!("Project {project} · chọn bằng /s số"))),
    ];
    for idx in page_range(entries.len(), page) {
        let e = &entries[idx];
        let title = title_or_default(&e.title);
        if !selected_id.is_empty() && e.id == selected_id {
            lines.push(line(&format!(
                "✅ {}. {} <i>(đang chọn)</i>",
                idx + 1,
                b(&title)
            )));
        } else {
            lines.push(line(&format!("{}. {}", idx + 1, esc(&title))));
        }
    }
    lines.extend(page_footer(page, entries.len()));
    lines.join("\n")
}

/// Chọn conversation theo số trong danh sách `/l` gần nhất (bắt đầu từ 1)
pub fn resolve_conversation(arg: &str, stored: &[ConvEntry]) -> Result<ConvEntry, String> {
    let arg = arg.trim();
    if arg.is_empty() {
        return Err("Cú pháp: /s <số>. Gõ /l để xem danh sách cuộc trò chuyện.".to_string());
    }
    let Ok(n) = arg.parse::<usize>() else {
        return Err("Sau /l, /s chỉ nhận số trong danh sách. Gõ /l để cập nhật.".to_string());
    };
    if stored.is_empty() {
        return Err("Chưa có danh sách cuộc trò chuyện. Gõ /l trước.".to_string());
    }
    if n == 0 || n > stored.len() {
        return Err(format!(
            "Số {n} không có trong danh sách (từ 1 đến {}). Gõ /l để cập nhật.",
            stored.len()
        ));
    }
    Ok(stored[n - 1].clone())
}

/// Tiêu đề hiển thị của conversation; rỗng thì ghi chú chung
pub fn title_or_default(title: &str) -> String {
    let t = title.trim();
    if t.is_empty() {
        "(chưa có tiêu đề)".to_string()
    } else {
        t.to_string()
    }
}

/// Nội dung `/h`: danh sách lệnh, cuối cùng là thư mục và conversation đang chọn.
/// `folder` và `conversation` là nhãn đã định dạng sẵn.
pub fn format_help(folder: &str, conversation: &str) -> String {
    // Mỗi dòng: lệnh đầy đủ (đậm) rồi rút gọn trong ngoặc, cùng một kiểu cho mọi lệnh
    let cmds = [
        ("/dir", "/d", "liệt kê project"),
        ("/select", "/s", "chọn project, cuộc trò chuyện hoặc model"),
        ("/list", "/l", "liệt kê cuộc trò chuyện của project"),
        ("/model", "/m", "liệt kê nhóm model"),
        ("/next", "/n", "trang sau của danh sách"),
        ("/prev", "/p", "trang trước của danh sách"),
        ("/new", "", "bắt đầu cuộc trò chuyện mới"),
        ("/help", "/h", "xem hướng dẫn này"),
    ];
    let mut lines = vec![line(&b("📖 Các lệnh"))];
    for (cmd, alias, desc) in cmds {
        let name = if alias.is_empty() {
            b(cmd)
        } else {
            format!("{} <i>({})</i>", b(cmd), esc(alias))
        };
        lines.push(line(&format!("• {name} – {}", esc(desc))));
    }
    lines.push(line(&format!("📁 Thư mục: {}", b(folder))));
    lines.push(line(&format!("💬 Cuộc trò chuyện: {}", b(conversation))));
    lines.join("\n")
}

/// Nội dung `/m`: các nhóm model (không kể mức suy nghĩ), trang `page`. Nhóm đang dùng được đánh dấu.
pub fn format_model_groups(groups: &[ModelEntry], current: &str, page: usize) -> String {
    if groups.is_empty() {
        return notice("Chưa có model nào. Kiểm tra agy hoặc Claude CLI đã đăng nhập.");
    }
    let page = clamp_page(page, groups.len());
    let current_base = split_effort(current).0;
    let mut lines = vec![
        line(&b("🤖 Nhóm model")),
        line(&i("Chọn nhóm bằng /s số, rồi /s số để chọn mức suy nghĩ")),
    ];
    for idx in page_range(groups.len(), page) {
        let g = &groups[idx];
        let now = !current.is_empty() && g.id == current_base;
        let prefix = if now { "✅ " } else { "" };
        lines.push(line(&format!("{prefix}{}. {}", idx + 1, b(&g.label))));
    }
    lines.extend(page_footer(page, groups.len()));
    lines.join("\n")
}

/// Nội dung sau khi chọn nhóm model: các mức suy nghĩ của nhóm, trang `page`. Mức đang dùng được đánh dấu.
pub fn format_model_efforts(efforts: &[ModelEntry], current: &str, page: usize) -> String {
    if efforts.is_empty() {
        return notice("Model này chưa có mức suy nghĩ nào. Gõ /m để chọn lại.");
    }
    let page = clamp_page(page, efforts.len());
    let labels: HashMap<String, String> = efforts
        .iter()
        .map(|e| (e.id.clone(), e.label.clone()))
        .collect();
    let mut lines = vec![
        line(&b(&format!("🤖 {}", effort_group_name(efforts)))),
        line(&i("Chọn mức suy nghĩ bằng /s số")),
    ];
    for idx in page_range(efforts.len(), page) {
        let e = &efforts[idx];
        let (_, mood) = model_parts(&e.id, &labels);
        let now = !current.is_empty() && e.id == current;
        let prefix = if now { "✅ " } else { "" };
        lines.push(line(&format!("{prefix}{}. {}", idx + 1, esc(&mood))));
    }
    lines.extend(page_footer(page, efforts.len()));
    lines.join("\n")
}

/// Tên nhóm model của một danh sách mức suy nghĩ (lấy từ model đầu tiên)
pub fn effort_group_name(efforts: &[ModelEntry]) -> String {
    let labels: HashMap<String, String> = efforts
        .iter()
        .map(|e| (e.id.clone(), e.label.clone()))
        .collect();
    efforts
        .first()
        .map(|e| model_parts(&e.id, &labels).0)
        .unwrap_or_default()
}

/// Gom các model theo nhóm (bỏ mức suy nghĩ), giữ thứ tự xuất hiện. Nhãn nhóm là tên model.
pub fn model_groups(all: &[ModelEntry]) -> Vec<ModelEntry> {
    let labels: HashMap<String, String> = all
        .iter()
        .map(|e| (e.id.clone(), e.label.clone()))
        .collect();
    let mut seen: HashSet<String> = HashSet::new();
    let mut groups = Vec::new();
    for e in all {
        let (base, _) = split_effort(&e.id);
        if !seen.insert(base.clone()) {
            continue;
        }
        let (name, _) = model_parts(&e.id, &labels);
        groups.push(ModelEntry {
            id: base,
            label: name,
        });
    }
    groups
}

/// Các model của một nhóm (cùng id gốc), giữ thứ tự
pub fn model_efforts(all: &[ModelEntry], base: &str) -> Vec<ModelEntry> {
    all.iter()
        .filter(|e| split_effort(&e.id).0 == base)
        .cloned()
        .collect()
}

/// `true` nếu id model có mức suy nghĩ đính kèm (`...-high`)
pub fn has_effort(id: &str) -> bool {
    split_effort(id).1.is_some()
}

/// Tên và mức suy nghĩ để hiển thị: `Gemini 4 Hydrogen · High`
pub fn model_title(entry: &ModelEntry) -> String {
    let labels = HashMap::from([(entry.id.clone(), entry.label.clone())]);
    let (name, mood) = model_parts(&entry.id, &labels);
    format!("{name} · {mood}")
}

/// Chọn model theo số trong danh sách `/m` gần nhất (bắt đầu từ 1)
pub fn resolve_model_choice(arg: &str, stored: &[ModelEntry]) -> Result<ModelEntry, String> {
    let arg = arg.trim();
    if arg.is_empty() {
        return Err("Cú pháp: /s <số>. Gõ /m để xem danh sách model.".to_string());
    }
    let Ok(n) = arg.parse::<usize>() else {
        return Err("Sau /m, /s chỉ nhận số trong danh sách. Gõ /m để cập nhật.".to_string());
    };
    if stored.is_empty() {
        return Err("Chưa có danh sách model. Gõ /m trước.".to_string());
    }
    if n == 0 || n > stored.len() {
        return Err(format!(
            "Số {n} không có trong danh sách (từ 1 đến {}). Gõ /m để cập nhật.",
            stored.len()
        ));
    }
    Ok(stored[n - 1].clone())
}

/// Tách mức suy nghĩ khỏi id model: `claude-cli:claude-sonnet-5-5-low` → (`claude-cli:claude-sonnet-5-5`, `low`).
/// Hậu tố tài khoản sandbox giữ trong phần gốc: `codex:gpt-6-high@sb-1` → (`codex:gpt-6@sb-1`, `high`).
pub fn split_effort(model: &str) -> (String, Option<&'static str>) {
    let (plain, account) = split_account(model);
    let (base, effort) = strip_effort(plain);
    (qualify_account(base, account), effort)
}

/// Tách mức suy nghĩ khỏi id model không có hậu tố tài khoản
fn strip_effort(model: &str) -> (&str, Option<&'static str>) {
    let codex_only = ["none", "minimal"];
    let codex = model.starts_with("codex:");
    for level in EFFORT_LEVELS
        .into_iter()
        .chain(codex_only.into_iter().filter(|_| codex))
    {
        if let Some(base) = model.strip_suffix(&format!("-{level}")) {
            return (base, Some(level));
        }
    }
    (model, None)
}

/// Bỏ phần "(Mức)" cuối nhãn server, ví dụ `Gemini 4 Hydrogen (High)` → `Gemini 4 Hydrogen`
fn strip_effort_label(label: &str) -> &str {
    if let Some(open) = label.rfind(" (") {
        if let Some(inside) = label[open + 2..].strip_suffix(')') {
            let inside = inside.to_lowercase();
            if EFFORT_LEVELS.contains(&inside.as_str())
                || matches!(inside.as_str(), "none" | "minimal")
            {
                return label[..open].trim();
            }
        }
    }
    label.trim()
}

/// Nhãn mức suy nghĩ để hiển thị: `low` → `Low`, `xhigh` → `XHigh`
fn effort_display(level: &str) -> String {
    if level == "xhigh" {
        return "XHigh".to_string();
    }
    let mut chars = level.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}

/// Dòng cuối của câu trả lời: `@Tên model - Mức suy nghĩ`.
/// `labels` là nhãn model của server (khóa là id đầy đủ, có mức); thiếu nhãn thì dùng id không có tiền tố.
pub fn model_footer(model: &str, labels: &HashMap<String, String>) -> String {
    let (name, mood) = model_parts(model, labels);
    line(&i(&format!("@{name} - {mood}")))
}

/// Tên model và mức suy nghĩ để hiển thị: `(Gemini 4 Hydrogen, High)`
pub fn model_parts(model: &str, labels: &HashMap<String, String>) -> (String, String) {
    let (base, effort) = split_effort(model);
    let label = labels.get(model).filter(|l| !l.trim().is_empty());
    let (plain, account) = split_account(&base);
    let name = match label {
        // Model của tài khoản sandbox: nhãn đã ghép `· Claude|Codex · <tên tài khoản>`, dùng nguyên
        Some(label) if account.is_some() => strip_effort_label(label).to_string(),
        _ => {
            if let Some(slug) = plain.strip_prefix("codex:") {
                crate::scanner::codex_display_name(
                    slug,
                    label.map_or("", |l| strip_effort_label(l)),
                )
            } else {
                match label {
                    Some(label) => strip_effort_label(label).to_string(),
                    None => plain.rsplit(':').next().unwrap_or(plain).to_string(),
                }
            }
        }
    };
    let mood = match effort {
        Some(level) => effort_display(level),
        None => "Mặc định".to_string(),
    };
    (name, mood)
}

/// Tên provider hiển thị của model Claude/Codex (`None` với provider khác)
fn provider_kind(id: &str) -> Option<&'static str> {
    if id.starts_with(CLAUDE_PREFIX) {
        Some("Claude")
    } else if id.starts_with(CODEX_PREFIX) {
        Some("Codex")
    } else {
        None
    }
}

/// Mục `/m` cho model Claude/Codex của các tài khoản sandbox đã đăng nhập: id có hậu tố `@<tài khoản>`,
/// nhãn `<tên model> · Claude|Codex · <tên tài khoản>`. Tài khoản có id không hợp lệ bị bỏ
/// (nếu không sẽ rơi về Main khi gửi lượt).
pub fn sandbox_model_entries(groups: &[SandboxCliModels]) -> Vec<ModelEntry> {
    let mut out = Vec::new();
    for group in groups {
        // `main` là hợp lệ về cú pháp nhưng là tài khoản chính: mục của nó trùng model Main, bỏ qua
        if group.account_id == "main" || crate::cli_sandbox::validate_id(&group.account_id).is_err()
        {
            continue;
        }
        let account_label = match group.label.trim() {
            "" => group.account_id.as_str(),
            label => label,
        };
        for model in &group.models {
            let Some(kind) = provider_kind(&model.id) else {
                continue;
            };
            let name = strip_effort_label(&model.label);
            let name = if name.is_empty() {
                strip_effort(&model.id).0.rsplit(':').next().unwrap_or("")
            } else {
                name
            };
            out.push(ModelEntry {
                id: qualify_account(&model.id, Some(&group.account_id)),
                label: format!("{name} · {kind} · {account_label}"),
            });
        }
    }
    out
}

/// Model Claude/Codex của tài khoản sandbox hiện có (chỉ đọc cache của scanner, không chặn)
pub fn sandbox_entries_now() -> Vec<ModelEntry> {
    let groups = [
        crate::scanner::claude_sandbox_models(),
        crate::scanner::codex_sandbox_models(),
    ]
    .concat();
    sandbox_model_entries(&groups)
}

/// Bảng nhãn cho `model_parts`/`model_footer`: nhãn của scanner cộng nhãn các model sandbox
/// (khóa là id có hậu tố tài khoản, đúng id lượt dùng)
pub fn labels_with(
    mut labels: HashMap<String, String>,
    sandbox: &[ModelEntry],
) -> HashMap<String, String> {
    labels.extend(sandbox.iter().map(|e| (e.id.clone(), e.label.clone())));
    labels
}

#[cfg(test)]
mod sandbox_model_tests {
    use super::*;

    fn group(account: &str, label: &str, models: &[(&str, &str)]) -> SandboxCliModels {
        SandboxCliModels {
            account_id: account.into(),
            label: label.into(),
            models: models
                .iter()
                .map(|(id, label)| SandboxCliModel {
                    id: (*id).into(),
                    label: (*label).into(),
                })
                .collect(),
        }
    }

    #[test]
    fn split_effort_keeps_account_in_base() {
        assert_eq!(
            split_effort("claude-cli:claude-sonnet-5-5-high@sb-1"),
            (
                "claude-cli:claude-sonnet-5-5@sb-1".to_string(),
                Some("high")
            )
        );
        assert_eq!(
            split_effort("codex:gpt-6-sol-none@sb-1"),
            ("codex:gpt-6-sol@sb-1".to_string(), Some("none"))
        );
        assert_eq!(
            split_effort("claude-cli:claude-opus@main"),
            ("claude-cli:claude-opus".to_string(), None)
        );
    }

    #[test]
    fn sandbox_entries_use_account_suffix_and_label() {
        let groups = [group(
            "sb-1",
            "Tài khoản A",
            &[
                (
                    "claude-cli:claude-sonnet-5-5-high",
                    "Claude Sonnet 5.5 (High)",
                ),
                ("codex:gpt-6-sol-low", "GPT-6 Sol (Low)"),
            ],
        )];
        let entries = sandbox_model_entries(&groups);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].id, "claude-cli:claude-sonnet-5-5-high@sb-1");
        assert_eq!(entries[0].label, "Claude Sonnet 5.5 · Claude · Tài khoản A");
        assert_eq!(entries[1].id, "codex:gpt-6-sol-low@sb-1");
        assert_eq!(entries[1].label, "GPT-6 Sol · Codex · Tài khoản A");
    }

    #[test]
    fn sandbox_entries_skip_invalid_accounts_and_empty_labels_fall_back() {
        let groups = [
            group("main", "Main", &[("claude-cli:claude-opus", "Opus")]),
            group("../bad", "Xấu", &[("claude-cli:claude-opus", "Opus")]),
            group("sb-2", "", &[("claude-cli:claude-opus-high", "")]),
        ];
        let entries = sandbox_model_entries(&groups);
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].id, "claude-cli:claude-opus-high@sb-2");
        assert_eq!(entries[0].label, "claude-opus · Claude · sb-2");
    }

    #[test]
    fn sandbox_models_group_by_account_and_effort() {
        let groups = [
            group(
                "sb-1",
                "A",
                &[
                    ("claude-cli:claude-opus-low", "Opus (Low)"),
                    ("claude-cli:claude-opus-high", "Opus (High)"),
                ],
            ),
            group(
                "sb-2",
                "B",
                &[("claude-cli:claude-opus-high", "Opus (High)")],
            ),
        ];
        let all = sandbox_model_entries(&groups);
        let grouped = model_groups(&all);
        assert_eq!(grouped.len(), 2, "{grouped:?}");
        assert_eq!(grouped[0].id, "claude-cli:claude-opus@sb-1");
        assert_eq!(grouped[0].label, "Opus · Claude · A");
        assert_eq!(grouped[1].id, "claude-cli:claude-opus@sb-2");
        assert_eq!(model_efforts(&all, &grouped[0].id).len(), 2);
    }

    #[test]
    fn footer_names_sandbox_model_with_its_account() {
        let all = sandbox_model_entries(&[group(
            "sb-1",
            "Tài khoản A",
            &[("codex:gpt-6-sol-high", "GPT-6 Sol (High)")],
        )]);
        let labels = labels_with(HashMap::new(), &all);
        assert_eq!(
            model_parts("codex:gpt-6-sol-high@sb-1", &labels),
            (
                "GPT-6 Sol · Codex · Tài khoản A".to_string(),
                "High".to_string()
            )
        );
        // Không có nhãn: lấy tên từ id, bỏ hậu tố tài khoản và mức
        assert_eq!(
            model_parts("claude-cli:claude-opus-low@sb-1", &HashMap::new()),
            ("claude-opus".to_string(), "Low".to_string())
        );
    }
}

/// Ghép câu trả lời theo định dạng: `[Tên Project]`, nội dung, `@Tên model - Mức suy nghĩ`
/// Ghép câu trả lời: tiêu đề `[Tên Project]`, nội dung (đã là HTML), dòng `@Tên model - Mức suy nghĩ`
pub fn format_reply(project_name: &str, body_html: &str, footer_html: &str) -> String {
    [
        line(&b(&format!("[{project_name}]"))),
        body_html.trim_end().to_string(),
        footer_html.to_string(),
    ]
    .join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_commands_and_ignores_other_text() {
        assert_eq!(parse("/dir"), Some(Command::Dir));
        assert_eq!(parse("  /DIR  "), Some(Command::Dir));
        assert_eq!(parse("/dir@MuopBot"), Some(Command::Dir));
        assert_eq!(parse("/s 2"), Some(Command::Select("2".into())));
        assert_eq!(
            parse("/s muop-agent"),
            Some(Command::Select("muop-agent".into()))
        );
        assert_eq!(parse("/s"), Some(Command::Select(String::new())));
        assert_eq!(parse("làm tiếp /dir"), None);
        assert_eq!(parse("/dirx"), None);
        // /start đã đổi thành /dir: không còn nhận
        assert_eq!(parse("/start"), None);
        // Dạng rút gọn và dạng đầy đủ đều được nhận
        assert_eq!(parse("/d"), Some(Command::Dir));
        assert_eq!(parse("/dir"), Some(Command::Dir));
        assert_eq!(parse("/s 2"), Some(Command::Select("2".into())));
        assert_eq!(parse("/select 2"), Some(Command::Select("2".into())));
        assert_eq!(parse("/l"), Some(Command::List));
        assert_eq!(parse("/list"), Some(Command::List));
        assert_eq!(parse("/h"), Some(Command::Help));
        assert_eq!(parse("/help"), Some(Command::Help));
    }

    #[test]
    fn project_names_skip_hidden_and_bot_folders() {
        assert!(is_project_name("muop-agent"));
        assert!(!is_project_name(".git"));
        assert!(!is_project_name("ZaloBot_123"));
    }

    #[test]
    fn list_is_numbered_and_shows_selection() {
        let names = vec!["alpha".to_string(), "beta".to_string()];
        let text = format_list(&names, "", "/root", "ZaloBot_1", 1);
        assert!(text.starts_with("<div><b>📂 Danh sách project</b></div>"));
        assert!(text.contains("<div>1. alpha</div>\n<div>2. beta</div>"));
        assert!(text.contains("<b>chưa chọn, đang làm việc trong ZaloBot_1</b>"));
        let text = format_list(&names, "beta", "/root", "ZaloBot_1", 1);
        assert!(text.contains("<div>✅ 2. <b>beta</b></div>"));
        assert!(text.contains("Đang chọn: <b>beta</b>"));
        assert!(format_list(&[], "", "/root", "ZaloBot_1", 1).contains("Chưa có thư mục project"));
    }

    #[test]
    fn select_by_number_uses_last_listing() {
        let stored = vec!["alpha".to_string(), "beta".to_string()];
        let available = stored.clone();
        assert_eq!(
            resolve_select("2", &stored, &available).as_deref(),
            Ok("beta")
        );
        assert!(resolve_select("3", &stored, &available).is_err());
        assert!(resolve_select("0", &stored, &available).is_err());
        assert!(resolve_select("1", &[], &available).is_err());
        // Thư mục đã biến mất sau khi /dir
        assert!(resolve_select("1", &stored, &["beta".to_string()]).is_err());
    }

    #[test]
    fn select_by_name_is_case_insensitive_and_exact() {
        let available = vec!["muop-agent".to_string(), "hackintosh".to_string()];
        assert_eq!(
            resolve_select("MUOP-AGENT", &[], &available).as_deref(),
            Ok("muop-agent")
        );
        assert!(resolve_select("muop", &[], &available).is_err());
        assert!(resolve_select("", &[], &available).is_err());
    }

    #[test]
    fn footer_uses_label_and_effort() {
        let mut labels = HashMap::new();
        labels.insert(
            "agy:gemini-4-hydrogen-high".to_string(),
            "Gemini 4 Hydrogen (High)".to_string(),
        );
        assert_eq!(
            model_footer("agy:gemini-4-hydrogen-high", &labels),
            "<div><i>@Gemini 4 Hydrogen - High</i></div>"
        );
        assert_eq!(
            model_footer("claude-cli:claude-sonnet-5-5-xhigh", &HashMap::new()),
            "<div><i>@claude-sonnet-5-5 - XHigh</i></div>"
        );
        assert_eq!(
            model_footer("claude-cli:claude-sonnet-5-5", &HashMap::new()),
            "<div><i>@claude-sonnet-5-5 - Mặc định</i></div>"
        );
    }

    #[test]
    fn parses_model_command_and_alias() {
        assert_eq!(parse("/m"), Some(Command::Model));
        assert_eq!(parse("/model"), Some(Command::Model));
    }

    #[test]
    fn model_groups_collapse_effort_levels() {
        let all = vec![
            ModelEntry {
                id: "agy:gemini-4-hydrogen-high".into(),
                label: "Gemini 4 Hydrogen (High)".into(),
            },
            ModelEntry {
                id: "agy:gemini-4-hydrogen-low".into(),
                label: "Gemini 4 Hydrogen (Low)".into(),
            },
            ModelEntry {
                id: "claude-cli:claude-haiku-5-5-low".into(),
                label: "Claude Haiku 5.5".into(),
            },
        ];
        let groups = model_groups(&all);
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0].id, "agy:gemini-4-hydrogen");
        assert_eq!(groups[0].label, "Gemini 4 Hydrogen");
        let text = format_model_groups(&groups, "claude-cli:claude-haiku-5-5-low", 1);
        assert!(text.contains("<div>1. <b>Gemini 4 Hydrogen</b></div>"));
        assert!(text.contains("<div>✅ 2. <b>Claude Haiku 5.5</b></div>"));
        assert!(format_model_groups(&[], "", 1).contains("Chưa có model nào"));
    }

    #[test]
    fn efforts_of_group_mark_current() {
        let all = vec![
            ModelEntry {
                id: "agy:gemini-4-hydrogen-high".into(),
                label: "Gemini 4 Hydrogen (High)".into(),
            },
            ModelEntry {
                id: "agy:gemini-4-hydrogen-low".into(),
                label: "Gemini 4 Hydrogen (Low)".into(),
            },
        ];
        let efforts = model_efforts(&all, "agy:gemini-4-hydrogen");
        assert_eq!(efforts.len(), 2);
        assert!(has_effort(&efforts[0].id));
        assert!(!has_effort("claude-cli:claude-haiku-5-5"));
        let text = format_model_efforts(&efforts, "agy:gemini-4-hydrogen-low", 1);
        assert!(text.contains("<b>🤖 Gemini 4 Hydrogen</b>"));
        assert!(text.contains("<div>1. High</div>"));
        assert!(text.contains("<div>✅ 2. Low</div>"));
        assert_eq!(model_title(&efforts[0]), "Gemini 4 Hydrogen · High");
    }

    #[test]
    fn select_model_by_number_only() {
        let stored = vec![ModelEntry {
            id: "agy:gemini-4-hydrogen-high".into(),
            label: "G".into(),
        }];
        assert_eq!(
            resolve_model_choice("1", &stored).unwrap().id,
            "agy:gemini-4-hydrogen-high"
        );
        assert!(resolve_model_choice("2", &stored).is_err());
        assert!(resolve_model_choice("gemini", &stored).is_err());
        assert!(resolve_model_choice("1", &[]).is_err());
    }

    #[test]
    fn parses_list_new_help() {
        assert_eq!(parse("/l"), Some(Command::List));
        assert_eq!(parse("/new@MuopBot"), Some(Command::New));
        assert_eq!(parse("/HELP"), Some(Command::Help));
    }

    #[test]
    fn conversation_list_marks_selected_and_numbers_from_one() {
        let entries = vec![
            ConvEntry {
                id: "c1".into(),
                title: "Sửa lỗi".into(),
            },
            ConvEntry {
                id: "c2".into(),
                title: String::new(),
            },
        ];
        let text = format_conversations(&entries, "c2", "muop-agent", 1);
        assert!(text.contains("<div>1. Sửa lỗi</div>"));
        assert!(text.contains("<div>✅ 2. <b>(chưa có tiêu đề)</b> <i>(đang chọn)</i></div>"));
        assert!(format_conversations(&[], "", "muop-agent", 1).contains("chưa có cuộc trò chuyện"));
    }

    #[test]
    fn select_conversation_by_number_only() {
        let stored = vec![
            ConvEntry {
                id: "c1".into(),
                title: "a".into(),
            },
            ConvEntry {
                id: "c2".into(),
                title: "b".into(),
            },
        ];
        assert_eq!(resolve_conversation("2", &stored).unwrap().id, "c2");
        assert!(resolve_conversation("3", &stored).is_err());
        assert!(resolve_conversation("0", &stored).is_err());
        assert!(resolve_conversation("abc", &stored).is_err());
        assert!(resolve_conversation("1", &[]).is_err());
        assert!(resolve_conversation("", &stored).is_err());
    }

    #[test]
    fn help_ends_with_selected_folder_and_conversation() {
        let text = format_help("muop-agent", "Sửa lỗi");
        assert!(text.contains(
            "<div>• <b>/list</b> <i>(/l)</i> – liệt kê cuộc trò chuyện của project</div>"
        ));
        assert!(text.contains(
            "<div>• <b>/select</b> <i>(/s)</i> – chọn project, cuộc trò chuyện hoặc model</div>"
        ));
        assert!(text.contains("<div>• <b>/help</b> <i>(/h)</i> – xem hướng dẫn này</div>"));
        assert!(text.contains("<div>• <b>/new</b> – bắt đầu cuộc trò chuyện mới</div>"));
        assert!(text.ends_with(
            "<div>📁 Thư mục: <b>muop-agent</b></div>\n<div>💬 Cuộc trò chuyện: <b>Sửa lỗi</b></div>"
        ));
    }

    #[test]
    fn reply_has_project_body_and_footer_lines() {
        assert_eq!(
            format_reply(
                "muop-agent",
                "<div>Xin chào</div>",
                "<div><i>@Model - Low</i></div>"
            ),
            "<div><b>[muop-agent]</b></div>\n<div>Xin chào</div>\n<div><i>@Model - Low</i></div>"
        );
    }

    #[test]
    fn parses_page_commands_and_aliases() {
        assert_eq!(parse("/next"), Some(Command::Next));
        assert_eq!(parse("/n"), Some(Command::Next));
        assert_eq!(parse("/prev"), Some(Command::Prev));
        assert_eq!(parse("/p"), Some(Command::Prev));
    }

    #[test]
    fn list_pages_show_ten_items_with_global_numbers() {
        let names: Vec<String> = (1..=25).map(|n| format!("p{n}")).collect();
        let first = format_list(&names, "", "/root", "ZaloBot_1", 1);
        assert!(first.contains("<div>1. p1</div>"));
        assert!(first.contains("<div>10. p10</div>"));
        assert!(!first.contains("p11"));
        assert!(first.contains("Trang 1/3"));
        let last = format_list(&names, "", "/root", "ZaloBot_1", 3);
        assert!(last.contains("<div>21. p21</div>"));
        assert!(last.contains("<div>25. p25</div>"));
        assert!(!last.contains("p20"));
        assert!(last.contains("Trang 3/3"));
        assert!(!format_list(&names[..5], "", "/root", "ZaloBot_1", 1).contains("Trang"));
    }

    #[test]
    fn page_numbers_are_clamped() {
        assert_eq!(clamp_page(0, 25), 1);
        assert_eq!(clamp_page(9, 25), 3);
        assert_eq!(clamp_page(2, 0), 1);
        assert_eq!(page_range(25, 3), 20..25);
        assert_eq!(page_range(0, 1), 0..0);
    }
}
