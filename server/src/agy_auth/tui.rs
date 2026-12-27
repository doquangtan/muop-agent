//! Các hàm đọc màn hình của terminal đăng nhập agy (`strip_ansi`, `link_on_screen`, `chat_ready`...).
//! Hub agy không còn chạy trong PTY: server spawn bằng pipe (xem `agy_account::hub`).
//!
//! Đăng nhập không đi qua đây: người dùng tự đăng nhập trong terminal SSH chạy `agy`
//! (xem `open_login_terminal` trong `mod.rs`).

/// Bỏ escape sequence của terminal. Cursor-forward (CUF) đổi thành khoảng trắng,
/// cursor-position (CUP) đổi thành xuống dòng để các chữ TUI vẽ rời vẫn ghép được.
pub(super) fn strip_ansi(raw: &[u8]) -> String {
    let mut out: Vec<u8> = Vec::with_capacity(raw.len());
    let mut i = 0;
    while i < raw.len() {
        if raw[i] == 0x1b {
            match raw.get(i + 1) {
                Some(b'[') => {
                    let mut j = i + 2;
                    while j < raw.len() && !(0x40..=0x7e).contains(&raw[j]) {
                        j += 1;
                    }
                    match raw.get(j) {
                        Some(b'C') => out.push(b' '),
                        Some(b'H') | Some(b'f') => out.push(b'\n'),
                        _ => {}
                    }
                    i = j + 1;
                }
                Some(b']') => {
                    let mut j = i + 2;
                    while j < raw.len()
                        && raw[j] != 0x07
                        && !(raw[j] == 0x1b && raw.get(j + 1) == Some(&b'\\'))
                    {
                        j += 1;
                    }
                    i = if raw.get(j) == Some(&0x1b) {
                        j + 2
                    } else {
                        j + 1
                    };
                }
                _ => i += 2,
            }
        } else {
            if raw[i] != b'\r' {
                out.push(raw[i]);
            }
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Tiền tố URL đăng nhập Google mà agy in ra
const LOGIN_URL_PREFIX: &str = "https://accounts.google.com/";
/// Dòng agy in ra khi xác thực xong
const SUCCESS_MARK: &str = "Authentication successful";
/// Chữ của màn chat, chỉ hiện khi agy đã đăng nhập (sau bước OAuth agy vào thẳng màn chat, không in
/// "Authentication successful"). Đã kiểm chứng: không có trong màn chọn phương thức, màn link, hay màn lỗi.
const CHAT_READY_MARK: &str = "for shortcuts";
/// Dòng lỗi xác thực: nội dung lỗi nằm sau mốc này và kết thúc bằng [`ERROR_END_MARK`]
const ERROR_MARK: &str = "Got an error:";
const ERROR_END_MARK: &str = "Press any key";

/// Mọi link Google trong đầu ra, theo thứ tự xuất hiện. Mỗi link kèm phần chữ in ra sau nó.
/// Ưu tiên OSC 8 hyperlink: URL trong đó còn nguyên, còn chữ hiển thị bị TUI ngắt dòng nên không dùng được.
fn login_url_spans(raw: &[u8]) -> Vec<(String, String)> {
    const OSC8: &[u8] = b"\x1b]8;";
    let mut spans = Vec::new();
    let mut from = 0;
    while let Some(rel) = find_bytes(&raw[from..], OSC8) {
        let params_start = from + rel + OSC8.len();
        let Some(semi) = raw[params_start..].iter().position(|&b| b == b';') else {
            break;
        };
        let url_start = params_start + semi + 1;
        let url_end = raw[url_start..]
            .iter()
            .position(|&b| b == 0x1b || b == 0x07)
            .map_or(raw.len(), |p| url_start + p);
        let url = String::from_utf8_lossy(&raw[url_start..url_end]).into_owned();
        if url.starts_with(LOGIN_URL_PREFIX) {
            spans.push((url, String::from_utf8_lossy(&raw[url_end..]).into_owned()));
        }
        from = url_end;
    }
    if !spans.is_empty() {
        return spans;
    }
    // Không có OSC 8: lấy URL thuần từ tiền tố, nối lại chỗ TUI ngắt dòng
    let text = String::from_utf8_lossy(raw).into_owned();
    for (start, _) in text.match_indices(LOGIN_URL_PREFIX) {
        let (url, consumed) = plain_url_at(&text[start..]);
        let end = start + consumed;
        spans.push((url, text[end..].to_string()));
    }
    spans
}

/// Ký tự được phép trong URL OAuth (RFC 3986)
fn is_url_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || "-._~:/?#[]@!$&'()*+,;=%".contains(c)
}

/// URL thuần bắt đầu ở đầu `text`, và số byte đã đọc. Khi terminal hẹp, agy ngắt dòng ngay giữa URL và dòng
/// sau bắt đầu bằng ký tự của URL: nối tiếp qua xuống dòng, miễn là URL chưa có tham số `state=` (tham số
/// này luôn đứng cuối link OAuth của Google, nên sau nó xuống dòng là hết link).
fn plain_url_at(text: &str) -> (String, usize) {
    let mut url = String::new();
    let mut consumed = 0;
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\r' || c == '\n' {
            // "\r\n" là một lần ngắt dòng
            let mut newline_len = c.len_utf8();
            if c == '\r' && chars.peek() == Some(&'\n') {
                chars.next();
                newline_len += 1;
            }
            // Dòng sau là phần còn lại của URL khi toàn bộ đoạn đó là ký tự URL và có tham số (= hoặc &).
            // Chữ thường như "Select login method" hay "(1-10 of 32)" không có tham số nên không được nối.
            let still_open = !url.contains("state=") || url.ends_with("state=");
            let next: String = chars.clone().take_while(|n| !n.is_whitespace()).collect();
            let continues = still_open
                && !next.is_empty()
                && next.chars().all(is_url_char)
                && (next.contains('=') || next.contains('&'));
            if continues {
                consumed += newline_len;
                continue;
            }
            break;
        }
        if !is_url_char(c) {
            break;
        }
        url.push(c);
        consumed += c.len_utf8();
    }
    (url, consumed)
}

/// Mốc màn hình đã đổi (đã bỏ khoảng trắng, viết thường). Link in ra trước các mốc này không còn trên màn hình.
const SCREEN_CHANGE_MARKS: [&str; 6] = [
    "selectloginmethod",
    "gotanerror",
    "authenticationsuccessful",
    "forshortcuts",
    "termsofservice",
    "notsignedin",
];

/// Link đăng nhập đang hiện trên màn hình. Agy vẽ lại màn hình nên link cũ vẫn nằm trong bộ đệm:
/// chỉ tính là còn hiện khi link in ra sau cùng không bị màn khác (menu, lỗi, điều khoản, màn chat) thay.
pub(super) fn link_on_screen(raw: &[u8]) -> Option<String> {
    let (url, after) = login_url_spans(raw).pop()?;
    let compact: String = strip_ansi(after.as_bytes())
        .chars()
        .filter(|c| !c.is_whitespace())
        .flat_map(char::to_lowercase)
        .collect();
    if SCREEN_CHANGE_MARKS.iter().any(|m| compact.contains(m)) {
        None
    } else {
        Some(url)
    }
}

/// agy đã báo xác thực thành công (đã bỏ ANSI)
pub(super) fn auth_succeeded(text: &str) -> bool {
    text.contains(SUCCESS_MARK)
}

/// Màn chat của agy đã hiện (đã đăng nhập). So khớp bỏ khoảng trắng: `strip_ansi` có thể làm mất
/// khoảng trắng giữa các từ tùy cách TUI vẽ.
pub(super) fn chat_ready(text: &str) -> bool {
    let compact: String = text.chars().filter(|c| !c.is_whitespace()).collect();
    compact.contains(&CHAT_READY_MARK.replace(' ', ""))
}

/// Menu chọn cách đăng nhập đang hiện, có mục "Google OAuth" (so khớp bỏ khoảng trắng, không phân biệt hoa thường).
/// Chỉ dùng khi chưa có link: đầu ra là toàn bộ lịch sử, nên menu cũ vẫn còn sau khi đã chuyển màn
/// (khi đó caller đã có link hoặc đã gửi mã và không hỏi lại).
pub(super) fn google_menu_on_screen(text: &str) -> bool {
    let compact: String = text
        .chars()
        .filter(|c| !c.is_whitespace())
        .collect::<String>()
        .to_lowercase();
    // agy đổi nhãn mục đầu: "Google OAuth" (bản cũ) hoặc "Continue with Google" (bản hiện tại)
    compact.contains("selectloginmethod")
        && (compact.contains("googleoauth") || compact.contains("continuewithgoogle"))
}

/// Nội dung lỗi xác thực agy in ra, chỉ khi TUI đã vẽ xong thông báo (có "Press any key")
pub(super) fn auth_error(text: &str) -> Option<String> {
    let rest = text.split(ERROR_MARK).nth(1)?;
    let (message, _) = rest.split_once(ERROR_END_MARK)?;
    let message = message.split_whitespace().collect::<Vec<_>>().join(" ");
    if message.is_empty() {
        None
    } else {
        Some(message)
    }
}

fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Link Google đầu tiên trong đầu ra (kiểm thử)
    fn login_url(raw: &[u8]) -> Option<String> {
        login_url_spans(raw).into_iter().next().map(|(url, _)| url)
    }

    #[test]
    fn strip_ansi_keeps_words_split_by_cursor_forward() {
        let raw = b"\x1b[1;5HSelect\x1b[1Clogin\x1b[1Cmethod:\x1b[31m red\x1b[0m";
        assert_eq!(strip_ansi(raw), "\nSelect login method: red");
    }

    #[test]
    fn finds_full_login_url_inside_osc8_hyperlink() {
        let raw = b"Copy the URL: https://accounts.google.com/o/oauth2/auth?wrapped\r\n\
            \x1b]8;;https://accounts.google.com/o/oauth2/auth?client_id=abc&state=xyz\x1b\\\
            Click here\x1b]8;;\x1b\\";
        assert_eq!(
            login_url(raw).as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=abc&state=xyz")
        );
    }

    #[test]
    fn link_stays_on_screen_until_another_screen_is_drawn() {
        let link =
            b"Open the URL below in your browser:\r\nhttps://accounts.google.com/o/oauth2/auth?a=1";
        assert_eq!(
            link_on_screen(link).as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?a=1")
        );
        // Màn menu vẽ lại sau link: link không còn trên màn hình
        let menu_after = b"Open the URL below in your browser:\r\nhttps://accounts.google.com/o/oauth2/auth?a=1\r\nSelect login method\r\n1. Google OAuth";
        assert_eq!(link_on_screen(menu_after), None);
        // Link vẽ lại sau menu: link đang hiện
        let link_again = b"Select login method\r\nhttps://accounts.google.com/o/oauth2/auth?a=2";
        assert_eq!(
            link_on_screen(link_again).as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?a=2")
        );
        // Lỗi sau link (có khoảng trắng do TUI vẽ): không còn link
        let error_after =
            b"https://accounts.google.com/o/oauth2/auth?a=1\x1b[1CGot\x1b[1Can\x1b[1Cerror: x";
        assert_eq!(link_on_screen(error_after), None);
        assert_eq!(link_on_screen(b"no link here"), None);
    }

    #[test]
    fn joins_login_url_wrapped_by_narrow_terminal() {
        // TUI hẹp ngắt dòng ngay giữa URL: phải nối lại đủ link, không dừng ở chỗ xuống dòng
        let raw = b"Open the URL below in your browser:\r\n\
https://accounts.google.com/o/oauth2/auth?client_id=abc&redirect_uri=http%3A%2F%2Flocalhost\r\n\
xyz&state=qwe123\r\n\
Enter the code shown";
        assert_eq!(
            login_url(raw).as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=abc&redirect_uri=http%3A%2F%2Flocalhostxyz&state=qwe123")
        );
    }

    #[test]
    fn does_not_join_text_after_complete_login_url() {
        // Sau tham số state= đã đủ, xuống dòng là hết link (dòng chữ kế tiếp không được nối vào)
        let raw = b"https://accounts.google.com/o/oauth2/auth?client_id=abc&state=qwe123\r\nEnter the code";
        assert_eq!(
            login_url(raw).as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=abc&state=qwe123")
        );
    }

    #[test]
    fn finds_plain_login_url_until_whitespace() {
        let raw = b"Open the URL below:\r\nhttps://accounts.google.com/o/oauth2/auth?a=1&b=2\r\n(1-10 of 32 lines)";
        assert_eq!(
            login_url(raw).as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?a=1&b=2")
        );
        assert_eq!(login_url(b"no url here"), None);
    }

    #[test]
    fn error_text_waits_for_full_message() {
        assert_eq!(auth_error("Got an error: partial"), None);
        assert_eq!(
            auth_error("Got an error: token exchange failed: \"Malformed auth code.\"\n Press any key to go back."),
            Some("token exchange failed: \"Malformed auth code.\"".to_string())
        );
    }

    #[test]
    fn detects_chat_screen_after_login() {
        // Đầu ra thật: màn chat hiện sau màn đăng nhập; khoảng trắng có thể bị mất khi strip ANSI
        assert!(chat_ready(
            "? for shortcuts\nauto · Gemini 3.8 Flash · high"
        ));
        assert!(chat_ready("?forshortcuts"));
        assert!(!chat_ready(
            "Select login method\n1. Google OAuth\nOpen the URL below in your browser:"
        ));
    }

    #[test]
    fn detects_success_mark() {
        assert!(auth_succeeded("...Authentication successful\n"));
        assert!(!auth_succeeded("Select login method"));
    }

    #[test]
    fn detects_google_menu_with_or_without_spaces() {
        assert!(google_menu_on_screen(
            "Select login method\n> 1. Google OAuth\n2. API key"
        ));
        assert!(google_menu_on_screen("Selectloginmethod:>1.GoogleOAuth"));
        // Nhãn mới của agy (đã gặp khi kiểm chứng sandbox): không được bỏ sót, nếu không server không tự chọn
        assert!(google_menu_on_screen(
            "Welcome to the\nAntigravity CLI\n. You are currently not signed in.\n Select login method:\n > 1. Continue with Google\n2. Use enterprise SSO"
        ));
        assert!(!google_menu_on_screen(
            "Open the URL below in your browser:"
        ));
        assert!(!google_menu_on_screen("Select login method only"));
    }
}
