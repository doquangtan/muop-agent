use crate::files::ops::{self, FileOpError};
use crate::models::*;
use axum::{
    body::Body,
    extract::{rejection::JsonRejection, Query},
    http::{header, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use chrono::{DateTime, Utc};
use serde_json::json;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::SystemTime;

const MAX_PREVIEW_BYTES: usize = 5 * 1024 * 1024;

async fn run_file_operation<T: Send + 'static>(
    operation: impl FnOnce() -> Result<T, FileOpError> + Send + 'static,
) -> Result<T, FileOpError> {
    // Giữ kiểm tra mtime và cập nhật đường dẫn trong cùng một lượt thao tác API.
    static FILE_OPERATIONS: Mutex<()> = Mutex::new(());
    tokio::task::spawn_blocking(move || {
        let _guard = FILE_OPERATIONS
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        operation()
    })
    .await
    .map_err(|_| FileOpError::new("io_error", "Không thể hoàn tất thao tác tệp"))?
}

pub async fn handle_file_write(
    request: Result<Json<ServerFileWriteRequest>, JsonRejection>,
) -> Json<ServerFileWriteResponse> {
    let Json(request) = match request {
        Ok(request) => request,
        Err(error) if error.status() == StatusCode::PAYLOAD_TOO_LARGE => {
            return Json(file_write_response(
                String::new(),
                0,
                Err(FileOpError::new(
                    "too_large",
                    "Yêu cầu ghi vượt quá giới hạn dung lượng",
                )),
            ));
        }
        Err(_) => {
            return Json(file_write_response(
                String::new(),
                0,
                Err(FileOpError::new(
                    "invalid_request",
                    "Yêu cầu JSON ghi tệp không hợp lệ",
                )),
            ));
        }
    };
    let path = request.path.clone();
    let size = request.content.len() as u64;
    let result = run_file_operation(move || {
        ops::write_file(
            &request.path,
            &request.content,
            request.expected_mtime_ms,
            request.create,
            request.create_only,
        )
    })
    .await;
    Json(file_write_response(path, size, result))
}

fn file_write_response(
    path: String,
    size: u64,
    result: Result<i64, FileOpError>,
) -> ServerFileWriteResponse {
    match result {
        Ok(mtime_ms) => ServerFileWriteResponse {
            status: Ok(()).into(),
            path,
            size,
            mtime_ms,
            conflict: false,
        },
        Err(error) => ServerFileWriteResponse {
            size: 0,
            mtime_ms: error.mtime_ms,
            conflict: error.code == "conflict",
            status: Err(error).into(),
            path,
        },
    }
}

pub async fn handle_file_create(
    Json(request): Json<ServerFileCreateRequest>,
) -> Json<ServerFileCreateResponse> {
    let path = request.path.clone();
    let result = run_file_operation(move || ops::create_path(&request.path, &request.kind)).await;
    Json(ServerFileCreateResponse {
        status: result.into(),
        path,
    })
}

pub async fn handle_file_rename(
    Json(request): Json<ServerFileRenameRequest>,
) -> Json<ServerFileRenameResponse> {
    let from = request.from.clone();
    let to = request.to.clone();
    let result = run_file_operation(move || ops::rename_path(&request.from, &request.to)).await;
    Json(ServerFileRenameResponse {
        status: result.into(),
        from,
        to,
    })
}

pub async fn handle_file_delete(
    Json(request): Json<ServerFileDeleteRequest>,
) -> Json<ServerFileDeleteResponse> {
    let path = request.path.clone();
    let result =
        run_file_operation(move || ops::delete_path(&request.path, request.permanent)).await;
    Json(ServerFileDeleteResponse {
        path,
        trashed: result.as_ref().is_ok_and(|&trashed| trashed),
        status: result.map(|_| ()).into(),
    })
}

pub async fn handle_files_list(Query(params): Query<HashMap<String, String>>) -> impl IntoResponse {
    // Mặc định mở ở thư mục home của người chạy server (không phải thư mục project)
    let home = std::env::var("HOME").unwrap_or_else(|_| "/".to_string());
    let raw_path = params
        .get("path")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or(&home);
    let show_hidden = params
        .get("showHidden")
        .map(|s| s == "true" || s == "1")
        .unwrap_or(false);

    let target_path = PathBuf::from(raw_path);
    let canonical = fs::canonicalize(&target_path).unwrap_or(target_path);

    if !canonical.exists() || !canonical.is_dir() {
        return (
            StatusCode::BAD_REQUEST,
            Json(ServerDirListResponse {
                ok: false,
                current_path: canonical.to_string_lossy().to_string(),
                parent_path: String::new(),
                entries: Vec::new(),
                error: "Thư mục không tồn tại hoặc không hợp lệ".to_string(),
            }),
        );
    }

    let parent_path = canonical
        .parent()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();

    let mut entries = Vec::new();
    if let Ok(read_dir) = fs::read_dir(&canonical) {
        for item in read_dir.flatten() {
            let p = item.path();
            let name = match p.file_name().and_then(|n| n.to_str()) {
                Some(s) => s.to_string(),
                None => continue,
            };
            if !show_hidden && name.starts_with('.') {
                continue;
            }
            if let Ok(meta) = fs::metadata(&p) {
                let modified: DateTime<Utc> =
                    meta.modified().unwrap_or(SystemTime::UNIX_EPOCH).into();
                let mode = meta.permissions().mode();
                let perms = format_unix_mode(mode, meta.is_dir());
                entries.push(ServerFileEntry {
                    name,
                    path: p.to_string_lossy().to_string(),
                    is_dir: meta.is_dir(),
                    size: if meta.is_dir() { 0 } else { meta.len() },
                    modified_at: modified.to_rfc3339(),
                    permissions: perms,
                });
            }
        }
    }

    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });

    (
        StatusCode::OK,
        Json(ServerDirListResponse {
            ok: true,
            current_path: canonical.to_string_lossy().to_string(),
            parent_path,
            entries,
            error: String::new(),
        }),
    )
}

pub fn format_unix_mode(mode: u32, is_dir: bool) -> String {
    let mut s = String::with_capacity(10);
    s.push(if is_dir { 'd' } else { '-' });
    let flags = [
        (0o400, 'r'),
        (0o200, 'w'),
        (0o100, 'x'),
        (0o040, 'r'),
        (0o020, 'w'),
        (0o010, 'x'),
        (0o004, 'r'),
        (0o002, 'w'),
        (0o001, 'x'),
    ];
    for (bit, ch) in flags {
        s.push(if mode & bit != 0 { ch } else { '-' });
    }
    s
}

pub async fn handle_file_read(
    Query(mut params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let path = match params.remove("path") {
        Some(raw) if !raw.is_empty() => match ops::normalize_path(&raw) {
            Ok(path) => path,
            Err(error) => return file_read_error(StatusCode::BAD_REQUEST, raw, error.message),
        },
        _ => {
            return file_read_error(
                StatusCode::BAD_REQUEST,
                String::new(),
                "Thiếu đường dẫn tệp (path)".to_string(),
            )
        }
    };
    tokio::task::spawn_blocking(move || read_file(&path))
        .await
        .unwrap_or_else(|_| {
            file_read_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                String::new(),
                "Không thể hoàn tất thao tác đọc tệp".to_string(),
            )
        })
}

fn file_read_error(
    status: StatusCode,
    path: String,
    error: String,
) -> (StatusCode, Json<ServerFileReadResponse>) {
    (
        status,
        Json(ServerFileReadResponse {
            path,
            error,
            ..Default::default()
        }),
    )
}

fn read_file(file_path: &Path) -> (StatusCode, Json<ServerFileReadResponse>) {
    let path_text = file_path.to_string_lossy();
    let raw_path = path_text.as_ref();
    let name = file_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file")
        .to_string();

    // Tệp đã bị xóa khỏi working tree nhưng vẫn có diff trong Git so với HEAD
    if !file_path.exists() || !file_path.is_file() {
        let mut deleted_diff = String::new();
        let mut search_dir = file_path.parent();
        while let Some(d) = search_dir {
            if d.is_dir() {
                if let Ok(out) = Command::new("git")
                    .args(["diff", "HEAD", "--", raw_path])
                    .current_dir(d)
                    .output()
                {
                    if out.status.success() {
                        deleted_diff = String::from_utf8_lossy(&out.stdout).to_string();
                    }
                }
                break;
            }
            search_dir = d.parent();
        }
        if !deleted_diff.trim().is_empty() {
            return (
                StatusCode::OK,
                Json(ServerFileReadResponse {
                    ok: true,
                    path: raw_path.to_string(),
                    name,
                    git_diff: deleted_diff,
                    ..Default::default()
                }),
            );
        }
        return file_read_error(
            StatusCode::NOT_FOUND,
            raw_path.to_string(),
            "Tệp không tồn tại trên server".to_string(),
        );
    }

    let ext = file_path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();
    let is_image = matches!(
        ext.as_str(),
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "bmp" | "ico" | "svg"
    );

    // Chạy git diff nếu file nằm trong git repository
    let mut git_diff = String::new();
    if let Some(parent_dir) = file_path.parent() {
        if let Ok(out) = Command::new("git")
            .args(["diff", "HEAD", "--", raw_path])
            .current_dir(parent_dir)
            .output()
        {
            if out.status.success() {
                git_diff = String::from_utf8_lossy(&out.stdout).to_string();
            }
        }
    }

    let preview = (|| -> std::io::Result<_> {
        let file = File::open(file_path)?;
        let metadata = file.metadata()?;
        let mut bytes = Vec::new();
        file.take((MAX_PREVIEW_BYTES + 1) as u64)
            .read_to_end(&mut bytes)?;
        Ok((metadata, bytes))
    })();
    match preview {
        Ok((metadata, mut bytes)) => {
            let truncated = bytes.len() > MAX_PREVIEW_BYTES;
            bytes.truncate(MAX_PREVIEW_BYTES);
            let is_binary = if is_image && ext != "svg" {
                true
            } else {
                bytes.iter().take(512).any(|&b| b == 0)
            };
            let content = if is_binary {
                String::new()
            } else {
                String::from_utf8_lossy(&bytes).to_string()
            };
            // Nếu file mới chưa được git theo dõi (untracked), tạo diff mới để tab Diff hiển thị đầy đủ
            if git_diff.trim().is_empty() && !is_binary && !content.is_empty() {
                if let Some(parent_dir) = file_path.parent() {
                    let is_untracked = Command::new("git")
                        .args(["status", "--porcelain=v1", "--", raw_path])
                        .current_dir(parent_dir)
                        .output()
                        .ok()
                        .filter(|o| o.status.success())
                        .is_some_and(|o| {
                            let s = String::from_utf8_lossy(&o.stdout);
                            s.starts_with("??") || s.starts_with("A ")
                        });
                    if is_untracked {
                        let lines: Vec<&str> = content.lines().collect();
                        let mut synthetic = format!(
                            "--- /dev/null\n+++ b/{}\n@@ -0,0 +1,{} @@\n",
                            name,
                            lines.len()
                        );
                        for l in lines.iter().take(2000) {
                            synthetic.push('+');
                            synthetic.push_str(l);
                            synthetic.push('\n');
                        }
                        git_diff = synthetic;
                    }
                }
            }
            (
                StatusCode::OK,
                Json(ServerFileReadResponse {
                    ok: true,
                    path: raw_path.to_string(),
                    name,
                    size: metadata.len(),
                    mtime_ms: ops::mtime_ms(&metadata),
                    truncated,
                    is_binary,
                    is_image,
                    content,
                    git_diff,
                    error: String::new(),
                }),
            )
        }
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ServerFileReadResponse {
                ok: false,
                path: raw_path.to_string(),
                name,
                is_image,
                git_diff,
                error: format!("Không thể đọc tệp: {}", e),
                ..Default::default()
            }),
        ),
    }
}

pub async fn handle_file_download(Query(params): Query<HashMap<String, String>>) -> Response {
    let raw_path = match params
        .get("path")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
    {
        Some(p) => p,
        None => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({ "ok": false, "error": "Thiếu đường dẫn file (path)" })),
            )
                .into_response();
        }
    };

    let file_path = Path::new(raw_path);
    if !file_path.exists() || !file_path.is_file() {
        return (
            StatusCode::NOT_FOUND,
            Json(json!({ "ok": false, "error": "Tệp không tồn tại trên server" })),
        )
            .into_response();
    }

    let filename = file_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("download.bin")
        .replace('"', "");

    let ext = file_path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();
    let mime = match ext.as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "bmp" => "image/bmp",
        "ico" => "image/x-icon",
        "md" | "markdown" => "text/markdown; charset=utf-8",
        "json" => "application/json",
        "txt" | "log" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    };

    // Lấy kích thước file để gửi Content-Length (giúp client hiển thị progress đúng)
    let file_size = match tokio::fs::metadata(file_path).await {
        Ok(m) => m.len(),
        Err(e) => {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({ "ok": false, "error": format!("Không đọc được metadata: {}", e) })),
            )
                .into_response();
        }
    };

    // Mở file và stream trực tiếp ra response — không load toàn bộ vào RAM
    match tokio::fs::File::open(file_path).await {
        Ok(file) => {
            let stream = tokio_util::io::ReaderStream::new(file);
            let body = Body::from_stream(stream);
            Response::builder()
                .status(StatusCode::OK)
                .header(header::CONTENT_TYPE, mime)
                .header(
                    header::CONTENT_DISPOSITION,
                    format!("inline; filename=\"{}\"", filename),
                )
                .header(header::CONTENT_LENGTH, file_size.to_string())
                .header(header::CACHE_CONTROL, "no-cache")
                .body(body)
                .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
        }
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": format!("Không thể mở tệp: {}", e) })),
        )
            .into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::to_bytes, extract::DefaultBodyLimit, http::Request, routing::post, Router};
    use tower::Service;

    #[tokio::test]
    async fn write_create_only_returns_exists_without_overwriting() {
        let mut app: Router = Router::new().route("/api/files/write", post(handle_file_write));
        let path = std::env::temp_dir().join(format!("muop-write-{}.txt", uuid::Uuid::new_v4()));
        let mut responses = Vec::new();
        for content in ["giữ nguyên", "ghi đè"] {
            let body = json!({
                "path": path,
                "content": content,
                "createOnly": true,
                "expectedMtimeMs": -1
            });
            let request = Request::post("/api/files/write")
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(body.to_string()))
                .unwrap();
            let response = app.call(request).await.unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            let bytes = to_bytes(response.into_body(), 1024).await.unwrap();
            responses.push(serde_json::from_slice::<serde_json::Value>(&bytes).unwrap());
        }
        let contents = fs::read_to_string(&path).unwrap();
        fs::remove_file(&path).unwrap();
        assert_eq!(responses[0]["ok"], true);
        assert_eq!(responses[1]["ok"], false);
        assert_eq!(responses[1]["errorCode"], "exists");
        assert_eq!(responses[1]["conflict"], false);
        assert_eq!(responses[1]["error"], "Đường dẫn đích đã tồn tại");
        assert_eq!(contents, "giữ nguyên");
    }

    #[tokio::test]
    async fn write_accepts_large_json_and_reports_business_errors() {
        let mut app: Router = Router::new().route(
            "/api/files/write",
            post(handle_file_write).layer(DefaultBodyLimit::max(ops::MAX_WRITE_BODY_BYTES)),
        );
        let path = std::env::temp_dir().join(format!("muop-write-{}.txt", uuid::Uuid::new_v4()));
        let mut responses = Vec::new();
        for size in [2 * 1024 * 1024 + 1, ops::MAX_WRITE_BYTES + 1] {
            let request = Request::post("/api/files/write")
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(
                    json!({"path": path, "content": "x".repeat(size), "create": true}).to_string(),
                ))
                .unwrap();
            let response = app.call(request).await.unwrap();
            let status = response.status();
            let body = to_bytes(response.into_body(), 1024).await.unwrap();
            responses.push((
                status,
                serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            ));
        }
        let metadata = fs::metadata(&path).unwrap();
        fs::remove_file(&path).unwrap();

        let [(written_status, written), (rejected_status, rejected)] = responses.as_slice() else {
            panic!("Thiếu kết quả thao tác ghi");
        };
        assert_eq!(*written_status, StatusCode::OK);
        assert_eq!(written["ok"], true);
        assert_eq!(written["size"], 2 * 1024 * 1024 + 1);
        assert_eq!(written["mtimeMs"], ops::mtime_ms(&metadata));
        assert_eq!(metadata.len(), 2 * 1024 * 1024 + 1);
        assert_eq!(*rejected_status, StatusCode::OK);
        assert_eq!(rejected["ok"], false);
        assert_eq!(rejected["errorCode"], "too_large");
    }

    #[test]
    fn read_returns_complete_two_mib_and_flags_bounded_preview() {
        let path = std::env::temp_dir().join(format!("muop-read-{}.txt", uuid::Uuid::new_v4()));
        let results = [2 * 1024 * 1024, MAX_PREVIEW_BYTES + 1].map(|size| {
            fs::write(&path, vec![b'x'; size]).unwrap();
            let modified = ops::mtime_ms(&fs::metadata(&path).unwrap());
            (size, modified, read_file(&path))
        });
        fs::remove_file(&path).unwrap();

        for (size, modified, (status, Json(response))) in results {
            assert_eq!(status, StatusCode::OK);
            assert_eq!(response.size, size as u64);
            assert_eq!(response.mtime_ms, modified);
            assert_eq!(response.content.len(), size.min(MAX_PREVIEW_BYTES));
            assert_eq!(response.truncated, size > MAX_PREVIEW_BYTES);
        }
    }
}
