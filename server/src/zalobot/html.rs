//! Định dạng tin nhắn Zalo ở chế độ `parse_mode: "html"`.
//!
//! Theo tài liệu sendMessage, chỉ các thẻ `b`, `strong`, `i`, `em`, `u`, `s`, `del`, `strike`, `h1`–`h6`,
//! `ul`, `ol`, `li`, `p`, `div` được giữ; thẻ khác bị bỏ nhưng nội dung bên trong còn lại. Vì vậy:
//! - Mỗi dòng là một `<div>`; xuống dòng bằng cách tách dòng, không dùng `<br>`.
//! - Không dùng `code`, `pre`, `a`, `span`: code inline hiển thị bằng dấu “ ”.
//! - Không dùng màu: tài liệu chưa nêu giá trị màu hợp lệ trong HTML.
//! - Mọi chữ lấy từ người dùng, project, model hay câu trả lời của agent đều được escape `& < >`.

/// Số ký tự tối đa của một đoạn văn bản thô trước khi escape. Escape có thể tăng độ dài ~5 lần,
/// nên một dòng HTML luôn nằm dưới giới hạn 2000 ký tự của Zalo.
const PIECE_CHARS: usize = 350;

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

/// Một dòng hiển thị: nội dung HTML đã dựng sẵn bọc trong `<div>`
pub fn line(inner_html: &str) -> String {
    format!("<div>{inner_html}</div>")
}

/// Dòng trống để tách đoạn (không dùng `<br>`, tài liệu không nêu)
pub fn blank() -> String {
    "<div> </div>".to_string()
}

/// Dòng thông báo thuần văn bản (đã escape)
pub fn notice(text: &str) -> String {
    line(&esc(text))
}

/// Chuyển markdown trong câu trả lời của agent thành các dòng HTML.
/// Hỗ trợ: tiêu đề `#`, danh sách `- * +` và `1.`, trích dẫn `>`, khối code ```, đậm `**`/`__`,
/// nghiêng `*`/`_`, gạch ngang `~~`, code inline `` ` ``. Cú pháp khác giữ nguyên như chữ thường.
pub fn render_markdown(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut in_code = false;
    for raw in text.lines() {
        let t = raw.trim_end();
        if t.trim_start().starts_with("```") {
            in_code = !in_code;
            continue;
        }
        if t.trim().is_empty() {
            // Gộp các dòng trống liên tiếp thành một
            if out.last().map(String::as_str) != Some(blank().as_str()) {
                out.push(blank());
            }
            continue;
        }
        out.extend(render_line(t, in_code));
    }
    out
}

/// Dòng markdown (đã bỏ cuối dòng) thành một hoặc nhiều dòng HTML
fn render_line(raw: &str, in_code: bool) -> Vec<String> {
    let pieces = pieces(raw);
    let mut out = Vec::with_capacity(pieces.len());
    for (k, piece) in pieces.iter().enumerate() {
        if in_code {
            out.push(line(&format!("<i>{}</i>", esc(piece))));
            continue;
        }
        if k > 0 {
            out.push(line(&inline(piece)));
            continue;
        }
        out.push(render_block(piece));
    }
    out
}

/// Nhận diện kiểu dòng (tiêu đề, danh sách, trích dẫn) cho đoạn đầu tiên của dòng
fn render_block(text: &str) -> String {
    let trimmed = text.trim_start();
    // Tiêu đề: 1–6 dấu # rồi khoảng trắng
    let hashes = trimmed.chars().take_while(|&c| c == '#').count();
    if (1..=6).contains(&hashes) && trimmed[hashes..].starts_with(' ') {
        return format!("<h4>{}</h4>", inline(trimmed[hashes..].trim()));
    }
    // Danh sách không thứ tự
    for marker in ["- ", "* ", "+ "] {
        if let Some(rest) = trimmed.strip_prefix(marker) {
            return line(&format!("• {}", inline(rest)));
        }
    }
    // Danh sách có thứ tự: "1. "
    let digits = trimmed.chars().take_while(|c| c.is_ascii_digit()).count();
    if digits > 0 && trimmed[digits..].starts_with(". ") {
        let num = &trimmed[..digits];
        return line(&format!("{num}. {}", inline(&trimmed[digits + 2..])));
    }
    // Trích dẫn
    if let Some(rest) = trimmed.strip_prefix("> ") {
        return line(&format!("❝ {}", inline(rest)));
    }
    line(&inline(text))
}

/// Cắt dòng dài thành các đoạn để mỗi đoạn không vượt giới hạn sau khi escape
fn pieces(raw: &str) -> Vec<String> {
    let chars: Vec<char> = raw.chars().collect();
    if chars.len() <= PIECE_CHARS {
        return vec![raw.to_string()];
    }
    chars
        .chunks(PIECE_CHARS)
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
        // Code inline: `...` → “...”
        if c[i] == '`' {
            if let Some(j) = find(&c, i + 1, &['`']) {
                if j > i + 1 {
                    out.push('“');
                    out.push_str(&esc_chars(&c[i + 1..j]));
                    out.push('”');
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
        assert_eq!(inline("~~bỏ~~ `code`"), "<s>bỏ</s> “code”");
        assert_eq!(inline("a < b **x**"), "a &lt; b <b>x</b>");
    }

    #[test]
    fn underscore_inside_identifier_is_not_italic() {
        assert_eq!(inline("muop_agent_server"), "muop_agent_server");
        assert_eq!(inline("_nghiêng_ ở đầu"), "<i>nghiêng</i> ở đầu");
    }

    #[test]
    fn blocks_headings_lists_quotes() {
        assert_eq!(render_block("## Tiêu đề"), "<h4>Tiêu đề</h4>");
        assert_eq!(render_block("- mục"), "<div>• mục</div>");
        assert_eq!(render_block("2. bước"), "<div>2. bước</div>");
        assert_eq!(render_block("> trích"), "<div>❝ trích</div>");
        assert_eq!(render_block("#hashtag"), "<div>#hashtag</div>");
    }

    #[test]
    fn code_fence_lines_are_italic_and_marked() {
        let lines = render_markdown("trước\n```\nlet x = 1 < 2;\n```\nsau");
        assert_eq!(lines[0], "<div>trước</div>");
        assert_eq!(lines[1], "<div><i>let x = 1 &lt; 2;</i></div>");
        assert_eq!(lines[2], "<div>sau</div>");
    }

    #[test]
    fn blank_lines_collapse() {
        let lines = render_markdown("a\n\n\n\nb");
        assert_eq!(lines, vec!["<div>a</div>", "<div> </div>", "<div>b</div>"]);
    }

    #[test]
    fn long_line_is_split_into_bounded_pieces() {
        let raw = "<".repeat(PIECE_CHARS * 3 + 10);
        let lines = render_markdown(&raw);
        assert_eq!(lines.len(), 4);
        assert!(lines.iter().all(|l| l.chars().count() < 2000));
    }
}
