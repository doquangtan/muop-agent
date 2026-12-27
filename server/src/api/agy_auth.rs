use crate::agy_auth::{self, AccountKey, AgyAccountAuthEvent};
use crate::models::{AgyAuthEvent, AgyLoginSubmitRequest, AgyVerificationRecheckResponse};
use axum::extract::Path;
use axum::Json;

/// Chạy việc chặn luồng (curl, SSH, chờ) ngoài event loop của Axum, rồi trả trạng thái hiện tại.
/// Cùng quy ước với socket: lỗi nghiệp vụ nằm trong `phase` / `error`, HTTP vẫn 200.
async fn run<F: FnOnce() + Send + 'static>(job: F) -> Json<AgyAuthEvent> {
    let _ = tokio::task::spawn_blocking(job).await;
    Json(agy_auth::current())
}

/// Trạng thái đăng nhập agy (cùng logic với socket `agy:auth:status`)
pub async fn handle_agy_auth_status() -> Json<AgyAuthEvent> {
    let ev = match tokio::task::spawn_blocking(agy_auth::query).await {
        Ok(ev) => ev,
        Err(_) => agy_auth::current(),
    };
    Json(ev)
}

/// Kiểm tra agy đã đăng nhập chưa (cùng logic với socket `agy:auth:check`)
pub async fn handle_agy_auth_check() -> Json<AgyAuthEvent> {
    let ev = match tokio::task::spawn_blocking(agy_auth::check).await {
        Ok(ev) => ev,
        Err(_) => agy_auth::current(),
    };
    Json(ev)
}

/// Đăng xuất agy (ACP `logout`)
pub async fn handle_agy_auth_logout() -> Json<AgyAuthEvent> {
    run(|| {
        let _ = agy_auth::logout();
    })
    .await
}

/// Mở terminal SSH chạy `agy` để người dùng tự đăng nhập. Kết quả đến qua `agy:auth:update`.
pub async fn handle_agy_login_start() -> Json<AgyAuthEvent> {
    run(|| {
        let _ = agy_auth::begin_login();
    })
    .await
}

/// Gửi mã xác thực người dùng dán vào app vào terminal đăng nhập (lỗi nằm trong `error`)
pub async fn handle_agy_login_submit(Json(req): Json<AgyLoginSubmitRequest>) -> Json<AgyAuthEvent> {
    let ev = match tokio::task::spawn_blocking(move || agy_auth::submit_code(&req.code)).await {
        Ok(ev) => ev,
        Err(_) => agy_auth::current(),
    };
    Json(ev)
}

/// Hủy đăng nhập đang chờ (đóng terminal)
pub async fn handle_agy_login_cancel() -> Json<AgyAuthEvent> {
    run(agy_auth::cancel_login).await
}

// ---------------------------------------------------------------------------------------------
// Tài khoản sandbox: `/api/agy/sandbox/accounts/:id/auth/{status,login/start,login/submit,login/cancel,logout}`
// Cùng JSON `AgyAuthEvent` kèm `accountId`. Lỗi nghiệp vụ (id sai, tài khoản không có) nằm trong `error`, HTTP 200.
// ---------------------------------------------------------------------------------------------

/// Khóa của tài khoản sandbox `id`: id đúng định dạng và có trong DB. Chặn luồng (đọc DB): gọi trong `spawn_blocking`.
fn sandbox_key(id: &str) -> Result<AccountKey, String> {
    let key = crate::agy_auth::sandbox_key(id)?;
    match crate::infra::store::get_agy_sandbox_account(id)? {
        Some(_) => Ok(key),
        None => Err("Không tìm thấy tài khoản sandbox.".to_string()),
    }
}

/// Chạy `job` cho tài khoản sandbox `id` ngoài event loop và trả event của tài khoản đó
async fn sandbox_job<F>(id: String, job: F) -> Json<AgyAccountAuthEvent>
where
    F: FnOnce(&AccountKey) -> AgyAuthEvent + Send + 'static,
{
    let id_out = id.clone();
    let res = tokio::task::spawn_blocking(move || match sandbox_key(&id) {
        Ok(key) => Ok(job(&key)),
        Err(e) => Err(e),
    })
    .await;
    Json(match res {
        Ok(Ok(ev)) => agy_auth::account_event(&id_out, ev),
        Ok(Err(e)) => agy_auth::account_error_event(&id_out, &e),
        Err(_) => agy_auth::account_error_event(&id_out, "Không xử lý được yêu cầu đăng nhập agy"),
    })
}

/// `GET /api/agy/sandbox/accounts/:id/auth/status`
pub async fn handle_agy_sandbox_auth_status(Path(id): Path<String>) -> Json<AgyAccountAuthEvent> {
    sandbox_job(id, agy_auth::query_for).await
}

/// `POST /api/agy/sandbox/accounts/:id/auth/login/start`: mở terminal chạy `agy` trong sandbox của tài khoản
pub async fn handle_agy_sandbox_login_start(Path(id): Path<String>) -> Json<AgyAccountAuthEvent> {
    sandbox_job(id, |key| {
        let _ = agy_auth::begin_login_for(key);
        agy_auth::current_for(key)
    })
    .await
}

/// `POST /api/agy/sandbox/accounts/:id/auth/login/submit` `{code}`
pub async fn handle_agy_sandbox_login_submit(
    Path(id): Path<String>,
    Json(req): Json<AgyLoginSubmitRequest>,
) -> Json<AgyAccountAuthEvent> {
    sandbox_job(id, move |key| agy_auth::submit_code_for(key, &req.code)).await
}

/// `POST /api/agy/sandbox/accounts/:id/auth/login/cancel`
pub async fn handle_agy_sandbox_login_cancel(Path(id): Path<String>) -> Json<AgyAccountAuthEvent> {
    sandbox_job(id, |key| {
        agy_auth::cancel_login_for(key);
        agy_auth::current_for(key)
    })
    .await
}

/// `POST /api/agy/sandbox/accounts/:id/auth/logout`
pub async fn handle_agy_sandbox_logout(Path(id): Path<String>) -> Json<AgyAccountAuthEvent> {
    sandbox_job(id, |key| {
        let _ = agy_auth::logout_for(key);
        agy_auth::current_for(key)
    })
    .await
}

/// Kiểm tra lại trạng thái xác minh tài khoản agy (`POST /api/agy/verification/recheck`).
/// Gọi sau khi người dùng đã mở link xác minh trên trình duyệt.
pub async fn handle_agy_verification_recheck() -> Json<AgyVerificationRecheckResponse> {
    recheck_verification_response(AccountKey::Main).await
}

/// `POST /api/agy/sandbox/accounts/:id/verification/recheck`: như bản của tài khoản chính nhưng cho đúng
/// tài khoản sandbox (hub và trạng thái xác minh cô lập theo tài khoản).
pub async fn handle_agy_sandbox_verification_recheck(
    Path(id): Path<String>,
) -> Json<AgyVerificationRecheckResponse> {
    let key = tokio::task::spawn_blocking(move || sandbox_key(&id))
        .await
        .unwrap_or_else(|_| Err("Không xử lý được yêu cầu xác minh agy".to_string()));
    match key {
        Ok(key) => recheck_verification_response(key).await,
        Err(error) => Json(AgyVerificationRecheckResponse {
            ok: false,
            verified: false,
            verification_url: String::new(),
            message: String::new(),
            error,
        }),
    }
}

async fn recheck_verification_response(key: AccountKey) -> Json<AgyVerificationRecheckResponse> {
    let url_key = key.clone();
    let res =
        tokio::task::spawn_blocking(move || crate::agy_account::recheck_verification_for(&key))
            .await;
    match res {
        Ok(Ok(None)) => Json(AgyVerificationRecheckResponse {
            ok: true,
            verified: true,
            verification_url: String::new(),
            message: "Tài khoản Antigravity đã được xác minh.".to_string(),
            error: String::new(),
        }),
        Ok(Ok(Some(info))) => Json(AgyVerificationRecheckResponse {
            ok: true,
            verified: false,
            verification_url: info.url,
            message: info.message,
            error: String::new(),
        }),
        Ok(Err(e)) => Json(AgyVerificationRecheckResponse {
            ok: false,
            verified: false,
            verification_url: crate::agy_account::verification_required_for(&url_key)
                .map(|v| v.url)
                .unwrap_or_default(),
            message: String::new(),
            error: e,
        }),
        Err(_) => Json(AgyVerificationRecheckResponse {
            ok: false,
            verified: false,
            verification_url: String::new(),
            message: String::new(),
            error: "Không kiểm tra được trạng thái xác minh agy".to_string(),
        }),
    }
}
