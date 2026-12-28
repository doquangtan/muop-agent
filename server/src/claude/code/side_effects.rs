use super::*;

pub(super) fn record_side_effects(
    name: &str,
    args: &HashMap<String, Value>,
    step_index: usize,
    timestamp: &str,
    files: &mut Vec<FileTouchRecord>,
    commands: &mut Vec<CommandExecutionRecord>,
) {
    let str_arg = |k: &str| args.get(k).and_then(|v| v.as_str()).unwrap_or("");
    match name {
        "Edit" | "MultiEdit" | "Write" | "NotebookEdit" => {
            let path = {
                let p = str_arg("file_path");
                if p.is_empty() {
                    str_arg("notebook_path")
                } else {
                    p
                }
            };
            if path.is_empty() {
                return;
            }
            let (added, removed, action) = match name {
                "Write" => (line_count(str_arg("content")), 0, "created"),
                "Edit" => (
                    line_count(str_arg("new_string")),
                    line_count(str_arg("old_string")),
                    "modified",
                ),
                _ => (line_count(str_arg("new_source")), 0, "modified"),
            };
            files.push(FileTouchRecord {
                path: path.to_string(),
                action: action.to_string(),
                repo: String::new(),
                agent_name: "Coordinator".to_string(),
                step_index,
                timestamp: timestamp.to_string(),
                added_lines: added,
                removed_lines: removed,
                diff_preview: String::new(),
                source: String::new(),
            });
        }
        "Bash" => {
            let cmd = str_arg("command");
            if cmd.is_empty() {
                return;
            }
            commands.push(CommandExecutionRecord {
                command_line: cmd.to_string(),
                summary: str_arg("description").to_string(),
                agent_name: "Coordinator".to_string(),
                step_index,
                timestamp: timestamp.to_string(),
                output_preview: String::new(),
                is_success: true,
            });
        }
        _ => {}
    }
}

#[cfg(test)]
mod shared_project_side_effect_tests {
    use super::*;

    #[test]
    fn records_write_edit_and_bash_on_shared_bind_project_path() {
        let mut files = Vec::new();
        let mut commands = Vec::new();

        let mut write_args = HashMap::new();
        write_args.insert(
            "file_path".to_string(),
            serde_json::json!("/work/shared/src/lib.rs"),
        );
        write_args.insert(
            "content".to_string(),
            serde_json::json!("pub fn a() {}\npub fn b() {}\n"),
        );
        record_side_effects(
            "Write",
            &write_args,
            1,
            "2026-12-28T10:00:00Z",
            &mut files,
            &mut commands,
        );

        let mut edit_args = HashMap::new();
        edit_args.insert(
            "file_path".to_string(),
            serde_json::json!("/work/shared/src/lib.rs"),
        );
        edit_args.insert("old_string".to_string(), serde_json::json!("pub fn a() {}"));
        edit_args.insert(
            "new_string".to_string(),
            serde_json::json!("pub fn a() { 1 }\npub fn c() {}"),
        );
        record_side_effects(
            "Edit",
            &edit_args,
            2,
            "2026-12-28T10:00:01Z",
            &mut files,
            &mut commands,
        );

        let mut bash_args = HashMap::new();
        bash_args.insert("command".to_string(), serde_json::json!("cargo test"));
        bash_args.insert("description".to_string(), serde_json::json!("Chạy test"));
        record_side_effects(
            "Bash",
            &bash_args,
            3,
            "2026-12-28T10:00:02Z",
            &mut files,
            &mut commands,
        );

        assert_eq!(files.len(), 2);
        assert_eq!(files[0].path, "/work/shared/src/lib.rs");
        assert_eq!(files[0].action, "created");
        assert_eq!(files[0].added_lines, 2);
        assert_eq!(files[1].action, "modified");
        assert_eq!(files[1].added_lines, 2);
        assert_eq!(files[1].removed_lines, 1);

        assert_eq!(commands.len(), 1);
        assert_eq!(commands[0].command_line, "cargo test");
        assert_eq!(commands[0].summary, "Chạy test");
    }
}
