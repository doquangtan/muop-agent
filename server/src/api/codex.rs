//! REST đăng nhập Codex: `/api/codex/auth/*`. Mọi route nhận `accountId` tùy chọn (query hoặc JSON body;
//! thiếu = tài khoản chính Main) và trả `CodexAuthEvent` kèm `accountId` với HTTP 200; lỗi nghiệp vụ nằm
//! trong `phase`/`error` (cùng quy ước với `/api/claude/auth/*`).

use crate::codex_auth::{self, CodexAuthEvent};
use axum::body::Bytes;
use axum::extract::Query;
use axum::Json;
use serde::Deserialize;

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CodexAuthQuery {
    #[serde(default, alias = "account_id")]
    pub account_id: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CodexAuthBody {
    #[serde(default, alias = "account_id")]
    account_id: Option<String>,
}

fn pick_account_id(query: Option<String>, body: Option<String>) -> Option<String> {
    let from_body = codex_auth::normalize_account_id(body.as_deref());
    let from_query = codex_auth::normalize_account_id(query.as_deref());
    from_body.or(from_query)
}

fn parse_optional_account_body(body: &Bytes) -> Result<Option<String>, String> {
    if body.iter().all(|b| b.is_ascii_whitespace()) {
        return Ok(None);
    }
    let parsed: CodexAuthBody =
        serde_json::from_slice(body).map_err(|_| "Dữ liệu yêu cầu không hợp lệ.".to_string())?;
    Ok(parsed.account_id)
}

fn resolve_account(query: CodexAuthQuery, body: &Bytes) -> Result<Option<String>, CodexAuthEvent> {
    match parse_optional_account_body(body) {
        Ok(body_acc) => Ok(pick_account_id(query.account_id, body_acc)),
        Err(e) => {
            let acc = codex_auth::normalize_account_id(query.account_id.as_deref());
            Err(codex_auth::error_event(acc.as_deref(), &e))
        }
    }
}

/// `GET /api/codex/auth/status?accountId=<tùy chọn>`: trạng thái đăng nhập, email và gói
pub async fn handle_codex_auth_status(Query(query): Query<CodexAuthQuery>) -> Json<CodexAuthEvent> {
    let account = codex_auth::normalize_account_id(query.account_id.as_deref());
    Json(codex_auth::status_for(account.as_deref()).await)
}

/// `POST /api/codex/auth/login/start` (alias `/api/codex/auth/start`): bắt đầu đăng nhập ChatGPT, trả link.
/// Nhận `accountId` tùy chọn qua query hoặc JSON body.
pub async fn handle_codex_login_start(
    Query(query): Query<CodexAuthQuery>,
    body: Bytes,
) -> Json<CodexAuthEvent> {
    let account = match resolve_account(query, &body) {
        Ok(acc) => acc,
        Err(ev) => return Json(ev),
    };
    Json(codex_auth::start_login_for(account.as_deref()).await)
}

/// `POST /api/codex/auth/login/cancel` (alias `/api/codex/auth/cancel`): hủy lần đăng nhập đang chờ.
/// Nhận `accountId` tùy chọn qua query hoặc JSON body.
pub async fn handle_codex_login_cancel(
    Query(query): Query<CodexAuthQuery>,
    body: Bytes,
) -> Json<CodexAuthEvent> {
    let account = match resolve_account(query, &body) {
        Ok(acc) => acc,
        Err(ev) => return Json(ev),
    };
    Json(codex_auth::cancel_login_for(account.as_deref()).await)
}

/// `POST /api/codex/auth/logout`: đăng xuất và xóa model/quota đã lưu của riêng tài khoản đó.
/// Nhận `accountId` tùy chọn qua query hoặc JSON body.
pub async fn handle_codex_logout(
    Query(query): Query<CodexAuthQuery>,
    body: Bytes,
) -> Json<CodexAuthEvent> {
    let account = match resolve_account(query, &body) {
        Ok(acc) => acc,
        Err(ev) => return Json(ev),
    };
    Json(codex_auth::logout_for(account.as_deref()).await)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn optional_body_and_query_account_id_parsing() {
        assert_eq!(parse_optional_account_body(&Bytes::new()).unwrap(), None);
        assert_eq!(
            parse_optional_account_body(&Bytes::from_static(b"  \n ")).unwrap(),
            None
        );
        assert_eq!(
            parse_optional_account_body(&Bytes::from_static(br#"{}"#)).unwrap(),
            None
        );
        assert_eq!(
            parse_optional_account_body(&Bytes::from_static(br#"{"accountId":"sb-abc123456789"}"#))
                .unwrap(),
            Some("sb-abc123456789".to_string())
        );
        assert_eq!(
            parse_optional_account_body(&Bytes::from_static(
                br#"{"account_id":"sb-def123456789"}"#
            ))
            .unwrap(),
            Some("sb-def123456789".to_string())
        );
        assert!(parse_optional_account_body(&Bytes::from_static(b"not-json")).is_err());

        assert_eq!(
            pick_account_id(Some("sb-q".into()), None),
            Some("sb-q".to_string())
        );
        assert_eq!(
            pick_account_id(Some("sb-q".into()), Some("sb-b".into())),
            Some("sb-b".to_string())
        );
        assert_eq!(pick_account_id(Some("main".into()), None), None);
    }

    #[tokio::test]
    async fn handlers_return_account_id_and_vietnamese_error_for_missing_sandbox() {
        let missing = "sb-ffffff000099";

        let st = handle_codex_auth_status(Query(CodexAuthQuery {
            account_id: Some(missing.to_string()),
        }))
        .await
        .0;
        assert!(!st.ok);
        assert_eq!(st.phase, "failed");
        assert_eq!(st.account_id, missing);
        assert!(st.error.contains("Không tìm thấy tài khoản Codex sandbox"));

        let started = handle_codex_login_start(
            Query(CodexAuthQuery::default()),
            Bytes::from(format!(r#"{{"accountId":"{missing}"}}"#)),
        )
        .await
        .0;
        assert!(!started.ok);
        assert_eq!(started.account_id, missing);
        assert!(started
            .error
            .contains("Không tìm thấy tài khoản Codex sandbox"));

        let bad_body = handle_codex_logout(
            Query(CodexAuthQuery {
                account_id: Some(missing.to_string()),
            }),
            Bytes::from_static(b"{bad"),
        )
        .await
        .0;
        assert!(!bad_body.ok);
        assert_eq!(bad_body.account_id, missing);
        assert!(bad_body.error.contains("không hợp lệ"));
    }
}
