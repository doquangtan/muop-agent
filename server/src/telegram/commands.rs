//! Lệnh trong chat riêng với bot Telegram. Cú pháp và cách chọn số giống Zalo Bot (xem `zalobot::commands`):
//! `/dir`, `/s`, `/l`, `/m`, `/new`, `/next`, `/prev`, `/help`, và `/start` (hiện hướng dẫn).
//!
//! Phân tích lệnh và các hàm chọn theo số/tên dùng lại từ `zalobot::commands`. Phần hiển thị viết lại bằng
//! HTML của Telegram (không có `<div>`, mỗi dòng cách nhau bằng `\n`).
//!
//! Câu trả lời của bot có dạng:
//! ```text
//! [Tên Project]
//! nội dung
//! @Tên model - Mức suy nghĩ
//! ```

use super::html::{b, esc, i, notice};
use crate::zalobot::commands::{self as zc, Command, ConvEntry, ModelEntry};
use std::collections::HashMap;
use std::path::Path;

/// Nhận diện lệnh. `/start` (lệnh đầu tiên Telegram gửi khi mở chat) được coi là `/help`.
pub fn parse(text: &str) -> Option<Command> {
    let head = text
        .split_whitespace()
        .next()
        .unwrap_or("")
        .split('@')
        .next()
        .unwrap_or("")
        .to_lowercase();
    if head == "/start" {
        return Some(Command::Help);
    }
    zc::parse(text)
}

/// Thư mục hiển thị trong danh sách project: bỏ thư mục ẩn và thư mục do bot tạo (`TelegramBot_*`, `ZaloBot_*`)
pub fn is_project_name(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('.')
        && !name.starts_with("TelegramBot_")
        && !name.starts_with("ZaloBot_")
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

/// Tin danh sách project (`/dir`). Các mục là nút bấm bên dưới nên tin chỉ ghi tiêu đề.
/// `root` chỉ dùng khi chưa có thư mục project nào.
pub fn format_list(names: &[String], root: &str) -> String {
    if names.is_empty() {
        return notice(&format!("Chưa có thư mục project nào trong {root}."));
    }
    b("📂 Danh sách project")
}

/// Tin danh sách cuộc trò chuyện (`/l`) của `project`. Mục là nút bấm bên dưới.
pub fn format_conversations(entries: &[ConvEntry], project: &str) -> String {
    if entries.is_empty() {
        return notice(&format!(
            "Project {project} chưa có cuộc trò chuyện nào. Gửi tin để bắt đầu, hoặc /new để tạo mới."
        ));
    }
    b(&format!("💬 Danh sách cuộc trò chuyện · {project}"))
}

/// Tin danh sách nhóm model (`/m`). Mục là nút bấm bên dưới.
pub fn format_model_groups(groups: &[ModelEntry]) -> String {
    if groups.is_empty() {
        return notice("Chưa có model nào. Kiểm tra agy hoặc Claude CLI đã đăng nhập.");
    }
    b("🤖 Danh sách nhóm model")
}

/// Tin danh sách mức suy nghĩ của một nhóm model. Mục là nút bấm bên dưới.
pub fn format_model_efforts(efforts: &[ModelEntry]) -> String {
    if efforts.is_empty() {
        return notice("Model này chưa có mức suy nghĩ nào. Gõ /m để chọn lại.");
    }
    b(&format!(
        "🤖 Danh sách mức suy nghĩ · {}",
        zc::effort_group_name(efforts)
    ))
}

/// Nội dung `/h`: danh sách lệnh, cuối cùng là thư mục và conversation đang chọn.
/// `folder` và `conversation` là nhãn đã định dạng sẵn (chưa escape).
pub fn format_help(folder: &str, conversation: &str) -> String {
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
    let mut lines = vec![b("📖 Các lệnh")];
    for (cmd, alias, desc) in cmds {
        let name = if alias.is_empty() {
            b(cmd)
        } else {
            format!("{} <i>({})</i>", b(cmd), esc(alias))
        };
        lines.push(format!("• {name} – {}", esc(desc)));
    }
    lines.push(format!("📁 Thư mục: {}", b(folder)));
    lines.push(format!("💬 Cuộc trò chuyện: {}", b(conversation)));
    lines.join("\n")
}

/// Danh sách lệnh slash đăng ký lên Telegram (`setMyCommands`).
/// Giữ các lệnh chính tương ứng `format_help` (không đưa alias trùng lặp vào menu).
pub fn bot_commands() -> Vec<super::api::BotCommand> {
    [
        ("help", "Xem hướng dẫn và trạng thái hiện tại"),
        ("dir", "Liệt kê danh sách project"),
        ("list", "Liệt kê cuộc trò chuyện của project"),
        ("model", "Liệt kê nhóm model"),
        ("new", "Bắt đầu cuộc trò chuyện mới"),
        ("select", "Chọn project, cuộc trò chuyện hoặc model"),
        ("next", "Trang sau của danh sách"),
        ("prev", "Trang trước của danh sách"),
    ]
    .into_iter()
    .map(|(command, description)| super::api::BotCommand {
        command: command.to_string(),
        description: description.to_string(),
    })
    .collect()
}

// ---- Nút bấm (InlineKeyboardMarkup) ----
//
// `callback_data` (tối đa 64 byte):
// - `go:<dir|list|model|new|help>`: menu của tin danh sách hoặc `/h`. Bấm thì SỬA đúng tin đang có nút
//   (nội dung cũ được thay bằng nội dung mới, không gửi thêm tin).
// - `nw:<...>`: menu dưới câu trả lời của agent. Bấm thì gửi tin mới, không đụng tới câu trả lời.
// - `s:<kind>:<số>`, `pg:<kind>:<n|p>`: chọn mục / đổi trang, luôn sửa tin danh sách tại chỗ.
// `kind` là loại danh sách lúc dựng nút; nếu danh sách đã đổi (người dùng gõ /l, /m...) thì nút cũ bị từ chối.

/// Thao tác của một lần bấm nút
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Tap {
    /// `replace`: sửa tin đang có nút; `false`: gửi tin mới
    Go {
        cmd: Command,
        replace: bool,
    },
    Select {
        kind: String,
        number: usize,
    },
    Page {
        kind: String,
        forward: bool,
    },
}

/// Giải mã `callback_data`; `None` nếu không đúng định dạng
pub fn parse_callback(data: &str) -> Option<Tap> {
    let mut it = data.split(':');
    match it.next()? {
        head @ ("go" | "nw") => {
            let cmd = match it.next()? {
                "dir" => Command::Dir,
                "list" => Command::List,
                "model" => Command::Model,
                "new" => Command::New,
                "help" => Command::Help,
                _ => return None,
            };
            Some(Tap::Go {
                cmd,
                replace: head == "go",
            })
        }
        "s" => {
            let kind = it.next()?.to_string();
            let number = it.next()?.parse::<usize>().ok().filter(|n| *n > 0)?;
            Some(Tap::Select { kind, number })
        }
        "pg" => {
            let kind = it.next()?.to_string();
            let forward = match it.next()? {
                "n" => true,
                "p" => false,
                _ => return None,
            };
            Some(Tap::Page { kind, forward })
        }
        _ => None,
    }
}

fn button(text: &str, data: String) -> serde_json::Value {
    let mut t: String = text.chars().take(48).collect();
    if text.chars().count() > 48 {
        t.push('…');
    }
    serde_json::json!({ "text": t, "callback_data": data })
}

/// Nhãn hiện trong các nút menu: project, cuộc trò chuyện và model đang chọn, mỗi cái đã rút gọn
#[derive(Debug, Clone)]
pub struct MenuLabels {
    pub project: String,
    pub conversation: String,
    pub model: String,
}

/// Số ký tự tối đa của mỗi nhãn trong ngoặc
const LABEL_MAX: usize = 10;

/// Rút gọn một nhãn còn tối đa `LABEL_MAX` ký tự (thêm `…` nếu bị cắt); rỗng thì ghi "chưa chọn"
fn short_label(raw: &str) -> String {
    let t = raw.trim();
    if t.is_empty() {
        return "chưa chọn".to_string();
    }
    let mut out: String = t.chars().take(LABEL_MAX).collect();
    if t.chars().count() > LABEL_MAX {
        out.push('…');
    }
    out
}

/// Nhãn các nút menu từ tên project, tiêu đề cuộc trò chuyện và tên model (chuỗi rỗng = chưa chọn)
pub fn menu_labels(project: &str, conversation: &str, model: &str) -> MenuLabels {
    MenuLabels {
        project: short_label(project),
        conversation: short_label(conversation),
        model: short_label(model),
    }
}

/// Các hàng menu. `prefix` là `go` (sửa tin đang bấm) hoặc `nw` (gửi tin mới).
/// Project, Trò chuyện và Model hiện mục đang chọn trong ngoặc; Home quay về `/h`.
fn menu_rows(prefix: &str, l: &MenuLabels) -> Vec<serde_json::Value> {
    vec![
        serde_json::json!([
            button(
                &format!("📂 Project ({})", l.project),
                format!("{prefix}:dir")
            ),
            button(
                &format!("💬 Trò chuyện ({})", l.conversation),
                format!("{prefix}:list")
            )
        ]),
        serde_json::json!([
            button(
                &format!("🤖 Model ({})", l.model),
                format!("{prefix}:model")
            ),
            button("🆕 Mới", format!("{prefix}:new"))
        ]),
        serde_json::json!([button("🏠 Home", format!("{prefix}:help"))]),
    ]
}

/// Bàn phím menu của tin hệ thống (`/h`, thông báo, danh sách): bấm thì sửa đúng tin đó
pub fn menu_keyboard(l: &MenuLabels) -> serde_json::Value {
    serde_json::json!({ "inline_keyboard": menu_rows("go", l) })
}

/// Bàn phím của một danh sách: mỗi mục trong trang là một nút, hàng điều hướng trang, rồi menu.
/// `items` là nhãn và cờ "đang chọn" của TOÀN danh sách; `page` bắt đầu từ 1.
pub fn list_keyboard(
    kind: &str,
    items: &[(String, bool)],
    page: usize,
    labels: &MenuLabels,
) -> serde_json::Value {
    let page = zc::clamp_page(page, items.len());
    let mut rows: Vec<serde_json::Value> = Vec::new();
    let wide = kind == "model_effort";
    let mut pair: Vec<serde_json::Value> = Vec::new();
    for idx in zc::page_range(items.len(), page) {
        let (label, current) = &items[idx];
        let text = format!("{}{}. {label}", if *current { "✅ " } else { "" }, idx + 1);
        let b = button(&text, format!("s:{kind}:{}", idx + 1));
        if wide {
            pair.push(b);
            if pair.len() == 2 {
                rows.push(serde_json::Value::Array(std::mem::take(&mut pair)));
            }
        } else {
            rows.push(serde_json::json!([b]));
        }
    }
    if !pair.is_empty() {
        rows.push(serde_json::Value::Array(pair));
    }
    let total = zc::page_count(items.len());
    if total > 1 {
        let mut nav = Vec::new();
        if page > 1 {
            nav.push(button("◀️ Trước", format!("pg:{kind}:p")));
        }
        nav.push(button(
            &format!("{page}/{total}"),
            format!("pg:{kind}:{}", if page < total { "n" } else { "p" }),
        ));
        if page < total {
            nav.push(button("Sau ▶️", format!("pg:{kind}:n")));
        }
        rows.push(serde_json::Value::Array(nav));
    }
    rows.extend(menu_rows("go", labels));
    serde_json::json!({ "inline_keyboard": rows })
}

/// Dòng cuối của câu trả lời: `@Tên model - Mức suy nghĩ` (HTML in nghiêng)
pub fn model_footer(model: &str, labels: &HashMap<String, String>) -> String {
    let (name, mood) = zc::model_parts(model, labels);
    i(&format!("🧠 {name} - {mood}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn start_is_help_and_commands_accept_bot_suffix() {
        assert_eq!(parse("/start"), Some(Command::Help));
        assert_eq!(parse("/start@MuopBot payload"), Some(Command::Help));
        assert_eq!(parse("/dir@MuopBot"), Some(Command::Dir));
        assert_eq!(parse("/s 2"), Some(Command::Select("2".into())));
        assert_eq!(parse("hello"), None);
    }

    #[test]
    fn callback_data_round_trip() {
        assert_eq!(
            parse_callback("go:model"),
            Some(Tap::Go {
                cmd: Command::Model,
                replace: true
            })
        );
        assert_eq!(
            parse_callback("nw:dir"),
            Some(Tap::Go {
                cmd: Command::Dir,
                replace: false
            })
        );
        assert_eq!(
            parse_callback("s:conversation:12"),
            Some(Tap::Select {
                kind: "conversation".into(),
                number: 12
            })
        );
        assert_eq!(
            parse_callback("pg:project:p"),
            Some(Tap::Page {
                kind: "project".into(),
                forward: false
            })
        );
        assert_eq!(parse_callback("s:project:0"), None);
        assert_eq!(parse_callback("go:rm"), None);
        assert_eq!(parse_callback("x"), None);
    }

    #[test]
    fn list_keyboard_pages_and_marks_current() {
        let items: Vec<(String, bool)> = (0..25).map(|n| (format!("p{n}"), n == 11)).collect();
        let labels = menu_labels("", "", "");
        let kb = list_keyboard("project", &items, 2, &labels);
        let rows = kb["inline_keyboard"].as_array().unwrap();
        assert_eq!(rows[0][0]["text"], "11. p10");
        assert_eq!(rows[1][0]["text"], "✅ 12. p11");
        assert_eq!(rows[1][0]["callback_data"], "s:project:12");
        // 10 mục + hàng trang + 3 hàng menu
        assert_eq!(rows.len(), 14);
        let nav = rows[10].as_array().unwrap();
        assert_eq!(nav[0]["callback_data"], "pg:project:p");
        assert_eq!(nav[2]["callback_data"], "pg:project:n");
        // mọi callback_data ≤ 64 byte
        for r in rows {
            for b in r.as_array().unwrap() {
                assert!(b["callback_data"].as_str().unwrap().len() <= 64);
            }
        }
    }

    #[test]
    fn single_page_has_no_nav_row() {
        let items = vec![("a".to_string(), false)];
        let kb = list_keyboard("model", &items, 1, &menu_labels("", "", ""));
        assert_eq!(kb["inline_keyboard"].as_array().unwrap().len(), 1 + 3);
    }

    #[test]
    fn menu_labels_are_short_and_marked_when_empty() {
        let kb = menu_keyboard(&menu_labels("muop-erp-androidtv", "", ""));
        let rows = kb["inline_keyboard"].as_array().unwrap();
        assert_eq!(rows[0][0]["text"], "📂 Project (muop-erp-a…)");
        assert_eq!(rows[0][1]["text"], "💬 Trò chuyện (chưa chọn)");
        assert_eq!(rows[1][0]["text"], "🤖 Model (chưa chọn)");
        assert_eq!(rows[2][0]["callback_data"], "go:help");
        let short = menu_labels("muop-agent", "Sửa lỗi", "Claude");
        assert_eq!(short.project, "muop-agent");
        assert_eq!(short.conversation, "Sửa lỗi");
    }

    #[test]
    fn telegram_and_zalo_folders_are_not_projects() {
        assert!(!is_project_name("TelegramBot_42"));
        assert!(!is_project_name("ZaloBot_g1"));
        assert!(!is_project_name(".git"));
        assert!(is_project_name("muop-agent"));
    }

    #[test]
    fn list_messages_show_title_only() {
        let names = vec!["a<b".to_string(), "muop".to_string()];
        let text = format_list(&names, "/root");
        assert!(text.contains("Danh sách project"));
        assert!(!text.contains('\n'));
        assert!(!text.contains("a<b"));
        assert!(format_list(&[], "/root").contains("Chưa có thư mục project"));
    }

    #[test]
    fn conversation_and_model_lists_are_title_only() {
        let entries = vec![ConvEntry {
            id: "1".into(),
            title: "x".into(),
        }];
        let text = format_conversations(&entries, "muop");
        assert!(text.contains("Danh sách cuộc trò chuyện · muop"));
        assert!(!text.contains('\n'));
        let groups = vec![ModelEntry {
            id: "agy:gemini-x".into(),
            label: "Gemini X".into(),
        }];
        assert_eq!(
            format_model_groups(&groups),
            "<b>🤖 Danh sách nhóm model</b>"
        );
    }

    #[test]
    fn model_efforts_title_names_the_group() {
        let efforts = vec![
            ModelEntry {
                id: "agy:gemini-x-low".into(),
                label: "Gemini X (Low)".into(),
            },
            ModelEntry {
                id: "agy:gemini-x-high".into(),
                label: "Gemini X (High)".into(),
            },
        ];
        let text = format_model_efforts(&efforts);
        assert!(text.contains("Danh sách mức suy nghĩ"));
        assert!(!text.contains('\n'));
    }

    #[test]
    fn bot_commands_follow_telegram_limits_and_are_parseable() {
        let cmds = bot_commands();
        assert!(!cmds.is_empty());
        assert!(cmds.len() <= 100);
        assert_eq!(cmds[0].command, "help");
        for c in &cmds {
            assert!((1..=32).contains(&c.command.len()));
            assert!(c
                .command
                .chars()
                .all(|ch| ch.is_ascii_lowercase() || ch.is_ascii_digit() || ch == '_'));
            let desc_len = c.description.chars().count();
            assert!((1..=256).contains(&desc_len));
            assert!(parse(&format!("/{}", c.command)).is_some());
        }
    }
}
