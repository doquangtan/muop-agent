use crate::chat::AppState;
use crate::models::*;
use crate::scanner;
use axum::{
    extract::{Query, State},
    http::StatusCode,
    response::IntoResponse,
    Json,
};
use serde_json::json;
use std::collections::HashMap;
use std::path::PathBuf;

pub async fn handle_project_agents(
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let project_path = if let Some(p) = params
        .get("path")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
    {
        PathBuf::from(p)
    } else if let Some(n) = params
        .get("name")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
    {
        match crate::setup::workspace_root() {
            Some(root) => root.join(n),
            None => {
                return (
                    StatusCode::CONFLICT,
                    Json(json!({
                        "ok": false,
                        "error": "Chưa khởi tạo thư mục project (Cài đặt → Thư mục project)"
                    })),
                )
                    .into_response();
            }
        }
    } else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Thiếu tham số path hoặc name của project" })),
        )
            .into_response();
    };

    let (specs, available) = scanner::scan_project_agents_and_skills(&project_path);
    let project_name = project_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("project")
        .to_string();

    let mut custom_agents = Vec::new();
    let mut skills = Vec::new();
    let mut rules = Vec::new();
    for s in specs {
        if s.kind == "agent" {
            custom_agents.push(s);
        } else if s.kind == "skill" {
            skills.push(s);
        } else if s.kind == "rule" {
            rules.push(s);
        }
    }

    (
        StatusCode::OK,
        Json(crate::models::ProjectAgentsResponse {
            ok: true,
            project_path: project_path.to_string_lossy().to_string(),
            project_name,
            available_agents: available,
            custom_agents,
            skills,
            rules,
            error: None,
        }),
    )
        .into_response()
}

fn resolve_claude_extensions_account_with(
    raw: Option<&str>,
    exists: impl FnOnce(&str) -> Result<bool, String>,
) -> Result<Option<String>, (StatusCode, &'static str)> {
    let Some(id) = crate::claude_auth::normalize_account_id(raw) else {
        return Ok(None);
    };
    if crate::cli_sandbox::validate_id(&id).is_err() {
        return Err((StatusCode::BAD_REQUEST, "Mã tài khoản sandbox không hợp lệ"));
    }
    match exists(&id) {
        Ok(true) => Ok(Some(id)),
        Ok(false) => Err((
            StatusCode::NOT_FOUND,
            "Không tìm thấy tài khoản Claude sandbox",
        )),
        Err(_) => Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            "Không kiểm tra được tài khoản Claude sandbox",
        )),
    }
}

pub async fn handle_claude_extensions(
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let project_path = params
        .get("path")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let raw_account = params
        .get("accountId")
        .or_else(|| params.get("account_id"))
        .cloned();
    let res = tokio::task::spawn_blocking(move || {
        let account = resolve_claude_extensions_account_with(raw_account.as_deref(), |id| {
            crate::infra::store::get_cli_sandbox_account(
                crate::cli_sandbox::CliKind::Claude.provider_key(),
                id,
            )
            .map(|row| row.is_some())
        })?;
        Ok::<Vec<CustomAgentSpec>, (StatusCode, &'static str)>(
            crate::claude::code::scan_claude_extensions_for(&project_path, account.as_deref()),
        )
    })
    .await;
    match res {
        Ok(Ok(items)) => (
            StatusCode::OK,
            Json(ClaudeExtensionsResponse { ok: true, items }),
        )
            .into_response(),
        Ok(Err((status, msg))) => (
            status,
            Json(json!({ "ok": false, "items": [], "error": msg })),
        )
            .into_response(),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "items": [], "error": "Lỗi nội bộ khi quét extension" })),
        )
            .into_response(),
    }
}

pub async fn handle_project_create(
    State(state): State<AppState>,
    Json(req): Json<crate::models::CreateProjectRequest>,
) -> impl IntoResponse {
    match scanner::create_new_project(&req.name, &req.template, &req.description) {
        Ok(project) => {
            // Tạo lại project cùng tên thì không còn bị ẩn
            crate::infra::store::unhide_project(&project.name);
            state.broadcast_projects_update();
            (
                StatusCode::OK,
                Json(crate::models::CreateProjectResponse {
                    ok: true,
                    message: format!("Đã tạo thành công dự án [{}]", project.name),
                    project: Some(project),
                    error: None,
                }),
            )
        }
        Err(err) => (
            StatusCode::BAD_REQUEST,
            Json(crate::models::CreateProjectResponse {
                ok: false,
                message: err.clone(),
                project: None,
                error: Some(err),
            }),
        ),
    }
}

/// Trạng thái ghim của một project: `GET /api/project/pin?name=`
pub async fn handle_project_pin_get(
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let name = params
        .get("name")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if name.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"error": "Missing project name"})),
        );
    }
    let pinned = crate::infra::store::pinned_project_names().contains(&name);
    (
        StatusCode::OK,
        Json(json!({"name": name, "pinned": pinned})),
    )
}

/// Ghim hoặc bỏ ghim project: `POST /api/project/pin` `{name, pinned}`.
/// Trạng thái lưu trong SQLite của máy chủ; phát lại `projects:update` để mọi client đồng bộ.
pub async fn handle_project_pin_set(
    State(state): State<AppState>,
    Json(req): Json<crate::models::ProjectPinRequest>,
) -> impl IntoResponse {
    let name = req.name.trim().to_string();
    if name.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu tên project"})),
        );
    }
    let pinned = req.pinned;
    let saved = crate::infra::store::set_project_pinned(&name, pinned);
    if !saved {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error": "Không ghi được vào cơ sở dữ liệu"})),
        );
    }
    let st = state.clone();
    let _ = tokio::task::spawn_blocking(move || st.broadcast_lists_after_change()).await;
    (
        StatusCode::OK,
        Json(json!({"ok": true, "name": name, "pinned": pinned})),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_extensions_account_id_validation() {
        assert_eq!(
            resolve_claude_extensions_account_with(None, |_| Ok(false)),
            Ok(None)
        );
        assert_eq!(
            resolve_claude_extensions_account_with(Some("  "), |_| Ok(false)),
            Ok(None)
        );
        assert_eq!(
            resolve_claude_extensions_account_with(Some("main"), |_| Ok(false)),
            Ok(None)
        );
        assert_eq!(
            resolve_claude_extensions_account_with(Some("MAIN"), |_| Ok(false)),
            Ok(None)
        );
        assert_eq!(
            resolve_claude_extensions_account_with(Some("sb-0123456789ab"), |id| {
                assert_eq!(id, "sb-0123456789ab");
                Ok(true)
            }),
            Ok(Some("sb-0123456789ab".to_string()))
        );
        assert_eq!(
            resolve_claude_extensions_account_with(Some("sb-0123456789ab"), |_| Ok(false))
                .unwrap_err()
                .0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            resolve_claude_extensions_account_with(Some("../escape"), |_| Ok(true))
                .unwrap_err()
                .0,
            StatusCode::BAD_REQUEST
        );
    }

    #[test]
    fn claude_extensions_in_home_isolates_sandbox_from_main() {
        let base = std::env::temp_dir().join(format!(
            "muop-proj-ext-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let project = base.join("proj");
        let main_home = base.join("main-home");
        let sb_home = base.join("sb-home");
        std::fs::create_dir_all(main_home.join(".claude/skills/main-only")).unwrap();
        std::fs::write(
            main_home.join(".claude/skills/main-only/SKILL.md"),
            "---\nname: main-only\ndescription: main skill\n---\n",
        )
        .unwrap();
        std::fs::create_dir_all(sb_home.join(".claude/skills/sb-only")).unwrap();
        std::fs::write(
            sb_home.join(".claude/skills/sb-only/SKILL.md"),
            "---\nname: sb-only\ndescription: sandbox skill\n---\n",
        )
        .unwrap();
        std::fs::create_dir_all(&project).unwrap();

        let items = crate::claude::code::scan_claude_extensions_in_home(
            project.to_str().unwrap(),
            Some(&sb_home),
        );
        assert!(items.iter().any(|i| i.name == "sb-only"));
        assert!(!items.iter().any(|i| i.name == "main-only"));
        let _ = std::fs::remove_dir_all(&base);
    }
}
