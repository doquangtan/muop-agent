use super::*;

/// Thư mục dữ liệu của agy mà server dùng cho mọi lệnh: chat, hub, đăng nhập, `agy models`, đọc log.
/// Phải giống nhau ở tất cả các chỗ: token đăng nhập nằm ở đâu thì lệnh nào đọc đúng thư mục đó mới thấy.
/// Thư mục mặc định của CLI là `antigravity-cli`; trên Mac (phiên SSH lưu token ra file) hai thư mục này tách rời.
pub const AGY_APP_DATA_ARG: &str = "--app_data_dir=antigravity";

/// Nhãn source của session Claude Code, khớp với `ConversationSession.source` phía scanner
pub const CLAUDE_SOURCE: &str = "claude-cli";
/// Nhãn source của session Antigravity (agy)
pub const AGY_SOURCE: &str = "agy";

pub(super) fn provider_source(provider: Provider) -> &'static str {
    match provider {
        Provider::ClaudeCli => CLAUDE_SOURCE,
        Provider::Agy => AGY_SOURCE,
    }
}

/// Tách lệnh `/plan` ở đầu prompt: trả về (có bật plan mode, nội dung còn lại)
pub(super) fn strip_plan_command(prompt: &str) -> (bool, &str) {
    match prompt.strip_prefix("/plan") {
        Some(rest) if rest.is_empty() || rest.starts_with(char::is_whitespace) => {
            (true, rest.trim())
        }
        _ => (false, prompt),
    }
}

/// Tham số `claude`. Nội dung lượt (chữ + ảnh) luôn được gửi qua stdin dạng stream-json, nên không có
/// prompt trong argv. `--permission-prompt-tool stdio` để CLI hỏi người dùng qua control protocol
/// (tool `AskUserQuestion`): tiến trình chờ đáp án trên stdin trong cùng lượt.
pub(super) fn claude_args(
    model: &str,
    conv_id: Option<&str>,
    cwd: &str,
    plan_mode: bool,
) -> Vec<String> {
    // Claude Code không tự nhận thư mục làm việc từ tiến trình cha một cách đáng tin cậy,
    // nên đưa đường dẫn project vào system prompt và cấp quyền truy cập thư mục đó tường minh.
    let cwd_prompt = format!(
        "Thư mục project đang làm việc là: {cwd}. Mọi thao tác đọc/ghi file và lệnh shell phải thực hiện trong thư mục này. Khi người dùng hỏi về thư mục hiện tại, hãy trả lời theo đường dẫn trên."
    );
    // Mức suy nghĩ nằm ở hậu tố của id model (ví dụ `...-high`): tách ra và truyền bằng --effort
    let (base_model, effort) = crate::claude::code::split_effort(model);
    let mut args: Vec<String> = vec![
        "-p".to_string(),
        "--input-format".to_string(),
        "stream-json".to_string(),
    ];
    args.extend([
        "--output-format".to_string(),
        "stream-json".to_string(),
        "--verbose".to_string(),
        "--include-partial-messages".to_string(),
        "--model".to_string(),
        base_model,
    ]);
    if let Some(level) = effort {
        args.push("--effort".to_string());
        args.push(level);
    }
    args.push("--append-system-prompt".to_string());
    args.push(cwd_prompt);
    args.push("--permission-prompt-tool".to_string());
    args.push("stdio".to_string());
    if plan_mode {
        // Plan mode chỉ có hiệu lực khi không đi kèm --dangerously-skip-permissions
        args.push("--permission-mode".to_string());
        args.push("plan".to_string());
    } else {
        // CLI chạy không hỏi quyền (không có người trả lời prompt)
        args.push("--dangerously-skip-permissions".to_string());
    }
    if let Some(cid) = conv_id {
        args.push("--resume".to_string());
        args.push(cid.to_string());
    }
    // `--add-dir` nhận nhiều giá trị nên đặt cuối cùng
    args.push("--add-dir".to_string());
    args.push(cwd.to_string());
    args
}

#[cfg(test)]
mod claude_effort_args_tests {
    use super::*;

    fn arg_after(args: &[String], flag: &str) -> Option<String> {
        args.iter()
            .position(|a| a == flag)
            .and_then(|i| args.get(i + 1).cloned())
    }

    #[test]
    fn agy_text_in_same_step_is_appended_as_is() {
        let mut committed = String::new();
        let mut step = None;
        append_agy_text(&mut committed, &mut step, Some(3), "Tôi sẽ ");
        append_agy_text(&mut committed, &mut step, Some(3), "đọc file.");
        assert_eq!(committed, "Tôi sẽ đọc file.");
    }

    #[test]
    fn agy_text_across_steps_gets_paragraph_break() {
        let mut committed = String::new();
        let mut step = None;
        append_agy_text(&mut committed, &mut step, Some(1), "Tôi sẽ đọc file.");
        append_agy_text(&mut committed, &mut step, Some(3), "Đã đọc xong.");
        assert_eq!(committed, "Tôi sẽ đọc file.\n\nĐã đọc xong.");
    }

    #[test]
    fn agy_no_extra_break_when_previous_text_ends_with_newline() {
        let mut committed = String::new();
        let mut step = None;
        append_agy_text(&mut committed, &mut step, Some(1), "Dòng một.\n");
        append_agy_text(&mut committed, &mut step, Some(3), "Dòng hai.");
        assert_eq!(committed, "Dòng một.\nDòng hai.");
    }

    #[test]
    fn effort_suffix_becomes_effort_flag() {
        // Hàm thuần với danh sách mức cho sẵn: không phụ thuộc việc tìm được CLI `claude` trên máy
        let levels: Vec<String> = ["low", "medium", "high", "xhigh", "max"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let (base, effort) =
            crate::claude::code::split_effort_with("claude-sonnet-5-5-high", &levels);
        assert_eq!(base, "claude-sonnet-5-5");
        assert_eq!(effort.as_deref(), Some("high"));
        let (base, effort) = crate::claude::code::split_effort_with("claude-sonnet-5-5", &levels);
        assert_eq!(base, "claude-sonnet-5-5");
        assert_eq!(effort, None);
    }

    #[test]
    fn model_without_suffix_has_no_effort_flag() {
        let args = claude_args("claude-opus-5-5", None, "/tmp", false);
        assert_eq!(
            arg_after(&args, "--model").as_deref(),
            Some("claude-opus-5-5")
        );
        assert!(!args.iter().any(|a| a == "--effort"));
    }

    #[test]
    fn claude_always_streams_input_and_asks_via_stdio() {
        let args = claude_args("claude-haiku-5-5", Some("cid-1"), "/tmp", false);
        assert!(args.iter().any(|a| a == "-p"));
        assert_eq!(
            arg_after(&args, "--input-format").as_deref(),
            Some("stream-json")
        );
        assert_eq!(
            arg_after(&args, "--permission-prompt-tool").as_deref(),
            Some("stdio")
        );
        assert_eq!(arg_after(&args, "--resume").as_deref(), Some("cid-1"));
        assert!(args.iter().any(|a| a == "--dangerously-skip-permissions"));
    }

    #[test]
    fn plan_mode_has_no_bypass_flag() {
        let args = claude_args("claude-haiku-5-5", None, "/tmp", true);
        assert!(!args.iter().any(|a| a == "--dangerously-skip-permissions"));
        assert_eq!(
            arg_after(&args, "--permission-mode").as_deref(),
            Some("plan")
        );
    }
}
