use super::*;

/// Quét extension của Claude Code theo hai phạm vi: `<project>/.claude` (ưu tiên)
/// rồi `<home>/.claude` của tài khoản chính Main. Gồm skills (`skills/<name>/SKILL.md`),
/// agents (`agents/**/*.md`) và commands (`commands/**/*.md`, thư mục con thành namespace `dir:name`).
pub fn scan_claude_extensions(project_path: &str) -> Vec<CustomAgentSpec> {
    scan_claude_extensions_for(project_path, None)
}

/// Giống [`scan_claude_extensions`] nhưng đọc phạm vi người dùng từ HOME của `account`
/// (`None` / `"main"` = Main; `Some("sb-...")` = `<profile>/home/.claude`).
/// Nếu `account` không hợp lệ thì chỉ quét `<project>/.claude` (không rơi về Main).
#[allow(dead_code)]
pub fn scan_claude_extensions_for(
    project_path: &str,
    account: Option<&str>,
) -> Vec<CustomAgentSpec> {
    let home = claude_home_for(account);
    scan_claude_extensions_in_home(project_path, home.as_deref())
}

/// Quét extension theo `<project>/.claude` (ưu tiên) rồi `<claude_home>/.claude` (nếu có).
pub fn scan_claude_extensions_in_home(
    project_path: &str,
    claude_home: Option<&Path>,
) -> Vec<CustomAgentSpec> {
    let mut roots = Vec::new();
    if !project_path.trim().is_empty() {
        roots.push(Path::new(project_path.trim()).join(".claude"));
    }
    if let Some(home) = claude_home {
        roots.push(home.join(".claude"));
    }

    let mut specs: Vec<CustomAgentSpec> = Vec::new();
    for root in &roots {
        scan_claude_skill_dir(&root.join("skills"), &mut specs);
        scan_claude_md_dir(&root.join("agents"), "", "agent", &mut specs);
        scan_claude_md_dir(&root.join("commands"), "", "command", &mut specs);
    }
    specs.sort_by(|a, b| a.kind.cmp(&b.kind).then_with(|| a.name.cmp(&b.name)));
    specs
}

pub(super) fn push_claude_spec(specs: &mut Vec<CustomAgentSpec>, spec: CustomAgentSpec) {
    if !specs
        .iter()
        .any(|s| s.kind == spec.kind && s.name == spec.name)
    {
        specs.push(spec);
    }
}

pub(super) fn scan_claude_skill_dir(dir: &Path, specs: &mut Vec<CustomAgentSpec>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let skill_file = entry.path().join("SKILL.md");
        let Ok(raw) = fs::read_to_string(&skill_file) else {
            continue;
        };
        let folder = entry.file_name().to_string_lossy().to_string();
        let (name, description, _) = parse_markdown_frontmatter(&raw, &folder, "skill");
        push_claude_spec(
            specs,
            CustomAgentSpec {
                name,
                description,
                kind: "skill".to_string(),
                file_path: skill_file.to_string_lossy().to_string(),
                body_content: String::new(),
            },
        );
    }
}

pub(super) fn scan_claude_md_dir(
    dir: &Path,
    prefix: &str,
    kind: &str,
    specs: &mut Vec<CustomAgentSpec>,
) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let file_name = entry.file_name().to_string_lossy().to_string();
        if path.is_dir() {
            let nested = if prefix.is_empty() {
                file_name
            } else {
                format!("{prefix}:{file_name}")
            };
            scan_claude_md_dir(&path, &nested, kind, specs);
            continue;
        }
        if path.extension().and_then(|e| e.to_str()) != Some("md") {
            continue;
        }
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or_default()
            .to_string();
        let base = if prefix.is_empty() {
            stem
        } else {
            format!("{prefix}:{stem}")
        };
        let (frontmatter_name, description, _) = parse_markdown_frontmatter(&raw, &base, kind);
        let name = if kind == "agent" {
            frontmatter_name
        } else {
            base
        };
        push_claude_spec(
            specs,
            CustomAgentSpec {
                name,
                description,
                kind: kind.to_string(),
                file_path: path.to_string_lossy().to_string(),
                body_content: String::new(),
            },
        );
    }
}

#[cfg(test)]
mod extension_account_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-claude-ext-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_file(path: &Path, body: &str) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, body).unwrap();
    }

    #[test]
    fn scans_project_then_account_home_without_leaking_other_home() {
        let base = temp_dir("isolation");
        let project = base.join("proj");
        let main_home = base.join("main-home");
        let sb_home = base.join("sb-home");
        let missing_home = base.join("missing-home");

        // Project overrides shared skill/agent/command
        write_file(
            &project.join(".claude/skills/shared/SKILL.md"),
            "---\nname: shared\ndescription: from-project\n---\nbody",
        );
        write_file(
            &project.join(".claude/commands/ops/deploy.md"),
            "---\ndescription: project-deploy\n---\nbody",
        );

        // Main HOME có extension riêng và bản shared
        write_file(
            &main_home.join(".claude/skills/shared/SKILL.md"),
            "---\nname: shared\ndescription: from-main\n---\nbody",
        );
        write_file(
            &main_home.join(".claude/agents/main-only.md"),
            "---\nname: main-only\ndescription: main-agent\n---\nbody",
        );

        // Sandbox HOME có extension riêng và bản shared
        write_file(
            &sb_home.join(".claude/skills/shared/SKILL.md"),
            "---\nname: shared\ndescription: from-sandbox\n---\nbody",
        );
        write_file(
            &sb_home.join(".claude/agents/sb-only.md"),
            "---\nname: sb-only\ndescription: sb-agent\n---\nbody",
        );
        write_file(
            &sb_home.join(".claude/commands/sb-cmd.md"),
            "---\ndescription: sb-command\n---\nbody",
        );

        let proj_str = project.to_string_lossy();

        let sb_specs = scan_claude_extensions_in_home(&proj_str, Some(&sb_home));
        let find = |specs: &[CustomAgentSpec], kind: &str, name: &str| {
            specs
                .iter()
                .find(|s| s.kind == kind && s.name == name)
                .cloned()
        };
        assert_eq!(
            find(&sb_specs, "skill", "shared").unwrap().description,
            "from-project"
        );
        assert!(find(&sb_specs, "agent", "sb-only").is_some());
        assert!(find(&sb_specs, "command", "sb-cmd").is_some());
        assert!(find(&sb_specs, "command", "ops:deploy").is_some());
        assert!(
            find(&sb_specs, "agent", "main-only").is_none(),
            "sandbox không được đọc extension của Main HOME"
        );

        let main_specs = scan_claude_extensions_in_home(&proj_str, Some(&main_home));
        assert!(find(&main_specs, "agent", "main-only").is_some());
        assert!(find(&main_specs, "agent", "sb-only").is_none());

        // HOME thiếu vẫn trả extension của project, không lỗi
        let missing_specs = scan_claude_extensions_in_home(&proj_str, Some(&missing_home));
        assert_eq!(missing_specs.len(), 2);
        assert!(find(&missing_specs, "skill", "shared").is_some());
        assert!(find(&missing_specs, "command", "ops:deploy").is_some());

        // Mã tài khoản không hợp lệ: chỉ trả extension của project, không rơi về Main
        let invalid_specs = scan_claude_extensions_for(&proj_str, Some("../invalid"));
        assert_eq!(invalid_specs.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }
}
