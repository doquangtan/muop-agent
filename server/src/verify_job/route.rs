//! Định tuyến job kiểm tra: project trên máy này chạy local; project là điểm mount (máy phụ) thì chuyển
//! sang máy gốc qua cùng API `/api/verify/*`. Mã job trả về có dạng `<địa chỉ máy gốc>#<id>` để
//! `status`/`cancel` biết phải hỏi máy nào.

use std::time::Duration;

use serde_json::{json, Value};

use super::{cancel_local, start_local, status_local};

const REMOTE_TIMEOUT: Duration = Duration::from_secs(15);

fn trim_slash(p: &str) -> &str {
    p.trim().trim_end_matches('/')
}

/// Mount nào có điểm mount đúng bằng `project_path`: trả về (địa chỉ máy gốc, đường dẫn project trên máy gốc)
fn origin_of_mount(project_path: &str) -> Result<(String, String), String> {
    let want = trim_slash(project_path);
    let entry = crate::fsmount::list_mounts()
        .into_iter()
        .find(|m| trim_slash(&m.mount_point) == want)
        .ok_or_else(|| "Điểm mount không còn trong bảng mount".to_string())?;
    if entry.origin.trim().is_empty() {
        return Err("Chưa biết địa chỉ máy gốc của điểm mount này".into());
    }
    Ok((
        entry.origin.trim_end_matches('/').to_string(),
        entry.project_path,
    ))
}

fn split_job_id(job_id: &str) -> Option<(&str, &str)> {
    job_id.split_once('#')
}

async fn post_origin(base: &str, path: &str, body: Value) -> Value {
    let url = format!("{base}{path}");
    let client = reqwest::Client::new();
    match client
        .post(&url)
        .json(&body)
        .timeout(REMOTE_TIMEOUT)
        .send()
        .await
    {
        Ok(resp) => resp.json::<Value>().await.unwrap_or_else(
            |e| json!({ "ok": false, "error": format!("Máy gốc trả về lỗi: {e}") }),
        ),
        Err(e) => json!({ "ok": false, "error": format!("Không gọi được máy gốc: {e}") }),
    }
}

async fn get_origin(base: &str, path: &str, id: &str) -> Value {
    let url = format!("{base}{path}");
    let client = reqwest::Client::new();
    match client
        .get(&url)
        .query(&[("id", id)])
        .timeout(REMOTE_TIMEOUT)
        .send()
        .await
    {
        Ok(resp) => resp.json::<Value>().await.unwrap_or_else(
            |e| json!({ "ok": false, "error": format!("Máy gốc trả về lỗi: {e}") }),
        ),
        Err(e) => json!({ "ok": false, "error": format!("Không gọi được máy gốc: {e}") }),
    }
}

/// Gắn địa chỉ máy gốc vào mã job để các lần hỏi sau biết đường
fn tag_job_id(base: &str, mut v: Value) -> Value {
    if let Some(id) = v.get("jobId").and_then(Value::as_str).map(str::to_string) {
        v["jobId"] = json!(format!("{base}#{id}"));
    }
    v
}

pub async fn start_routed(project_path: String) -> Value {
    if crate::fsmount::is_mount_path(&project_path) {
        return match origin_of_mount(&project_path) {
            Err(e) => json!({ "ok": false, "error": e }),
            Ok((base, origin_project)) => {
                let v = post_origin(
                    &base,
                    "/api/verify/start",
                    json!({ "projectPath": origin_project }),
                )
                .await;
                tag_job_id(&base, v)
            }
        };
    }
    tokio::task::spawn_blocking(move || start_local(&project_path))
        .await
        .unwrap_or_else(|e| json!({ "ok": false, "error": format!("lỗi nội bộ: {e}") }))
}

pub async fn status_routed(job_id: String) -> Value {
    match split_job_id(&job_id) {
        Some((base, id)) => {
            let v = get_origin(base, "/api/verify/status", id).await;
            tag_job_id(base, v)
        }
        None => status_local(&job_id),
    }
}

pub async fn cancel_routed(job_id: String) -> Value {
    match split_job_id(&job_id) {
        Some((base, id)) => post_origin(base, "/api/verify/cancel", json!({ "id": id })).await,
        None => cancel_local(&job_id),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn job_id_with_origin_is_split() {
        assert_eq!(
            split_job_id("http://192.168.31.96:8787#123-4"),
            Some(("http://192.168.31.96:8787", "123-4"))
        );
        assert_eq!(split_job_id("123-4"), None);
    }

    #[test]
    fn tagging_keeps_origin_in_job_id() {
        let v = tag_job_id("http://h:8787", json!({"ok": true, "jobId": "9-1"}));
        assert_eq!(v["jobId"], "http://h:8787#9-1");
        let e = tag_job_id("http://h:8787", json!({"ok": false, "error": "x"}));
        assert!(e.get("jobId").is_none());
    }
}
