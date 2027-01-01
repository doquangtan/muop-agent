//! OpenCode v2 gửi JSON trong data của SSE toàn máy chủ. Chỉ nhận sự kiện
//! của session đang theo dõi, kể cả form.created có sessionID lồng trong form.
use futures_util::TryStreamExt;
use serde_json::Value;
use tokio::io::{AsyncBufRead, AsyncBufReadExt, Lines};
use tokio_util::io::StreamReader;

pub struct Events {
    lines: Lines<Box<dyn AsyncBufRead + Send + Unpin>>,
    data: String,
}

impl Events {
    pub async fn connect(client: &super::client::Client) -> Result<Self, String> {
        let response = client.stream_events().await?;
        let stream = response.bytes_stream().map_err(std::io::Error::other);
        let reader: Box<dyn AsyncBufRead + Send + Unpin> = Box::new(StreamReader::new(stream));
        Ok(Self {
            lines: reader.lines(),
            data: String::new(),
        })
    }

    pub async fn next(&mut self, sid: &str) -> Option<Event> {
        while let Ok(Some(line)) = self.lines.next_line().await {
            if let Some(value) = line.strip_prefix("data:") {
                self.data.push_str(value.trim_start());
                self.data.push('\n');
            } else if line.is_empty() {
                let result = parse(&self.data, sid);
                self.data.clear();
                if result.is_some() {
                    return result;
                }
            }
        }
        None
    }
}

#[derive(Debug, PartialEq)]
pub enum Event {
    Text(String),
    Thinking(String),
    ToolName(String, String),
    ToolCall(Value),
    ToolResult(Value, bool),
    Step(Value),
    Status(&'static str),
    Permission(Value),
    Form(Value),
    Replied(String),
    Done,
    Interrupted,
    Failed(Value),
}

pub fn parse(raw: &str, sid: &str) -> Option<Event> {
    let mut v: Value = serde_json::from_str(raw).ok()?;
    let mut d = v.get_mut("data")?.take();
    let kind = v["type"].as_str()?;
    if kind == "form.created" && d["form"].is_object() {
        d = d["form"].take();
    }
    if d["sessionID"].as_str() != Some(sid) {
        return None;
    }
    Some(match kind {
        "session.text.delta" => Event::Text(d["delta"].as_str()?.into()),
        "session.reasoning.delta" => Event::Thinking(d["delta"].as_str()?.into()),
        "session.compaction.delta" => Event::Thinking(d["text"].as_str()?.into()),
        "session.tool.input.started" => {
            Event::ToolName(d["id"].as_str()?.into(), d["name"].as_str()?.into())
        }
        "session.tool.called" => Event::ToolCall(d),
        "session.tool.success" | "session.tool.failed" => {
            Event::ToolResult(d, kind.ends_with("success"))
        }
        "session.step.ended" => Event::Step(d),
        "session.retry.scheduled" => Event::Status("retry"),
        "session.compaction.started" => Event::Status("compacting"),
        "session.execution.started" | "session.step.started" => Event::Status("thinking"),
        "permission.asked" => Event::Permission(d),
        "form.created" => Event::Form(d),
        "permission.replied" => {
            Event::Replied(d["requestID"].as_str().or_else(|| d["id"].as_str())?.into())
        }
        "form.replied" | "form.cancelled" => Event::Replied(d["id"].as_str()?.into()),
        "session.execution.succeeded" => Event::Done,
        "session.execution.failed" => Event::Failed(d["error"].take()),
        "session.execution.interrupted" => Event::Interrupted,
        _ => return None,
    })
}

#[test]
fn opencode_sse_chat_events() {
    use serde_json::json;
    for (ty, event) in [
        ("session.text.delta", Event::Text("Mướp".into())),
        ("session.reasoning.delta", Event::Thinking("Mướp".into())),
        (
            "session.compaction.delta",
            Event::Thinking("Tóm tắt".into()),
        ),
        (
            "session.tool.input.started",
            Event::ToolName("x".into(), "edit".into()),
        ),
        ("session.retry.scheduled", Event::Status("retry")),
        ("session.compaction.started", Event::Status("compacting")),
        ("session.execution.started", Event::Status("thinking")),
        ("session.step.started", Event::Status("thinking")),
        ("session.execution.succeeded", Event::Done),
        ("session.execution.interrupted", Event::Interrupted),
        (
            "session.execution.failed",
            Event::Failed(json!({"status":429})),
        ),
    ] {
        let s = json!({"type":ty,"data":{"sessionID":"a","delta":"Mướp","text":"Tóm tắt","id":"x","name":"edit","error":{"status":429}}}).to_string();
        assert_eq!(parse(&s, "a"), Some(event));
        assert_eq!(parse(&s, "b"), None);
    }
    let form = json!({"id":"f","sessionID":"a"});
    assert_eq!(
        parse(
            &json!({"type":"form.created","data":{"form":form}}).to_string(),
            "a"
        ),
        Some(Event::Form(form))
    );
    assert_eq!(
        parse(
            &json!({"type":"permission.replied","data":{"sessionID":"a","requestID":"per_1","reply":"once"}}).to_string(),
            "a"
        ),
        Some(Event::Replied("per_1".into()))
    );
    assert_eq!(
        parse(
            &json!({"type":"form.replied","data":{"sessionID":"a","id":"frm_1","answer":{}}})
                .to_string(),
            "a"
        ),
        Some(Event::Replied("frm_1".into()))
    );
    assert_eq!(
        parse(
            &json!({"type":"form.cancelled","data":{"sessionID":"a","id":"frm_2"}}).to_string(),
            "a"
        ),
        Some(Event::Replied("frm_2".into()))
    );
}
