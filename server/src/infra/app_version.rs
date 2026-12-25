use std::cmp::Ordering;

/// Chuỗi phiên bản dạng Debian `MAJOR.MINOR.PATCH-BUILD` (ví dụ `1.1.22-22`).
///
/// Đọc biến môi trường lúc biên dịch `MUOP_APP_VERSION`; nếu không đặt (hoặc rỗng)
/// thì rơi về `CARGO_PKG_VERSION`.
pub fn app_version() -> &'static str {
    match option_env!("MUOP_APP_VERSION") {
        Some(v) if !v.is_empty() => v,
        _ => env!("CARGO_PKG_VERSION"),
    }
}

/// Phân tích chuỗi phiên bản thành `(major, minor, patch, build)`.
///
/// Chấp nhận cả `+` lẫn `-` trước số build; nếu thiếu số build thì coi là `0`.
/// Trả về `None` với chuỗi rỗng, thiếu thành phần, thừa thành phần hoặc chứa ký tự không hợp lệ.
pub fn parse_version(raw: &str) -> Option<(u64, u64, u64, u64)> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }

    let (core, build) = match s.find(['+', '-']) {
        Some(idx) => {
            let build_str = &s[idx + 1..];
            let build = parse_u64_digits(build_str)?;
            (&s[..idx], build)
        }
        None => (s, 0),
    };

    let mut parts = core.split('.');
    let major = parse_u64_digits(parts.next()?)?;
    let minor = parse_u64_digits(parts.next()?)?;
    let patch = parse_u64_digits(parts.next()?)?;
    if parts.next().is_some() {
        return None;
    }

    Some((major, minor, patch, build))
}

/// So sánh hai chuỗi phiên bản theo thứ tự số học `(major, minor, patch, build)`.
///
/// Chuỗi không hợp lệ được coi là `(0, 0, 0, 0)` để bảo đảm thứ tự toàn phần;
/// nơi gọi cần kiểm tra hợp lệ nên dùng [`parse_version`] trước.
pub fn compare_versions(a: &str, b: &str) -> Ordering {
    let va = parse_version(a).unwrap_or((0, 0, 0, 0));
    let vb = parse_version(b).unwrap_or((0, 0, 0, 0));
    va.cmp(&vb)
}

fn parse_u64_digits(s: &str) -> Option<u64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<u64>().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_version_is_non_empty_and_parseable() {
        let v = app_version();
        assert!(!v.is_empty());
        assert!(parse_version(v).is_some(), "version không hợp lệ: {v}");
    }

    #[test]
    fn parse_valid_versions() {
        assert_eq!(parse_version("1.1.22-22"), Some((1, 1, 22, 22)));
        assert_eq!(parse_version("1.1.22+22"), Some((1, 1, 22, 22)));
        assert_eq!(parse_version("1.1.9"), Some((1, 1, 9, 0)));
        assert_eq!(parse_version("0.0.0-0"), Some((0, 0, 0, 0)));
        assert_eq!(parse_version(" 2.3.4+5 "), Some((2, 3, 4, 5)));
    }

    #[test]
    fn parse_garbage_returns_none() {
        for bad in [
            "",
            "   ",
            "abc",
            "1.2",
            "1.2.3.4",
            "1.2.3-",
            "1.2.3+",
            "1.2.3-rc1",
            "1.2.3-1-2",
            "1.2.3+1-2",
            "v1.2.3",
            "-1.2.3",
            "1.2.x",
            "99999999999999999999999.0.0",
        ] {
            assert_eq!(parse_version(bad), None, "phải trả None cho: {bad:?}");
        }
    }

    #[test]
    fn compare_versions_orders_correctly() {
        assert_eq!(compare_versions("1.1.22-22", "1.1.23-23"), Ordering::Less);
        assert_eq!(
            compare_versions("1.1.23-23", "1.1.22-22"),
            Ordering::Greater
        );
        assert_eq!(compare_versions("1.1.22+22", "1.1.22-22"), Ordering::Equal);
        assert_eq!(compare_versions("1.1.9", "1.1.10"), Ordering::Less);
        assert_eq!(compare_versions("1.1.22", "1.1.22-0"), Ordering::Equal);
        assert_eq!(compare_versions("1.1.22", "1.1.22-1"), Ordering::Less);
        assert_eq!(compare_versions("1.1.22-2", "1.1.22+10"), Ordering::Less);
        assert_eq!(compare_versions("rác", "1.1.22-22"), Ordering::Less);
        assert_eq!(compare_versions("rác", "khác"), Ordering::Equal);
    }
}
