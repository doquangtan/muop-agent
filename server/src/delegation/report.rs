use serde::{Deserialize, Serialize};
use std::ops::{Deref, DerefMut};

const OPEN: &str = "<muop-report>";
const CLOSE: &str = "</muop-report>";

/// Báo cáo cấu trúc từ `<muop-report>...</muop-report>`, mở rộng từ `models::TaskReport`
/// với danh sách khuyến nghị (`recommendations`, mặc định rỗng để tương thích báo cáo cũ).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskReport {
    #[serde(flatten)]
    pub core: crate::models::TaskReport,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub recommendations: Vec<String>,
}

impl TaskReport {
    pub fn fallback_done(summary: String, files_changed: Vec<String>) -> Self {
        Self {
            core: crate::models::TaskReport {
                status: "done".to_string(),
                summary,
                files_changed,
                checks: Vec::new(),
                issues: Vec::new(),
            },
            recommendations: Vec::new(),
        }
    }
}

impl Deref for TaskReport {
    type Target = crate::models::TaskReport;

    fn deref(&self) -> &Self::Target {
        &self.core
    }
}

impl DerefMut for TaskReport {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.core
    }
}

/// Xác định task có phải vai trò kiểm thử (tester/test/qa/review hoặc gợi ý vai trò chứa `tester`).
pub(super) fn is_tester_role(role: &str, preferred_role_hint: &str) -> bool {
    let normalized = role.trim().to_ascii_lowercase();
    matches!(normalized.as_str(), "tester" | "test" | "qa" | "review")
        || preferred_role_hint
            .trim()
            .to_ascii_lowercase()
            .contains("tester")
}

pub(super) fn worker_prompt(prompt: &str) -> String {
    format!(
        "{prompt}\n\nKết thúc câu trả lời bằng một khối báo cáo JSON theo mẫu sau:\n\
         <muop-report>{{\"status\":\"done\",\"summary\":\"\",\"filesChanged\":[],\"checks\":[],\"issues\":[],\"recommendations\":[]}}</muop-report>\n\
         Chọn status: done nếu đã xong, blocked nếu cần gỡ vướng, failed nếu không hoàn thành."
    )
}

pub fn parse_report(text: &str) -> Option<TaskReport> {
    let (before_close, _) = text.rsplit_once(CLOSE)?;
    let (_, raw) = before_close.rsplit_once(OPEN)?;
    let raw = raw.trim();
    let raw = match raw.strip_prefix("```") {
        Some(fenced) => fenced.split_once('\n')?.1.trim_end().strip_suffix("```")?,
        None => raw,
    };
    let mut report: TaskReport = serde_json::from_str(raw)
        .or_else(|_| serde_json::from_str(&remove_trailing_commas(raw)))
        .ok()?;
    report.status = report.status.trim().to_ascii_lowercase();
    matches!(report.status.as_str(), "done" | "blocked" | "failed").then_some(report)
}

fn remove_trailing_commas(raw: &str) -> String {
    let mut result = String::with_capacity(raw.len());
    let mut in_string = false;
    let mut escaped = false;
    for (index, ch) in raw.char_indices() {
        if in_string {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
        } else if ch == '"' {
            in_string = true;
        } else if ch == ',' && raw[index + 1..].trim_start().starts_with(['}', ']']) {
            continue;
        }
        result.push(ch);
    }
    result
}

pub fn strip_report(text: &str) -> String {
    let mut rest = text;
    let mut out = String::new();
    while let Some((before, after_open)) = rest.split_once(OPEN) {
        out.push_str(before);
        let Some((_, after_close)) = after_open.split_once(CLOSE) else {
            // Worker bị ngắt có thể để lại phần JSON dở dang cuối câu trả lời.
            return out;
        };
        rest = after_close;
    }
    out.push_str(rest);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_last_report_and_strips_every_block() {
        let raw = concat!(
            "Bước một <muop-report>{\"status\":\"done\"}</muop-report>",
            "bước hai <muop-report>{\"status\":\"blocked\",\"summary\":\"Cần dữ liệu\",",
            "\"filesChanged\":[\"src/main.rs\"],\"checks\":[\"cargo check\"],\"issues\":[\"Thiếu dữ liệu\"]}</muop-report>"
        );
        let report = parse_report(raw).unwrap();
        assert_eq!(report.status, "blocked");
        assert_eq!(report.summary, "Cần dữ liệu");
        assert_eq!(report.files_changed, ["src/main.rs"]);
        assert_eq!(report.checks, ["cargo check"]);
        assert_eq!(report.issues, ["Thiếu dữ liệu"]);
        assert_eq!(strip_report(raw), "Bước một bước hai ");
    }

    #[test]
    fn accepts_fenced_json_with_trailing_commas_and_missing_optional_fields() {
        let raw = "<muop-report>\n```json\n{\"status\":\" DONE \",\"summary\":\"Giữ ,} và \\\"\",\"checks\":[\"cargo check\",],}\n```\n</muop-report>";
        let report = parse_report(raw).unwrap();
        assert_eq!(report.status, "done");
        assert_eq!(report.summary, "Giữ ,} và \"");
        assert_eq!(report.checks, ["cargo check"]);
        assert!(report.files_changed.is_empty());
    }

    #[test]
    fn invalid_or_incomplete_report_is_ignored() {
        let text = "Xong";
        assert!(parse_report(text).is_none());
        assert_eq!(strip_report(text), text);
        assert!(parse_report("<muop-report>{\"status\":\"done\"}").is_none());
        assert_eq!(strip_report("Xong<muop-report>{\"status\":"), text);
        assert!(parse_report("<muop-report>{\"status\":\"unknown\"}</muop-report>").is_none());
        let broken = "<muop-report>{\"status\":</muop-report>";
        assert!(parse_report(broken).is_none());
        assert!(parse_report(&format!(
            "<muop-report>{{\"status\":\"done\"}}</muop-report>{broken}"
        ))
        .is_none());
        assert_eq!(strip_report(&format!("{text}{broken}")), text);
    }

    #[test]
    fn parses_report_with_and_without_recommendations_and_updates_worker_prompt() {
        let with_recs = concat!(
            "<muop-report>{\"status\":\"failed\",\"summary\":\"1 test fail\",",
            "\"filesChanged\":[],\"checks\":[\"cargo test -> 1 failed\"],",
            "\"issues\":[\"src/calc.rs:12 expected 4 got 5\"],",
            "\"recommendations\":[\"Sửa hàm add trong src/calc.rs\",\"Giao coder sửa rồi test lại\"]}",
            "</muop-report>"
        );
        let parsed = parse_report(with_recs).unwrap();
        assert_eq!(parsed.status, "failed");
        assert_eq!(
            parsed.recommendations,
            [
                "Sửa hàm add trong src/calc.rs",
                "Giao coder sửa rồi test lại"
            ]
        );
        let serialized = serde_json::to_value(&parsed).unwrap();
        assert_eq!(
            serialized["recommendations"],
            serde_json::json!([
                "Sửa hàm add trong src/calc.rs",
                "Giao coder sửa rồi test lại"
            ])
        );

        let legacy = "<muop-report>{\"status\":\"done\",\"summary\":\"Xong\",\"checks\":[\"ok\"]}</muop-report>";
        let legacy_parsed = parse_report(legacy).unwrap();
        assert!(legacy_parsed.recommendations.is_empty());
        let legacy_json = serde_json::to_value(&legacy_parsed).unwrap();
        assert!(legacy_json.get("recommendations").is_none());

        let prompt = worker_prompt("Làm việc");
        assert!(prompt.contains("\"recommendations\":[]"), "{prompt}");
    }

    #[test]
    fn detects_tester_roles_case_insensitively_and_via_hint() {
        for (role, hint) in [
            ("tester", ""),
            ("TESTER", ""),
            ("test", ""),
            ("QA", ""),
            ("Review", ""),
            ("worker", "ui-tester"),
            ("frontend", "QA Tester"),
        ] {
            assert!(
                is_tester_role(role, hint),
                "expected tester for ({role}, {hint})"
            );
        }
        for (role, hint) in [
            ("coder", "coder"),
            ("backend", "backend"),
            ("worker", ""),
            ("docs", "documentation"),
        ] {
            assert!(
                !is_tester_role(role, hint),
                "expected non-tester for ({role}, {hint})"
            );
        }
    }
}
