use crate::models::TaskReport;

const OPEN: &str = "<muop-report>";
const CLOSE: &str = "</muop-report>";

pub(super) fn worker_prompt(prompt: &str) -> String {
    format!(
        "{prompt}\n\nKết thúc câu trả lời bằng một khối báo cáo JSON theo mẫu sau:\n\
         <muop-report>{{\"status\":\"done\",\"summary\":\"\",\"filesChanged\":[],\"checks\":[],\"issues\":[]}}</muop-report>\n\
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
}
