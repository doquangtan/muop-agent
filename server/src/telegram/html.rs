//! Định dạng tin nhắn Telegram ở chế độ `parse_mode: HTML`.
//!
//! Tập thẻ dùng ở đây là phần cốt lõi của tài liệu Telegram: `b`, `i`, `s`, `code`, `pre`, `blockquote`.
//! Chỉ ba ký tự `& < >` cần escape trong nội dung. Khác với Zalo, Telegram không có `<div>`, nên mỗi "đơn vị"
//! (một dòng hoặc một khối `pre`) được nối bằng `\n`, và khối code không bao giờ bị cắt đôi giữa hai tin.

/// Số ký tự thô tối đa của một đoạn văn bản trước khi escape (escape có thể tăng gấp ~5 lần)
const PIECE_CHARS: usize = 800;
/// Số ký tự thô tối đa của một khối code. Cũng giữ dưới 4096 sau khi escape.
const CODE_CHUNK_CHARS: usize = 700;

/// Escape ký tự đặc biệt của HTML trong nội dung văn bản
pub fn esc(raw: &str) -> String {
    esc_chars(&raw.chars().collect::<Vec<char>>())
}

fn esc_chars(chars: &[char]) -> String {
    let mut out = String::with_capacity(chars.len());
    for &c in chars {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(c),
        }
    }
    out
}

/// Chữ đậm
pub fn b(raw: &str) -> String {
    format!("<b>{}</b>", esc(raw))
}

/// Chữ nghiêng
pub fn i(raw: &str) -> String {
    format!("<i>{}</i>", esc(raw))
}

/// Thông báo thuần văn bản (đã escape)
pub fn notice(text: &str) -> String {
    esc(text)
}

/// Chuyển markdown trong câu trả lời của agent thành các đơn vị HTML (một đơn vị là một dòng, một đoạn
/// đã cắt, hoặc một khối `pre`). Đơn vị rỗng là dòng trống để tách đoạn.
/// Hỗ trợ: tiêu đề `#`, danh sách `- * +` và `1.`, trích dẫn `>`, khối code ```, đậm `**`/`__`,
/// nghiêng `*`/`_`, gạch ngang `~~`, code inline `` ` ``. Cú pháp khác giữ nguyên như chữ thường.
pub fn render_markdown(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut in_code = false;
    let mut code: Vec<String> = Vec::new();
    for raw in text.lines() {
        let t = raw.trim_end();
        if t.trim_start().starts_with("```") {
            if in_code {
                out.extend(code_units(&code));
                code.clear();
            }
            in_code = !in_code;
            continue;
        }
        if in_code {
            code.push(t.to_string());
            continue;
        }
        if t.trim().is_empty() {
            // Gộp các dòng trống liên tiếp thành một
            if out.last().is_some_and(|last| !last.is_empty()) {
                out.push(String::new());
            }
            continue;
        }
        out.extend(render_line(t));
    }
    // Khối code chưa đóng (tin của agent bị cắt): vẫn hiển thị phần đã có
    if in_code {
        out.extend(code_units(&code));
    }
    while out.last().is_some_and(String::is_empty) {
        out.pop();
    }
    out
}

/// Khối code thành các `<pre>` đã escape; dòng dài hơn giới hạn được cắt theo ký tự
fn code_units(lines: &[String]) -> Vec<String> {
    let mut units = Vec::new();
    let mut chunk: Vec<String> = Vec::new();
    let mut chunk_len = 0usize;
    for line in lines {
        for piece in split_chars(line, CODE_CHUNK_CHARS) {
            let len = piece.chars().count();
            if !chunk.is_empty() && chunk_len + 1 + len > CODE_CHUNK_CHARS {
                units.push(pre(&chunk));
                chunk.clear();
                chunk_len = 0;
            }
            chunk_len += if chunk.is_empty() { len } else { len + 1 };
            chunk.push(piece);
        }
    }
    if !chunk.is_empty() {
        units.push(pre(&chunk));
    }
    units
}

fn pre(lines: &[String]) -> String {
    format!("<pre>{}</pre>", esc(&lines.join("\n")))
}

/// Dòng markdown (đã bỏ cuối dòng) thành một hoặc nhiều đơn vị HTML
fn render_line(raw: &str) -> Vec<String> {
    let pieces = split_chars(raw, PIECE_CHARS);
    pieces
        .iter()
        .enumerate()
        .map(|(k, piece)| {
            if k > 0 {
                inline(piece)
            } else {
                render_block(piece)
            }
        })
        .collect()
}

/// Nhận diện kiểu dòng (tiêu đề, danh sách, trích dẫn) cho đoạn đầu tiên của dòng
fn render_block(text: &str) -> String {
    let trimmed = text.trim_start();
    // Tiêu đề: 1–6 dấu # rồi khoảng trắng → chữ đậm
    let hashes = trimmed.chars().take_while(|&c| c == '#').count();
    if (1..=6).contains(&hashes) && trimmed[hashes..].starts_with(' ') {
        return format!("<b>{}</b>", inline(trimmed[hashes..].trim()));
    }
    // Danh sách không thứ tự
    for marker in ["- ", "* ", "+ "] {
        if let Some(rest) = trimmed.strip_prefix(marker) {
            return format!("• {}", inline(rest));
        }
    }
    // Danh sách có thứ tự: "1. "
    let digits = trimmed.chars().take_while(|c| c.is_ascii_digit()).count();
    if digits > 0 && trimmed[digits..].starts_with(". ") {
        let num = &trimmed[..digits];
        return format!("{num}. {}", inline(&trimmed[digits + 2..]));
    }
    // Trích dẫn
    if let Some(rest) = trimmed.strip_prefix("> ") {
        return format!("<blockquote>{}</blockquote>", inline(rest));
    }
    inline(text)
}

/// Cắt chuỗi thành các đoạn tối đa `max` ký tự (theo ký tự, không theo byte)
fn split_chars(raw: &str, max: usize) -> Vec<String> {
    let chars: Vec<char> = raw.chars().collect();
    if chars.len() <= max {
        return vec![raw.to_string()];
    }
    chars
        .chunks(max)
        .map(|c| c.iter().collect::<String>())
        .collect()
}

/// Định dạng inline (đậm, nghiêng, gạch ngang, code) trên một đoạn văn bản thô.
/// Không lồng nhau: nội dung giữa hai dấu đánh dấu được escape và giữ nguyên.
fn inline(raw: &str) -> String {
    const MARKERS: [(&str, &str, &str); 5] = [
        ("**", "<b>", "</b>"),
        ("__", "<b>", "</b>"),
        ("~~", "<s>", "</s>"),
        ("*", "<i>", "</i>"),
        ("_", "<i>", "</i>"),
    ];
    let c: Vec<char> = raw.chars().collect();
    let mut out = String::with_capacity(raw.len() + 16);
    let mut i = 0;
    while i < c.len() {
        // Code inline: `...` → <code>...</code>
        if c[i] == '`' {
            if let Some(j) = find(&c, i + 1, &['`']) {
                if j > i + 1 {
                    out.push_str("<code>");
                    out.push_str(&esc_chars(&c[i + 1..j]));
                    out.push_str("</code>");
                    i = j + 1;
                    continue;
                }
            }
        }
        let mut matched = false;
        for (delim, open, close) in MARKERS {
            let d: Vec<char> = delim.chars().collect();
            if !starts_with(&c, i, &d) {
                continue;
            }
            // `_` trong tên như muop_agent không phải nghiêng: phải đứng đầu từ và đóng ở cuối từ
            if d.len() == 1 && d[0] == '_' && i > 0 && c[i - 1].is_alphanumeric() {
                continue;
            }
            let start = i + d.len();
            let Some(j) = find(&c, start, &d) else {
                continue;
            };
            if j <= start || c[start].is_whitespace() || c[j - 1].is_whitespace() {
                continue;
            }
            if d.len() == 1 && d[0] == '_' && c.get(j + 1).is_some_and(|n| n.is_alphanumeric()) {
                continue;
            }
            out.push_str(open);
            out.push_str(&esc_chars(&c[start..j]));
            out.push_str(close);
            i = j + d.len();
            matched = true;
            break;
        }
        if !matched {
            out.push_str(&esc_chars(&c[i..i + 1]));
            i += 1;
        }
    }
    out
}

/// Ghép các đơn vị thành các tin không vượt `max` ký tự. Đơn vị không bao giờ bị cắt giữa chừng.
/// Đơn vị rỗng giữ vai trò dòng trống. Kết quả không có tin rỗng.
pub fn pack(units: &[String], max: usize) -> Vec<String> {
    let mut messages: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut current_len = 0usize;
    for unit in units {
        let len = unit.chars().count();
        if !current.is_empty() && current_len + 1 + len > max {
            messages.push(std::mem::take(&mut current));
            current_len = 0;
        }
        if !current.is_empty() {
            current.push('\n');
            current_len += 1;
        }
        current.push_str(unit);
        current_len += len;
    }
    if !current.trim().is_empty() {
        messages.push(current);
    }
    messages
}

/// Vị trí đầu tiên của `pat` trong `c`, tìm từ `from`
fn find(c: &[char], from: usize, pat: &[char]) -> Option<usize> {
    if pat.is_empty() || c.len() < pat.len() {
        return None;
    }
    (from..=c.len() - pat.len()).find(|&j| &c[j..j + pat.len()] == pat)
}

fn starts_with(c: &[char], at: usize, pat: &[char]) -> bool {
    c.len() >= at + pat.len() && &c[at..at + pat.len()] == pat
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes_html_specials() {
        assert_eq!(esc("a < b & c > d"), "a &lt; b &amp; c &gt; d");
    }

    #[test]
    fn inline_bold_italic_strike_code() {
        assert_eq!(
            inline("**đậm** và *nghiêng*"),
            "<b>đậm</b> và <i>nghiêng</i>"
        );
        assert_eq!(inline("~~bỏ~~ `code`"), "<s>bỏ</s> <code>code</code>");
        assert_eq!(inline("a < b **x**"), "a &lt; b <b>x</b>");
    }

    #[test]
    fn code_span_content_is_not_formatted() {
        assert_eq!(inline("`**không đậm**`"), "<code>**không đậm**</code>");
    }

    #[test]
    fn underscore_inside_identifier_is_not_italic() {
        assert_eq!(inline("muop_agent_server"), "muop_agent_server");
        assert_eq!(inline("_nghiêng_ ở đầu"), "<i>nghiêng</i> ở đầu");
    }

    #[test]
    fn blocks_headings_lists_quotes() {
        assert_eq!(render_block("## Tiêu đề"), "<b>Tiêu đề</b>");
        assert_eq!(render_block("- mục"), "• mục");
        assert_eq!(render_block("2. bước"), "2. bước");
        assert_eq!(render_block("> trích"), "<blockquote>trích</blockquote>");
        assert_eq!(render_block("#hashtag"), "#hashtag");
    }

    #[test]
    fn code_fence_becomes_escaped_pre_block() {
        let units = render_markdown("trước\n```\nlet x = 1 < 2;\n```\nsau");
        assert_eq!(
            units,
            vec![
                "trước".to_string(),
                "<pre>let x = 1 &lt; 2;</pre>".to_string(),
                "sau".to_string()
            ]
        );
    }

    #[test]
    fn blank_lines_collapse_and_edges_are_trimmed() {
        let units = render_markdown("\n\na\n\n\n\nb\n\n");
        assert_eq!(units, vec!["a".to_string(), String::new(), "b".to_string()]);
    }

    #[test]
    fn unclosed_code_fence_keeps_its_text() {
        let units = render_markdown("```\nabc");
        assert_eq!(units, vec!["<pre>abc</pre>".to_string()]);
    }

    #[test]
    fn long_code_and_lines_stay_under_limit_after_escape() {
        let long = "<".repeat(5000);
        let units = render_markdown(&format!("```\n{long}\n```\n{long}"));
        assert!(units.len() >= 2);
        assert!(units.iter().all(|u| u.chars().count() <= 4096));
        // Mỗi khối pre được đóng đúng: không có khối bị cắt đôi
        assert!(units
            .iter()
            .filter(|u| u.starts_with("<pre>"))
            .all(|u| u.ends_with("</pre>")));
    }

    #[test]
    fn pack_never_splits_a_unit_and_respects_limit() {
        let units: Vec<String> = (0..50).map(|n| format!("<b>dòng {n}</b>")).collect();
        let msgs = pack(&units, 200);
        assert!(msgs.len() > 1);
        assert!(msgs.iter().all(|m| m.chars().count() <= 200));
        assert_eq!(msgs.join("\n"), units.join("\n"));
        assert!(pack(&[], 200).is_empty());
        assert!(pack(&[String::new()], 200).is_empty());
    }
}
