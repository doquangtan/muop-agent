use crate::claude_auth::{self, AuthView};
use crate::models::{ClaudeAuthResponse, ClaudeLoginSubmitRequest};
use axum::body::Bytes;
use axum::extract::Query;
use axum::Json;
use serde::{Deserialize, Serialize};

/// Phản hồi `/api/claude/auth/*` kèm `accountId` (camelCase, rỗng = tài khoản chính Main).
/// Bao bọc [`ClaudeAuthResponse`] để giữ nguyên kiểu gốc trong `models.rs`.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeAccountAuthResponse {
    #[serde(flatten)]
    pub response: ClaudeAuthResponse,
    /// Id tài khoản sandbox (rỗng = tài khoản chính Main)
    pub account_id: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeAuthQuery {
    #[serde(default, alias = "account_id")]
    pub account_id: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeAuthBody {
    #[serde(default, alias = "account_id")]
    account_id: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeLoginSubmitBody {
    #[serde(flatten)]
    pub submit: ClaudeLoginSubmitRequest,
    #[serde(default, alias = "account_id")]
    pub account_id: Option<String>,
}

fn pick_account_id(query: Option<String>, body: Option<String>) -> Option<String> {
    let from_body = claude_auth::normalize_account_id(body.as_deref());
    let from_query = claude_auth::normalize_account_id(query.as_deref());
    from_body.or(from_query)
}

fn parse_optional_account_body(body: &Bytes) -> Result<Option<String>, String> {
    if body.iter().all(|b| b.is_ascii_whitespace()) {
        return Ok(None);
    }
    let parsed: ClaudeAuthBody =
        serde_json::from_slice(body).map_err(|_| "Dữ liệu yêu cầu không hợp lệ.".to_string())?;
    Ok(parsed.account_id)
}

fn ok_response(account_id: Option<&str>, view: AuthView) -> ClaudeAccountAuthResponse {
    ClaudeAccountAuthResponse {
        response: ClaudeAuthResponse {
            ok: true,
            logged_in: view.logged_in,
            email: view.email,
            subscription_type: view.subscription_type,
            login_url: view.login_url,
            error: String::new(),
        },
        account_id: account_id.unwrap_or("").to_string(),
    }
}

fn err_response(
    account_id: Option<&str>,
    fallback: Option<AuthView>,
    error: String,
) -> ClaudeAccountAuthResponse {
    let view = fallback.unwrap_or_default();
    ClaudeAccountAuthResponse {
        response: ClaudeAuthResponse {
            ok: false,
            logged_in: view.logged_in,
            email: view.email,
            subscription_type: view.subscription_type,
            login_url: view.login_url,
            error,
        },
        account_id: account_id.unwrap_or("").to_string(),
    }
}

/// Chạy tác vụ auth chặn luồng ngoài event loop cho đúng tài khoản `account`.
/// Khi có lỗi nghiệp vụ, chỉ đọc lại trạng thái dự phòng của chính tài khoản đó (không rơi về Main).
async fn run_auth_action<F>(account: Option<String>, job: F) -> Json<ClaudeAccountAuthResponse>
where
    F: FnOnce(Option<&str>) -> Result<AuthView, String> + Send + 'static,
{
    let acc_for_panic = account.clone();
    let res = tokio::task::spawn_blocking(move || {
        let acc = account.as_deref();
        match job(acc) {
            Ok(view) => ok_response(acc, view),
            Err(error) => {
                // Chỉ đọc fallback status nếu tài khoản hợp lệ/tồn tại; không bao giờ trả nhầm dữ liệu Main
                let fallback = if claude_auth::validate_account(acc).is_ok() {
                    let mut view = claude_auth::status_for(acc).unwrap_or_default();
                    if view.login_url.is_empty() {
                        view.login_url = claude_auth::pending_url_for(acc).unwrap_or_default();
                    }
                    Some(view)
                } else {
                    None
                };
                err_response(acc, fallback, error)
            }
        }
    })
    .await;

    Json(res.unwrap_or_else(|e| {
        err_response(acc_for_panic.as_deref(), None, format!("Lỗi nội bộ: {e}"))
    }))
}

/// Trạng thái đăng nhập claude và link đang chờ (nếu có).
/// `GET /api/claude/auth/status?accountId=<tùy chọn>`
pub async fn handle_claude_auth_status(
    Query(query): Query<ClaudeAuthQuery>,
) -> Json<ClaudeAccountAuthResponse> {
    let account = claude_auth::normalize_account_id(query.account_id.as_deref());
    run_auth_action(account, claude_auth::status_for).await
}

/// Đăng xuất claude (`claude auth logout`).
/// `POST /api/claude/auth/logout` — nhận `accountId` tùy chọn qua query hoặc JSON body.
pub async fn handle_claude_auth_logout(
    Query(query): Query<ClaudeAuthQuery>,
    body: Bytes,
) -> Json<ClaudeAccountAuthResponse> {
    let body_acc = match parse_optional_account_body(&body) {
        Ok(a) => a,
        Err(e) => {
            let acc = claude_auth::normalize_account_id(query.account_id.as_deref());
            return Json(err_response(acc.as_deref(), None, e));
        }
    };
    let account = pick_account_id(query.account_id, body_acc);
    run_auth_action(account, claude_auth::logout_for).await
}

/// Bắt đầu đăng nhập: trả về link Anthropic OAuth để người dùng mở trong trình duyệt.
/// `POST /api/claude/auth/login/start` (alias `/api/claude/auth/start`) — nhận `accountId` tùy chọn qua query hoặc body.
pub async fn handle_claude_login_start(
    Query(query): Query<ClaudeAuthQuery>,
    body: Bytes,
) -> Json<ClaudeAccountAuthResponse> {
    let body_acc = match parse_optional_account_body(&body) {
        Ok(a) => a,
        Err(e) => {
            let acc = claude_auth::normalize_account_id(query.account_id.as_deref());
            return Json(err_response(acc.as_deref(), None, e));
        }
    };
    let account = pick_account_id(query.account_id, body_acc);
    run_auth_action(account, claude_auth::begin_login_for).await
}

/// Gửi mã xác thực người dùng dán vào (hoặc URL trang callback). Trả về ngay, kết quả đi qua socket.
/// `POST /api/claude/auth/login/submit` (alias `/api/claude/auth/submit`) — nhận `accountId` tùy chọn qua query hoặc body.
pub async fn handle_claude_login_submit(
    Query(query): Query<ClaudeAuthQuery>,
    Json(req): Json<ClaudeLoginSubmitBody>,
) -> Json<ClaudeAccountAuthResponse> {
    let account = pick_account_id(query.account_id, req.account_id);
    let code = req.submit.code;
    run_auth_action(account, move |acc| {
        claude_auth::submit_code_for(acc, &code)?;
        Ok(AuthView {
            logged_in: false,
            email: String::new(),
            subscription_type: String::new(),
            login_url: String::new(),
        })
    })
    .await
}

/// Hủy phiên đăng nhập đang chờ.
/// `POST /api/claude/auth/login/cancel` (alias `/api/claude/auth/cancel`) — nhận `accountId` tùy chọn qua query hoặc body.
pub async fn handle_claude_login_cancel(
    Query(query): Query<ClaudeAuthQuery>,
    body: Bytes,
) -> Json<ClaudeAccountAuthResponse> {
    let body_acc = match parse_optional_account_body(&body) {
        Ok(a) => a,
        Err(e) => {
            let acc = claude_auth::normalize_account_id(query.account_id.as_deref());
            return Json(err_response(acc.as_deref(), None, e));
        }
    };
    let account = pick_account_id(query.account_id, body_acc);
    run_auth_action(account, |acc| {
        claude_auth::login_cancel_for(acc)?;
        claude_auth::status_for(acc)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn response_serializes_account_id_in_camel_case() {
        let main_res = ok_response(
            None,
            AuthView {
                logged_in: true,
                email: "main@example.com".into(),
                subscription_type: "max".into(),
                login_url: String::new(),
            },
        );
        let main_json = serde_json::to_value(&main_res).unwrap();
        assert_eq!(main_json["ok"], true);
        assert_eq!(main_json["loggedIn"], true);
        assert_eq!(main_json["email"], "main@example.com");
        assert_eq!(main_json["subscriptionType"], "max");
        assert_eq!(main_json["loginUrl"], "");
        assert_eq!(main_json["error"], "");
        assert_eq!(main_json["accountId"], "");

        let sb_res = err_response(
            Some("sb-0123456789ab"),
            None,
            "Không tìm thấy tài khoản Claude sandbox này.".into(),
        );
        let sb_json = serde_json::to_value(&sb_res).unwrap();
        assert_eq!(sb_json["ok"], false);
        assert_eq!(sb_json["loggedIn"], false);
        assert_eq!(sb_json["accountId"], "sb-0123456789ab");
        assert!(sb_json["error"]
            .as_str()
            .unwrap()
            .contains("Không tìm thấy tài khoản Claude sandbox"));
    }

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
        assert!(parse_optional_account_body(&Bytes::from_static(b"not-json")).is_err());

        assert_eq!(
            pick_account_id(Some("sb-q".into()), None),
            Some("sb-q".to_string())
        );
        assert_eq!(
            pick_account_id(None, Some("sb-b".into())),
            Some("sb-b".to_string())
        );
        assert_eq!(pick_account_id(Some("main".into()), None), None);
    }

    #[tokio::test]
    async fn handlers_return_vietnamese_error_for_nonexistent_sandbox_account() {
        let missing = "sb-ffffff000099";

        let st = handle_claude_auth_status(Query(ClaudeAuthQuery {
            account_id: Some(missing.to_string()),
        }))
        .await
        .0;
        assert!(!st.response.ok);
        assert!(!st.response.logged_in);
        assert_eq!(st.account_id, missing);
        assert!(st
            .response
            .error
            .contains("Không tìm thấy tài khoản Claude sandbox"));

        let submit = handle_claude_login_submit(
            Query(ClaudeAuthQuery::default()),
            Json(ClaudeLoginSubmitBody {
                submit: ClaudeLoginSubmitRequest { code: "abc".into() },
                account_id: Some(missing.to_string()),
            }),
        )
        .await
        .0;
        assert!(!submit.response.ok);
        assert_eq!(submit.account_id, missing);
        assert!(submit
            .response
            .error
            .contains("Không tìm thấy tài khoản Claude sandbox"));

        let cancel = handle_claude_login_cancel(
            Query(ClaudeAuthQuery::default()),
            Bytes::from(format!(r#"{{"accountId":"{missing}"}}"#)),
        )
        .await
        .0;
        assert!(!cancel.response.ok);
        assert_eq!(cancel.account_id, missing);
        assert!(cancel
            .response
            .error
            .contains("Không tìm thấy tài khoản Claude sandbox"));
    }
}
