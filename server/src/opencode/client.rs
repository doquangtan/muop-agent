use reqwest::{Method, Response, StatusCode};
use serde_json::Value;
use std::{net::Ipv4Addr, sync::Arc, time::Duration};
use zeroize::Zeroizing;

#[derive(Clone)]
pub struct Client {
    http: reqwest::Client,
    base: String,
    password: Arc<Zeroizing<String>>,
}

impl Client {
    pub(super) fn new(port: u16, password: String) -> Result<Self, String> {
        let http = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(10))
            .build()
            .map_err(|_| "Không tạo được kết nối OpenCode")?;
        Ok(Self {
            http,
            base: format!("http://{}:{port}", Ipv4Addr::LOCALHOST),
            password: Arc::new(Zeroizing::new(password)),
        })
    }

    fn request(&self, method: Method, path: &str) -> Result<reqwest::RequestBuilder, String> {
        if !path.starts_with('/') {
            return Err("Đường dẫn OpenCode phải bắt đầu bằng /".into());
        }
        Ok(self
            .http
            .request(method, format!("{}{path}", self.base))
            .basic_auth("opencode", Some(self.password.as_str())))
    }

    async fn send(request: reqwest::RequestBuilder) -> Result<Response, String> {
        let response = request
            .send()
            .await
            .map_err(|_| "Không liên lạc được với OpenCode")?;
        if !response.status().is_success() {
            return Err(format!(
                "OpenCode trả về lỗi HTTP {}",
                response.status().as_u16()
            ));
        }
        Ok(response)
    }

    async fn json(
        &self,
        method: Method,
        path: &str,
        body: Option<&Value>,
    ) -> Result<Value, String> {
        let mut request = self.request(method, path)?.timeout(Duration::from_secs(30));
        if let Some(body) = body {
            request = request.json(body);
        }
        let response = Self::send(request).await?;
        if response.status() == StatusCode::NO_CONTENT {
            return Ok(Value::Null);
        }
        response
            .json()
            .await
            .map_err(|_| "OpenCode trả về JSON không hợp lệ".into())
    }

    pub async fn get(&self, path: &str) -> Result<Value, String> {
        self.json(Method::GET, path, None).await
    }
    pub async fn post(&self, path: &str, body: &Value) -> Result<Value, String> {
        self.json(Method::POST, path, Some(body)).await
    }
    pub async fn patch(&self, path: &str, body: &Value) -> Result<Value, String> {
        self.json(Method::PATCH, path, Some(body)).await
    }
    pub async fn delete(&self, path: &str) -> Result<Value, String> {
        self.json(Method::DELETE, path, None).await
    }

    /// Đọc bằng Response::bytes_stream(). Không đặt thời hạn cho luồng SSE.
    pub async fn stream_events(&self) -> Result<Response, String> {
        let response = Self::send(
            self.request(Method::GET, "/api/event")?
                .header(reqwest::header::ACCEPT, "text/event-stream"),
        )
        .await?;
        if !response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.starts_with("text/event-stream"))
        {
            return Err("OpenCode không trả về luồng sự kiện SSE".into());
        }
        Ok(response)
    }

    async fn list(&self, path: &str) -> Result<Vec<Value>, String> {
        let mut response = self.get(path).await?;
        match response["data"].take() {
            Value::Array(items) => Ok(items),
            _ => Err("Danh sách OpenCode không hợp lệ".into()),
        }
    }

    pub async fn list_models(&self) -> Result<Vec<Value>, String> {
        self.list("/api/model").await
    }
    pub async fn list_providers(&self) -> Result<Vec<Value>, String> {
        self.list("/api/provider").await
    }
}
