//! Ảnh đính kèm của tin nhắn chat.
//!
//! Client gửi ảnh dạng base64 trong `ChatSendRequest.images` (qua REST `/api/chat/send`).
//! Server:
//! 1. Giải base64 và nhận diện định dạng từ nội dung thật (không tin MIME khai báo).
//! 2. Thu nhỏ ảnh quá lớn (cạnh dài > [`MAX_LONG_SIDE`]) và chuyển WebP/ảnh có alpha về PNG/JPEG.
//! 3. Lưu vào `~/.local/share/muop-agent/uploads/` để agy đọc được bằng đường dẫn.
//!
//! Tệp không phải ảnh (PDF, txt, zip...) đi chung kênh `images`: server phân loại theo nội dung thật, lưu vào
//! `uploads/files/<id>/<tên đã làm sạch>` (quyền 0600) và đưa đường dẫn vào prompt của mọi provider bằng khối
//! `[Tệp đính kèm]` ([`file_block`]); agent đọc bằng tool đọc file.
//!
//! Cách đưa ảnh vào CLI:
//! - Claude CLI: stream-json trên stdin, mỗi ảnh là một block `image` base64 ([`claude_stream_input_line`]).
//! - agy: không có cờ ảnh, nên đường dẫn file được ghi vào prompt ([`agy_prompt`]) và agent đọc bằng tool.

use crate::models::ChatImage;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use image::codecs::jpeg::JpegEncoder;
use image::imageops::FilterType;
use image::{GenericImageView, ImageFormat};
use serde_json::{json, Value};
use std::io::Cursor;
use std::path::{Path, PathBuf};

/// Số ảnh tối đa trong một tin nhắn
pub const MAX_IMAGES: usize = 6;
/// Dung lượng tối đa của một ảnh gửi lên (trước khi thu nhỏ)
pub const MAX_IMAGE_BYTES: usize = 20 * 1024 * 1024;
/// Cạnh dài tối đa; ảnh lớn hơn được thu nhỏ (giới hạn khuyến nghị của model vision)
pub const MAX_LONG_SIDE: u32 = 1568;
/// Dòng mở đầu khối ảnh trong prompt gửi agy. Scanner dùng chuỗi này để tách khối khỏi nội dung hiển thị.
pub const AGY_BLOCK_HEADER: &str = "[Ảnh đính kèm]";

/// Ảnh đã kiểm tra, đã chuẩn hoá và đã lưu xuống đĩa
#[derive(Debug, Clone)]
pub struct PreparedImage {
    pub mime: &'static str,
    pub bytes: Vec<u8>,
    pub path: PathBuf,
}

fn uploads_dir() -> PathBuf {
    crate::infra::paths::app_data_dir().join("uploads")
}

/// Tệp (không phải ảnh) đã kiểm tra và lưu xuống đĩa trên máy chạy lượt
#[derive(Debug, Clone)]
pub struct PreparedFile {
    /// Tên gốc người dùng đặt (chỉ bỏ ký tự điều khiển, dùng để hiển thị)
    pub name: String,
    /// MIME client khai báo (chỉ để tham khảo, server không tin)
    #[allow(dead_code)]
    pub mime: String,
    pub bytes_len: usize,
    /// Đường dẫn tuyệt đối của bản đã lưu
    pub path: PathBuf,
}

/// Số đính kèm (ảnh + tệp) tối đa trong một tin nhắn
pub const MAX_ATTACHMENTS: usize = 10;
/// Dung lượng tối đa của một tệp không phải ảnh
pub const MAX_FILE_BYTES: usize = 20 * 1024 * 1024;
/// Độ dài tối đa (ký tự) của tên tệp đã làm sạch
const MAX_FILE_NAME_CHARS: usize = 120;
/// Dòng mở đầu khối tệp trong prompt (mọi provider). Scanner dùng chuỗi này để tách khối khỏi nội dung hiển thị.
pub const FILE_BLOCK_HEADER: &str = "[Tệp đính kèm]";
/// Dòng cuối khối tệp
const FILE_BLOCK_FOOTER: &str = "Hãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời.";

/// Kiểm tra, chuẩn hoá và lưu toàn bộ đính kèm của một tin nhắn.
/// Phân loại theo NỘI DUNG THẬT (không tin MIME): PNG/JPEG/WebP đi đường ảnh, mọi thứ khác là tệp.
/// Gọi trong `spawn_blocking` vì giải mã/thu nhỏ ảnh và ghi đĩa tốn thời gian.
pub fn prepare_attachments(
    items: &[ChatImage],
) -> Result<(Vec<PreparedImage>, Vec<PreparedFile>), String> {
    prepare_attachments_in(items, &uploads_dir())
}

/// [`prepare_attachments`] với thư mục uploads chỉ định (test dùng thư mục tạm, không ghi vào HOME thật)
fn prepare_attachments_in(
    items: &[ChatImage],
    uploads: &Path,
) -> Result<(Vec<PreparedImage>, Vec<PreparedFile>), String> {
    if items.len() > MAX_ATTACHMENTS {
        return Err(format!(
            "Tối đa {MAX_ATTACHMENTS} tệp đính kèm cho mỗi tin nhắn"
        ));
    }
    if items.is_empty() {
        return Ok((Vec::new(), Vec::new()));
    }
    // Giải mã và phân loại trước khi ghi gì xuống đĩa: tin bị từ chối không để lại tệp
    enum Kind {
        Image,
        File,
    }
    let mut decoded: Vec<(String, Kind, Vec<u8>, &ChatImage)> = Vec::with_capacity(items.len());
    let mut image_count = 0usize;
    for (i, item) in items.iter().enumerate() {
        let name = display_name(&item.name);
        let label = if name.is_empty() {
            format!("tệp {}", i + 1)
        } else {
            name.clone()
        };
        // Chặn sớm theo độ dài base64 để không giải mã chuỗi khổng lồ
        if item.data_base64.len() / 4 * 3 > MAX_FILE_BYTES.max(MAX_IMAGE_BYTES) + 8 {
            return Err(format!(
                "{label}: vượt quá {} MB",
                MAX_FILE_BYTES / (1024 * 1024)
            ));
        }
        let raw = decode_payload(&item.data_base64).map_err(|e| format!("{label}: {e}"))?;
        let is_image = matches!(
            image::guess_format(&raw),
            Ok(ImageFormat::Png | ImageFormat::Jpeg | ImageFormat::WebP)
        );
        let limit = if is_image {
            MAX_IMAGE_BYTES
        } else {
            MAX_FILE_BYTES
        };
        if raw.len() > limit {
            return Err(format!("{label}: vượt quá {} MB", limit / (1024 * 1024)));
        }
        if is_image {
            image_count += 1;
            if image_count > MAX_IMAGES {
                return Err(format!("Tối đa {MAX_IMAGES} ảnh cho mỗi tin nhắn"));
            }
        }
        decoded.push((
            label,
            if is_image { Kind::Image } else { Kind::File },
            raw,
            item,
        ));
    }

    let mut images = Vec::new();
    let mut files = Vec::new();
    for (i, (label, kind, raw, item)) in decoded.into_iter().enumerate() {
        match kind {
            Kind::Image => {
                let dir = uploads;
                std::fs::create_dir_all(dir)
                    .map_err(|e| format!("Không tạo được thư mục ảnh đính kèm: {e}"))?;
                let (bytes, mime, ext) = normalize(&raw).map_err(|e| format!("{label}: {e}"))?;
                let stamp = chrono::Utc::now().timestamp_nanos_opt().unwrap_or_default();
                let path = dir.join(format!("{stamp}-{i}.{ext}"));
                std::fs::write(&path, &bytes)
                    .map_err(|e| format!("{label}: không ghi được file: {e}"))?;
                images.push(PreparedImage { mime, bytes, path });
            }
            Kind::File => {
                let path = store_file(uploads, &item.name, i + 1, &raw)
                    .map_err(|e| format!("{label}: không lưu được tệp: {e}"))?;
                let shown = display_name(&item.name);
                files.push(PreparedFile {
                    name: if shown.is_empty() {
                        sanitize_file_name("", i + 1)
                    } else {
                        shown
                    },
                    mime: item.mime_type.trim().to_string(),
                    bytes_len: raw.len(),
                    path,
                });
            }
        }
    }
    Ok((images, files))
}

/// Tên hiển thị: bỏ ký tự điều khiển, cắt khoảng trắng, giới hạn độ dài. Không đụng tới dấu `/`
/// vì chỉ dùng để in ra (đường dẫn thật dùng [`sanitize_file_name`]).
fn display_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .to_string();
    cleaned.chars().take(MAX_FILE_NAME_CHARS).collect()
}

/// Làm sạch tên tệp để đặt vào đường dẫn: lấy phần cuối của đường dẫn, bỏ `..`, ký tự điều khiển và
/// `/ \ : * ? " < > |`, cắt 120 ký tự (giữ phần mở rộng). Tên rỗng thì `tep-<n>`.
pub fn sanitize_file_name(raw: &str, ordinal: usize) -> String {
    let base = raw.rsplit(['/', '\\']).next().unwrap_or("");
    let cleaned: String = base
        .chars()
        .filter(|c| {
            !c.is_control() && !matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|')
        })
        .collect();
    let cleaned = cleaned.trim().trim_matches('.').trim().to_string();
    // `..` nằm giữa tên (ví dụ `a..b`) vô hại nhưng không có lý do giữ
    let cleaned = cleaned.replace("..", ".");
    if cleaned.is_empty() {
        return format!("tep-{ordinal}");
    }
    if cleaned.chars().count() <= MAX_FILE_NAME_CHARS {
        return cleaned;
    }
    // Cắt phần tên, giữ phần mở rộng (tối đa 16 ký tự)
    let (stem, ext) = match cleaned.rfind('.') {
        Some(p) if cleaned.chars().count() - cleaned[..p].chars().count() <= 17 => {
            (&cleaned[..p], &cleaned[p..])
        }
        _ => (cleaned.as_str(), ""),
    };
    let keep = MAX_FILE_NAME_CHARS.saturating_sub(ext.chars().count());
    let stem: String = stem.chars().take(keep).collect();
    format!("{stem}{ext}")
}

/// Ghi tệp vào `uploads/files/<id duy nhất>/<tên đã làm sạch>` với quyền 0600, không ghi đè.
fn store_file(
    uploads: &Path,
    raw_name: &str,
    ordinal: usize,
    bytes: &[u8],
) -> Result<PathBuf, String> {
    use std::io::Write;
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(0);

    let root = uploads.join("files");
    std::fs::create_dir_all(&root).map_err(|e| e.to_string())?;
    let name = sanitize_file_name(raw_name, ordinal);
    for _ in 0..8 {
        let stamp = chrono::Utc::now().timestamp_nanos_opt().unwrap_or_default();
        let id = format!(
            "{stamp}-{}-{}",
            std::process::id(),
            COUNTER.fetch_add(1, Ordering::Relaxed)
        );
        let dir = root.join(id);
        // `create_dir` (không `_all`) báo lỗi nếu thư mục đã có: không bao giờ dùng lại thư mục của tệp khác
        match std::fs::create_dir(&dir) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e.to_string()),
        }
        let path = dir.join(&name);
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&path).map_err(|e| e.to_string())?;
        file.write_all(bytes).map_err(|e| e.to_string())?;
        return Ok(path);
    }
    Err("không tạo được thư mục duy nhất".to_string())
}

/// Kích thước dễ đọc (`512 B`, `1.5 KB`, `2.0 MB`)
pub fn human_size(bytes: usize) -> String {
    const KB: f64 = 1024.0;
    let b = bytes as f64;
    if b < KB {
        format!("{bytes} B")
    } else if b < KB * KB {
        format!("{:.1} KB", b / KB)
    } else {
        format!("{:.1} MB", b / (KB * KB))
    }
}

/// Khối `[Tệp đính kèm]` nối vào cuối prompt (mọi provider). Rỗng khi không có tệp.
/// Mỗi dòng: `- <tên gốc> (<kích thước>) -> <đường dẫn tuyệt đối>`.
pub fn file_block(files: &[PreparedFile]) -> String {
    if files.is_empty() {
        return String::new();
    }
    let mut s = format!("\n\n{FILE_BLOCK_HEADER}\n");
    for f in files {
        s.push_str(&format!(
            "- {} ({}) -> {}\n",
            f.name,
            human_size(f.bytes_len),
            f.path.display()
        ));
    }
    s.push_str(FILE_BLOCK_FOOTER);
    s
}

/// Tên gốc của các tệp trong khối (dùng cho `AgentStep.file_names`)
pub fn file_names_of(refs: &[FileRef]) -> Vec<String> {
    refs.iter().map(|r| r.name.clone()).collect()
}

/// Một tệp đính kèm đọc lại từ khối prompt
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileRef {
    pub name: String,
    pub path: String,
}

/// Tách khối do [`file_block`] tạo khỏi nội dung người dùng.
/// Phần chữ đứng sau khối (ví dụ ghi chú thư mục làm việc) được giữ lại, nối sau phần chữ trước khối.
pub fn split_file_block(text: &str) -> (String, Vec<FileRef>) {
    let marker = format!("\n\n{FILE_BLOCK_HEADER}\n");
    let (start, body_start) = match text.find(&marker) {
        Some(p) => (p, p + marker.len()),
        None if text.starts_with(&format!("{FILE_BLOCK_HEADER}\n")) => {
            (0, FILE_BLOCK_HEADER.len() + 1)
        }
        None => return (text.to_string(), Vec::new()),
    };
    let mut refs = Vec::new();
    let mut consumed = body_start;
    let mut rest = &text[body_start..];
    loop {
        let (line, after) = match rest.find('\n') {
            Some(p) => (&rest[..p], Some(&rest[p + 1..])),
            None => (rest, None),
        };
        if let Some(entry) = line.strip_prefix("- ") {
            // `<tên> (<kích thước>) -> <đường dẫn>`: dấu ` -> ` cuối cùng là dấu phân tách thật
            if let Some(sep) = entry.rfind(" -> ") {
                let head = &entry[..sep];
                let name = match head.rfind(" (") {
                    Some(p) if head.ends_with(')') => &head[..p],
                    _ => head,
                };
                refs.push(FileRef {
                    name: name.trim().to_string(),
                    path: entry[sep + 4..].trim().to_string(),
                });
                consumed += line.len() + usize::from(after.is_some());
                match after {
                    Some(a) => {
                        rest = a;
                        continue;
                    }
                    None => break,
                }
            }
        }
        if line == FILE_BLOCK_FOOTER {
            consumed += line.len() + usize::from(after.is_some());
        }
        break;
    }
    if refs.is_empty() {
        return (text.to_string(), Vec::new());
    }
    let head = text[..start].trim_end();
    let tail = text[consumed.min(text.len())..].trim();
    let clean = match (head.is_empty(), tail.is_empty()) {
        (_, true) => head.to_string(),
        (true, false) => tail.to_string(),
        (false, false) => format!("{head}\n\n{tail}"),
    };
    (clean, refs)
}

/// Giải base64, chấp nhận cả dạng `data:<mime>;base64,<dữ liệu>`
fn decode_payload(data: &str) -> Result<Vec<u8>, String> {
    let s = data.trim();
    let body = match s
        .strip_prefix("data:")
        .and_then(|rest| rest.find(";base64,"))
    {
        Some(p) => &s["data:".len() + p + ";base64,".len()..],
        None => s,
    };
    let raw = STANDARD
        .decode(body.trim())
        .map_err(|_| "dữ liệu base64 không hợp lệ".to_string())?;
    if raw.is_empty() {
        return Err("file rỗng".to_string());
    }
    Ok(raw)
}

/// Trả về (bytes, MIME, đuôi file). Giữ nguyên file gốc khi đã là PNG/JPEG và không cần thu nhỏ.
fn normalize(raw: &[u8]) -> Result<(Vec<u8>, &'static str, &'static str), String> {
    let format = image::guess_format(raw).map_err(|_| "không phải file ảnh hợp lệ".to_string())?;
    let (mime, ext) = match format {
        ImageFormat::Png => ("image/png", "png"),
        ImageFormat::Jpeg => ("image/jpeg", "jpg"),
        ImageFormat::WebP => ("image/webp", "webp"),
        _ => return Err("chỉ hỗ trợ PNG, JPEG, WebP".to_string()),
    };
    let img = image::load_from_memory_with_format(raw, format)
        .map_err(|e| format!("không đọc được ảnh ({e})"))?;
    let (w, h) = img.dimensions();
    let needs_resize = w.max(h) > MAX_LONG_SIDE;
    if !needs_resize && matches!(format, ImageFormat::Png | ImageFormat::Jpeg) {
        return Ok((raw.to_vec(), mime, ext));
    }

    let img = if needs_resize {
        img.resize(MAX_LONG_SIDE, MAX_LONG_SIDE, FilterType::Lanczos3)
    } else {
        img
    };
    if img.color().has_alpha() {
        let mut cursor = Cursor::new(Vec::new());
        img.write_to(&mut cursor, ImageFormat::Png)
            .map_err(|e| format!("không ghi được PNG ({e})"))?;
        Ok((cursor.into_inner(), "image/png", "png"))
    } else {
        let rgb = img.to_rgb8();
        let mut buf = Vec::new();
        JpegEncoder::new_with_quality(&mut buf, 85)
            .encode_image(&rgb)
            .map_err(|e| format!("không ghi được JPEG ({e})"))?;
        Ok((buf, "image/jpeg", "jpg"))
    }
}

/// Một dòng JSON (kèm `\n`) gửi cho `claude --input-format stream-json`: một lượt người dùng gồm ảnh và chữ.
pub fn claude_stream_input_line(prompt: &str, images: &[PreparedImage]) -> String {
    let mut content: Vec<Value> = images
        .iter()
        .map(|img| {
            json!({
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": img.mime,
                    "data": STANDARD.encode(&img.bytes),
                }
            })
        })
        .collect();
    if !prompt.trim().is_empty() {
        content.push(json!({"type": "text", "text": prompt}));
    }
    // Cùng dạng dòng user mà extension Claude Code ghi vào stdin (`parent_tool_use_id: null` = tin gốc của người
    // dùng, không phải phản hồi của một tool). Đã kiểm chứng dạng này với CLI 2.1.341.
    let msg = json!({
        "type": "user",
        "message": {"role": "user", "content": content},
        "parent_tool_use_id": null,
    });
    format!("{msg}\n")
}

/// Thẻ bọc phần ngữ cảnh hội thoại được bàn giao (`chat/handoff_prompt.rs`) chèn trước prompt người dùng,
/// cùng dạng với khối PM: `<muop-handoff-context version="1" mode="full|delta">…</muop-handoff-context>`.
/// `full` là bàn giao đầy đủ lần đầu, `delta` là các lượt mới phát sinh ở conversation nguồn.
pub const HANDOFF_CONTEXT_OPEN: &str = "<muop-handoff-context";
pub const HANDOFF_CONTEXT_CLOSE: &str = "</muop-handoff-context>";
pub const HANDOFF_CONTEXT_FULL_OPEN: &str = "<muop-handoff-context version=\"1\" mode=\"full\">";
pub const HANDOFF_CONTEXT_DELTA_OPEN: &str = "<muop-handoff-context version=\"1\" mode=\"delta\">";
/// Dạng cũ `[Ngữ cảnh tiếp tục từ máy khác]…[/…]`: chỉ còn để nhận diện transcript đã lưu, không sinh mới.
const LEGACY_HANDOFF_START: &str = "[Ngữ cảnh tiếp tục từ máy khác]";
const LEGACY_HANDOFF_END: &str = "[/Ngữ cảnh tiếp tục từ máy khác]";

/// Nếu `trimmed` mở đầu bằng khối bàn giao thì trả (độ dài thẻ mở, thẻ đóng tương ứng).
/// Thẻ mới chấp nhận thuộc tính bất kỳ (`version`, `mode`...) và phải kết thúc đúng ranh giới thẻ.
fn handoff_head(trimmed: &str) -> Option<(usize, &'static str)> {
    if let Some(rest) = trimmed.strip_prefix(HANDOFF_CONTEXT_OPEN) {
        if !rest.starts_with([' ', '>', '\t', '\r', '\n']) {
            return None;
        }
        let gt = rest.find('>')?;
        return Some((HANDOFF_CONTEXT_OPEN.len() + gt + 1, HANDOFF_CONTEXT_CLOSE));
    }
    if trimmed.starts_with(LEGACY_HANDOFF_START) {
        return Some((LEGACY_HANDOFF_START.len(), LEGACY_HANDOFF_END));
    }
    None
}

/// `true` nếu tin mở đầu (sau khoảng trắng) bằng khối ngữ cảnh bàn giao, dạng mới hoặc cũ.
pub fn starts_with_handoff_context(text: &str) -> bool {
    handoff_head(text.trim_start()).is_some()
}

/// Gỡ bỏ khối ngữ cảnh do bàn giao chèn vào đầu prompt để bong bóng chat chỉ hiện phần người dùng gõ.
pub fn strip_handoff_context(text: &str) -> String {
    let trimmed = text.trim_start();
    let Some((open_len, close)) = handoff_head(trimmed) else {
        return crate::mcp::collapse_mcp_expansion(text);
    };
    let Some(end_pos) = trimmed[open_len..].find(close) else {
        return text.to_string();
    };
    let rest = &trimmed[open_len + end_pos + close.len()..];
    let rest = rest.trim_start_matches(['\r', '\n']).trim();
    crate::mcp::collapse_mcp_expansion(rest)
}

/// Như [`strip_handoff_context`] nhưng trả thêm nguyên khối ngữ cảnh đã gỡ (gồm cả thẻ mở/đóng;
/// rỗng nếu tin không có khối), để client mở xem qua chip "Delta prompt".
pub fn split_handoff_context(text: &str) -> (String, String) {
    let trimmed = text.trim_start();
    if let Some((open_len, close)) = handoff_head(trimmed) {
        if let Some(end_pos) = trimmed[open_len..].find(close) {
            let block = trimmed[..open_len + end_pos + close.len()].to_string();
            return (strip_handoff_context(text), block);
        }
    }
    (strip_handoff_context(text), String::new())
}

/// Prompt gửi agy: nội dung người dùng, kèm khối liệt kê đường dẫn ảnh để agent mở bằng tool đọc file.
pub fn agy_prompt(text: &str, images: &[PreparedImage]) -> String {
    if images.is_empty() {
        return text.to_string();
    }
    let mut s = String::new();
    s.push_str(text);
    s.push_str("\n\n");
    s.push_str(AGY_BLOCK_HEADER);
    s.push('\n');
    for img in images {
        s.push_str("- ");
        s.push_str(&img.path.display().to_string());
        s.push('\n');
    }
    s.push_str("Hãy đọc các ảnh trên bằng công cụ đọc file trước khi trả lời.");
    s
}

/// Tách khối ảnh do [`agy_prompt`] tạo khỏi nội dung người dùng.
/// Trả về (nội dung sạch, đường dẫn các ảnh đính kèm).
pub fn split_agy_attachments(text: &str) -> (String, Vec<String>) {
    let marker = format!("\n\n{AGY_BLOCK_HEADER}\n");
    let Some(pos) = text.find(&marker) else {
        return (text.to_string(), Vec::new());
    };
    let paths = text[pos..]
        .lines()
        .filter_map(|line| line.strip_prefix("- "))
        .map(|p| p.trim().to_string())
        .collect();
    (text[..pos].trim().to_string(), paths)
}

/// Đường dẫn của endpoint lấy ảnh đính kèm (xem `api::chat::handle_chat_attachment`)
pub const ATTACHMENT_URL_PREFIX: &str = "/api/chat/attachment";

/// URL lấy ảnh đã lưu trong thư mục uploads (dùng cho agy, vì đường dẫn nằm trong prompt)
pub fn agy_attachment_url(path: &str) -> String {
    format!("{ATTACHMENT_URL_PREFIX}?path={}", pct_encode(path))
}

/// URL lấy ảnh thứ `index` trong dòng transcript Claude có `uuid` của session `session_id`
pub fn transcript_attachment_url(session_id: &str, uuid: &str, index: usize) -> String {
    format!(
        "{ATTACHMENT_URL_PREFIX}?cid={}&uuid={}&i={index}",
        pct_encode(session_id),
        pct_encode(uuid)
    )
}

/// Mã hoá phần trăm cho giá trị query string
pub fn pct_encode(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for b in value.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~' | b'/') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// MIME của ảnh đã lưu, theo đuôi file do `prepare_images` đặt
fn mime_for_path(path: &std::path::Path) -> &'static str {
    match path.extension().and_then(|e| e.to_str()) {
        Some("png") => "image/png",
        Some("webp") => "image/webp",
        _ => "image/jpeg",
    }
}

/// Ảnh được phép đọc qua `?path=`: chỉ cần đuôi ảnh (png, jpg, jpeg, webp).
/// Không giới hạn theo thư mục project: server chỉ chạy local và người dùng tự
/// chịu trách nhiệm với mọi đường dẫn. Agent đọc ảnh bằng tool (`read_file` của agy, `Read` của Claude),
/// nên ảnh được lấy từ tham số đường dẫn của tool call.
pub(crate) fn is_image_path(file: &std::path::Path) -> bool {
    matches!(
        file.extension().and_then(|e| e.to_str()),
        Some("png" | "jpg" | "jpeg" | "webp")
    )
}

/// Thư mục con của `app_data_dir()` chứa HOME riêng của từng tài khoản sandbox (agy, Claude, Codex).
const SANDBOX_ROOT_DIRS: [&str; 3] = ["agy-sandboxes", "claude-sandboxes", "codex-sandboxes"];

/// Tìm ảnh mà model thấy ở `HOME` của sandbox. Trong sandbox, `HOME` thật của user được gắn đè bằng
/// `<app_data>/<loại>-sandboxes/<id>/home`, nên đường dẫn model ghi (`/home/u/.gemini/.../x.png`) không
/// tồn tại trên máy chủ; file thật nằm dưới HOME của sandbox. Thử lần lượt từng sandbox, chỉ nhận file
/// vẫn nằm trong HOME của sandbox đó (chặn `..` và symlink trỏ ra ngoài).
fn resolve_in_sandbox_homes(path: &Path, host_home: &Path, app_data: &Path) -> Option<PathBuf> {
    let rel = path.strip_prefix(host_home).ok()?;
    if rel.as_os_str().is_empty()
        || !rel
            .components()
            .all(|c| matches!(c, std::path::Component::Normal(_)))
    {
        return None;
    }
    for kind in SANDBOX_ROOT_DIRS {
        let Ok(entries) = std::fs::read_dir(app_data.join(kind)) else {
            continue;
        };
        let mut ids: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
        ids.sort();
        for root in ids {
            let home = root.join("home");
            let Ok(file) = home.join(rel).canonicalize() else {
                continue;
            };
            let Ok(home_real) = home.canonicalize() else {
                continue;
            };
            if file.starts_with(&home_real) && file.is_file() {
                return Some(file);
            }
        }
    }
    None
}

/// Đọc ảnh theo đường dẫn tuyệt đối (xem [`is_image_path`]). Không có trên máy chủ thì tìm trong HOME
/// của các tài khoản sandbox (ảnh do model đọc trong sandbox, xem [`resolve_in_sandbox_homes`]).
pub fn read_uploaded_image(path: &str) -> Result<(Vec<u8>, &'static str), String> {
    let requested = PathBuf::from(path);
    let file = match requested.canonicalize() {
        Ok(file) => file,
        Err(_) => resolve_in_sandbox_homes(
            &requested,
            &crate::infra::paths::home_dir(),
            &crate::infra::paths::app_data_dir(),
        )
        .ok_or_else(|| "không tìm thấy ảnh".to_string())?,
    };
    if !is_image_path(&file) {
        return Err("không phải file ảnh (png, jpg, jpeg, webp)".to_string());
    }
    let bytes = std::fs::read(&file).map_err(|e| format!("không đọc được ảnh: {e}"))?;
    Ok((bytes, mime_for_path(&file)))
}

/// Lấy ảnh thứ `index` trong block `image` của dòng user có `uuid` ở transcript Claude.
/// Ảnh được Claude lưu dạng base64 nên đọc lại từ transcript, không cần file riêng.
pub fn read_transcript_image(
    jsonl: &std::path::Path,
    uuid: &str,
    index: usize,
) -> Result<(Vec<u8>, String), String> {
    use std::io::{BufRead, BufReader};
    let file = std::fs::File::open(jsonl).map_err(|_| "không mở được transcript".to_string())?;
    for line in BufReader::new(file).lines() {
        let Ok(line) = line else { continue };
        if !line.contains(uuid) {
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if v.get("uuid").and_then(|x| x.as_str()) != Some(uuid) {
            continue;
        }
        // Ảnh nằm trực tiếp trong tin (người dùng đính kèm) hoặc lồng trong `tool_result`
        // (kết quả `Read` ảnh của Claude), theo thứ tự xuất hiện.
        let image = v["message"]["content"]
            .as_array()
            .into_iter()
            .flatten()
            .flat_map(|b| match b.get("type").and_then(|x| x.as_str()) {
                Some("image") => vec![b],
                Some("tool_result") => b
                    .get("content")
                    .and_then(|c| c.as_array())
                    .into_iter()
                    .flatten()
                    .filter(|p| p.get("type").and_then(|x| x.as_str()) == Some("image"))
                    .collect(),
                _ => Vec::new(),
            })
            .nth(index)
            .ok_or_else(|| "không có ảnh ở vị trí này".to_string())?;
        let data = image["source"]["data"]
            .as_str()
            .ok_or_else(|| "ảnh không có dữ liệu".to_string())?;
        let mime = image["source"]["media_type"]
            .as_str()
            .unwrap_or("image/jpeg")
            .to_string();
        let bytes = STANDARD
            .decode(data)
            .map_err(|_| "dữ liệu ảnh hỏng".to_string())?;
        return Ok((bytes, mime));
    }
    Err("không tìm thấy tin nhắn chứa ảnh".to_string())
}

#[cfg(test)]
mod sandbox_image_tests {
    use super::*;

    #[test]
    fn maps_host_home_path_into_sandbox_home() {
        let base = std::env::temp_dir().join(format!("muop-sbimg-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let host_home = Path::new("/home/someone");
        let app_data = base.join("data");
        let rel = ".gemini/antigravity/brain/c1/.tempmediaStorage/media_x.png";
        let sb_home = app_data.join("agy-sandboxes/sb-1/home");
        std::fs::create_dir_all(sb_home.join(".gemini/antigravity/brain/c1/.tempmediaStorage"))
            .unwrap();
        std::fs::write(sb_home.join(rel), b"png").unwrap();
        // Tệp nằm ngoài HOME của sandbox, có symlink trỏ tới
        std::fs::write(base.join("secret.png"), b"secret").unwrap();
        std::os::unix::fs::symlink(base.join("secret.png"), sb_home.join("link.png")).unwrap();

        let ok = resolve_in_sandbox_homes(&host_home.join(rel), host_home, &app_data);
        assert_eq!(ok, Some(sb_home.join(rel).canonicalize().unwrap()));
        // Không nằm dưới HOME thật: không ánh xạ
        assert_eq!(
            resolve_in_sandbox_homes(Path::new("/tmp/x.png"), host_home, &app_data),
            None
        );
        // `..` bị chặn
        assert_eq!(
            resolve_in_sandbox_homes(&host_home.join("../x.png"), host_home, &app_data),
            None
        );
        // Symlink thoát khỏi HOME của sandbox bị chặn
        assert_eq!(
            resolve_in_sandbox_homes(&host_home.join("link.png"), host_home, &app_data),
            None
        );
        let _ = std::fs::remove_dir_all(&base);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn png_bytes(w: u32, h: u32, alpha: bool) -> Vec<u8> {
        let mut cursor = Cursor::new(Vec::new());
        if alpha {
            let img = image::RgbaImage::from_pixel(w, h, image::Rgba([200, 30, 30, 128]));
            image::DynamicImage::ImageRgba8(img)
                .write_to(&mut cursor, ImageFormat::Png)
                .unwrap();
        } else {
            let img = image::RgbImage::from_pixel(w, h, image::Rgb([200, 30, 30]));
            image::DynamicImage::ImageRgb8(img)
                .write_to(&mut cursor, ImageFormat::Png)
                .unwrap();
        }
        cursor.into_inner()
    }

    fn chat_image(raw: &[u8]) -> ChatImage {
        ChatImage {
            name: "test.png".into(),
            mime_type: "image/png".into(),
            data_base64: STANDARD.encode(raw),
        }
    }

    #[test]
    fn small_png_is_kept_as_is() {
        let raw = png_bytes(32, 16, false);
        let (bytes, mime, ext) = normalize(&raw).unwrap();
        assert_eq!(bytes, raw);
        assert_eq!((mime, ext), ("image/png", "png"));
    }

    #[test]
    fn large_image_is_resized_to_long_side_limit() {
        let raw = png_bytes(3000, 1500, false);
        let (bytes, mime, _) = normalize(&raw).unwrap();
        assert_eq!(mime, "image/jpeg");
        let out = image::load_from_memory(&bytes).unwrap();
        assert_eq!(out.width(), MAX_LONG_SIDE);
        assert!(out.height() <= MAX_LONG_SIDE);
    }

    #[test]
    fn png_with_alpha_stays_png_when_resized() {
        let raw = png_bytes(2000, 2000, true);
        let (_, mime, ext) = normalize(&raw).unwrap();
        assert_eq!((mime, ext), ("image/png", "png"));
    }

    #[test]
    fn non_image_payload_is_rejected() {
        let err = normalize(b"hello world, not an image").unwrap_err();
        assert!(err.contains("không phải file ảnh"));
    }

    #[test]
    fn bad_base64_is_rejected() {
        let img = ChatImage {
            name: "x.png".into(),
            mime_type: String::new(),
            data_base64: "!!!not-base64!!!".into(),
        };
        assert!(prepare_attachments(&[img]).is_err());
    }

    #[test]
    fn data_url_prefix_is_accepted() {
        let raw = png_bytes(8, 8, false);
        let data = format!("data:image/png;base64,{}", STANDARD.encode(&raw));
        assert_eq!(decode_payload(&data).unwrap(), raw);
    }

    #[test]
    fn too_many_images_is_rejected() {
        let raw = png_bytes(4, 4, false);
        let imgs: Vec<ChatImage> = (0..=MAX_IMAGES).map(|_| chat_image(&raw)).collect();
        let tmp = temp_uploads("too-many-images");
        let err = prepare_attachments_in(&imgs, &tmp).unwrap_err();
        assert!(err.contains("Tối đa 6 ảnh"), "{err}");
        // Tin bị từ chối không để lại tệp nào
        assert!(!tmp.exists());
    }

    fn temp_uploads(tag: &str) -> PathBuf {
        use std::sync::atomic::{AtomicU64, Ordering};
        static N: AtomicU64 = AtomicU64::new(0);
        std::env::temp_dir().join(format!(
            "muop-att-{tag}-{}-{}",
            std::process::id(),
            N.fetch_add(1, Ordering::Relaxed)
        ))
    }

    fn chat_file(name: &str, raw: &[u8]) -> ChatImage {
        ChatImage {
            name: name.into(),
            mime_type: "application/octet-stream".into(),
            data_base64: STANDARD.encode(raw),
        }
    }

    #[test]
    fn txt_and_pdf_are_stored_as_files_with_absolute_paths() {
        let tmp = temp_uploads("files");
        let items = vec![
            chat_file("ghi chú.txt", b"xin chao\n"),
            chat_file("bao-cao.pdf", b"%PDF-1.4\n%fake\n"),
        ];
        let (images, files) = prepare_attachments_in(&items, &tmp).unwrap();
        assert!(images.is_empty());
        assert_eq!(files.len(), 2);
        assert_eq!(files[0].name, "ghi chú.txt");
        assert_eq!(files[1].name, "bao-cao.pdf");
        for (f, content) in files
            .iter()
            .zip([&b"xin chao\n"[..], &b"%PDF-1.4\n%fake\n"[..]])
        {
            assert!(f.path.is_absolute());
            assert!(f.path.starts_with(tmp.join("files")));
            assert_eq!(std::fs::read(&f.path).unwrap(), content);
            assert_eq!(f.bytes_len, content.len());
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let mode = std::fs::metadata(&f.path).unwrap().permissions().mode();
                assert_eq!(mode & 0o111, 0, "tệp không được có bit thực thi");
                assert_eq!(mode & 0o777, 0o600);
            }
        }
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn images_keep_old_path_and_mixed_message_splits_correctly() {
        let tmp = temp_uploads("mixed");
        let png = png_bytes(16, 16, false);
        // MIME khai báo sai: server vẫn nhận ra ảnh theo nội dung, và tệp "x.png" không phải ảnh là tệp
        let items = vec![
            chat_image(&png),
            chat_file("ghi-chu.txt", b"abc"),
            chat_file("gia-anh.png", b"day khong phai anh"),
        ];
        let (images, files) = prepare_attachments_in(&items, &tmp).unwrap();
        assert_eq!(images.len(), 1);
        assert_eq!(images[0].mime, "image/png");
        assert_eq!(images[0].path.parent().unwrap(), tmp.as_path());
        assert_eq!(files.len(), 2);
        assert_eq!(files[1].name, "gia-anh.png");
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn more_than_ten_attachments_is_rejected() {
        let tmp = temp_uploads("ten");
        let items: Vec<ChatImage> = (0..=MAX_ATTACHMENTS)
            .map(|i| chat_file(&format!("f{i}.txt"), b"x"))
            .collect();
        let err = prepare_attachments_in(&items, &tmp).unwrap_err();
        assert!(err.contains("Tối đa 10"), "{err}");
        assert!(!tmp.exists());
        // Đúng 10 thì được
        let ok: Vec<ChatImage> = items.into_iter().take(MAX_ATTACHMENTS).collect();
        assert_eq!(prepare_attachments_in(&ok, &tmp).unwrap().1.len(), 10);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn file_over_20_mb_is_rejected_and_nothing_is_written() {
        let tmp = temp_uploads("big");
        let big = vec![7u8; MAX_FILE_BYTES + 1];
        let items = vec![chat_file("nho.txt", b"ok"), chat_file("to.bin", &big)];
        let err = prepare_attachments_in(&items, &tmp).unwrap_err();
        assert!(err.contains("to.bin") && err.contains("20 MB"), "{err}");
        assert!(!tmp.exists(), "tin bị từ chối không được để lại tệp");
        // Đúng giới hạn thì được
        let edge = vec![chat_file("vua.bin", &vec![7u8; MAX_FILE_BYTES])];
        assert_eq!(prepare_attachments_in(&edge, &tmp).unwrap().1.len(), 1);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn dangerous_names_are_sanitized_and_stay_inside_uploads() {
        let tmp = temp_uploads("names");
        let names = [
            "../../etc/passwd",
            "..\\..\\windows\\system32\\x.dll",
            "",
            "   ",
            "..",
            "a/b/c.txt",
            "tên:tệp*lạ?.txt",
            "日本語のファイル.md",
            "ctrl\u{0007}\nchar.txt",
        ];
        let items: Vec<ChatImage> = names.iter().map(|n| chat_file(n, b"data")).collect();
        let (_, files) = prepare_attachments_in(&items, &tmp).unwrap();
        let root = tmp.join("files").canonicalize().unwrap();
        for f in &files {
            let real = f.path.canonicalize().unwrap();
            assert!(
                real.starts_with(&root),
                "{} thoát khỏi uploads",
                real.display()
            );
            let name = f.path.file_name().unwrap().to_string_lossy().into_owned();
            assert!(!name.contains(['/', '\\', ':', '*', '?']), "{name}");
            assert!(!name.contains(".."), "{name}");
            assert!(!name.is_empty());
            // Mỗi tệp nằm trong thư mục riêng: một cấp dưới `files/`
            assert_eq!(real.parent().unwrap().parent().unwrap(), root);
        }
        assert_eq!(files[0].path.file_name().unwrap(), "passwd");
        assert_eq!(files[2].path.file_name().unwrap(), "tep-3");
        assert_eq!(files[4].path.file_name().unwrap(), "tep-5");
        assert_eq!(files[7].path.file_name().unwrap(), "日本語のファイル.md");
        // Không có gì được ghi ngoài `files/`
        assert_eq!(std::fs::read_dir(&tmp).unwrap().count(), 1);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn same_name_never_overwrites() {
        let tmp = temp_uploads("same");
        let items = vec![chat_file("a.txt", b"mot"), chat_file("a.txt", b"hai")];
        let (_, files) = prepare_attachments_in(&items, &tmp).unwrap();
        assert_ne!(files[0].path, files[1].path);
        assert_eq!(std::fs::read(&files[0].path).unwrap(), b"mot");
        assert_eq!(std::fs::read(&files[1].path).unwrap(), b"hai");
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn long_name_is_truncated_but_keeps_extension() {
        let name = format!("{}.pdf", "x".repeat(300));
        let out = sanitize_file_name(&name, 1);
        assert_eq!(out.chars().count(), MAX_FILE_NAME_CHARS);
        assert!(out.ends_with(".pdf"));
    }

    fn sample_files() -> Vec<PreparedFile> {
        vec![
            PreparedFile {
                name: "báo cáo (v2).pdf".into(),
                mime: "application/pdf".into(),
                bytes_len: 1536,
                path: PathBuf::from("/u/files/1/bao cao.pdf"),
            },
            PreparedFile {
                name: "a -> b.txt".into(),
                mime: String::new(),
                bytes_len: 12,
                path: PathBuf::from("/u/files/2/a b.txt"),
            },
        ]
    }

    #[test]
    fn file_block_round_trips_for_claude_text() {
        let text = format!("Đọc giúp tôi{}", file_block(&sample_files()));
        assert!(text.contains("- báo cáo (v2).pdf (1.5 KB) -> /u/files/1/bao cao.pdf"));
        let (clean, refs) = split_file_block(&text);
        assert_eq!(clean, "Đọc giúp tôi");
        assert_eq!(
            refs,
            vec![
                FileRef {
                    name: "báo cáo (v2).pdf".into(),
                    path: "/u/files/1/bao cao.pdf".into()
                },
                FileRef {
                    name: "a -> b.txt".into(),
                    path: "/u/files/2/a b.txt".into()
                },
            ]
        );
    }

    #[test]
    fn file_block_round_trips_for_agy_with_images() {
        let imgs = vec![PreparedImage {
            mime: "image/png",
            bytes: vec![],
            path: PathBuf::from("/x/a.png"),
        }];
        let with_files = format!("So sánh{}", file_block(&sample_files()));
        let prompt = agy_prompt(&with_files, &imgs);
        // Thứ tự scanner agy: ảnh, rồi khối tệp
        let (t, paths) = split_agy_attachments(&prompt);
        assert_eq!(paths, vec!["/x/a.png".to_string()]);
        let (clean, refs) = split_file_block(&t);
        assert_eq!(clean, "So sánh");
        assert_eq!(refs.len(), 2);
        // Thứ tự ngược: khối tệp tách trước, phần chữ sau khối được giữ để các bước sau cắt tiếp
        let (mid, refs2) = split_file_block(&prompt);
        assert_eq!(refs2.len(), 2);
        assert!(mid.starts_with("So sánh"));
        assert!(!mid.contains(FILE_BLOCK_HEADER));
    }

    #[test]
    fn split_file_block_without_block_or_entries_keeps_text() {
        assert_eq!(
            split_file_block("Chỉ có chữ"),
            ("Chỉ có chữ".to_string(), Vec::new())
        );
        let fake = format!("Hỏi về \"{FILE_BLOCK_HEADER}\" trong prompt");
        assert_eq!(split_file_block(&fake), (fake.clone(), Vec::new()));
        assert_eq!(file_block(&[]), "");
    }

    #[test]
    fn file_only_message_has_no_leftover_text() {
        let text = format!(
            "Hãy đọc các tệp đính kèm.{}",
            file_block(&sample_files()[..1])
        );
        let (clean, refs) = split_file_block(&text);
        assert_eq!(clean, "Hãy đọc các tệp đính kèm.");
        assert_eq!(refs.len(), 1);
    }

    #[test]
    fn claude_line_has_image_block_before_text() {
        let img = PreparedImage {
            mime: "image/png",
            bytes: vec![1, 2, 3],
            path: PathBuf::from("/tmp/a.png"),
        };
        let line = claude_stream_input_line("Mô tả ảnh", &[img]);
        assert!(line.ends_with('\n'));
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["type"], "user");
        let content = &v["message"]["content"];
        assert_eq!(content[0]["type"], "image");
        assert_eq!(content[0]["source"]["media_type"], "image/png");
        assert_eq!(content[0]["source"]["data"], STANDARD.encode([1, 2, 3]));
        assert_eq!(content[1]["type"], "text");
        assert_eq!(content[1]["text"], "Mô tả ảnh");
    }

    #[test]
    fn agy_prompt_round_trips_through_split() {
        let imgs = vec![
            PreparedImage {
                mime: "image/png",
                bytes: vec![],
                path: PathBuf::from("/x/a.png"),
            },
            PreparedImage {
                mime: "image/jpeg",
                bytes: vec![],
                path: PathBuf::from("/x/b.jpg"),
            },
        ];
        let prompt = agy_prompt("So sánh hai ảnh", &imgs);
        assert!(prompt.contains("/x/a.png") && prompt.contains("/x/b.jpg"));
        let (text, paths) = split_agy_attachments(&prompt);
        assert_eq!(text, "So sánh hai ảnh");
        assert_eq!(paths, vec!["/x/a.png".to_string(), "/x/b.jpg".to_string()]);
    }

    #[test]
    fn split_without_block_keeps_text() {
        assert_eq!(
            split_agy_attachments("Chỉ có chữ"),
            ("Chỉ có chữ".to_string(), Vec::new())
        );
    }

    #[test]
    fn agy_prompt_without_images_is_plain_text() {
        assert_eq!(agy_prompt("hi", &[]), "hi");
    }

    #[test]
    fn transcript_image_is_read_back_by_uuid_and_index() {
        let raw = png_bytes(8, 8, false);
        let line = serde_json::json!({
            "type": "user",
            "uuid": "abc-123",
            "message": {"role": "user", "content": [
                {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": STANDARD.encode(&raw)}},
                {"type": "text", "text": "mô tả"}
            ]}
        });
        let dir = std::env::temp_dir().join(format!("muop-att-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("s.jsonl");
        std::fs::write(&file, format!("{{\"type\":\"assistant\"}}\n{line}\n")).unwrap();
        let (bytes, mime) = read_transcript_image(&file, "abc-123", 0).unwrap();
        assert_eq!(bytes, raw);
        assert_eq!(mime, "image/png");
        assert!(read_transcript_image(&file, "abc-123", 1).is_err());
        assert!(read_transcript_image(&file, "khong-co", 0).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn pct_encode_escapes_spaces_and_unicode() {
        assert_eq!(pct_encode("a b/é.png"), "a%20b/%C3%A9.png");
    }

    #[test]
    fn handoff_context_wrapper_is_stripped_from_prompt() {
        for open in [HANDOFF_CONTEXT_FULL_OPEN, HANDOFF_CONTEXT_DELTA_OPEN] {
            let wrapped =
                format!("{open}\nLịch sử cũ...\n{HANDOFF_CONTEXT_CLOSE}\n\nTiếp tục sửa bug");
            assert!(starts_with_handoff_context(&wrapped));
            assert_eq!(strip_handoff_context(&wrapped), "Tiếp tục sửa bug");
            let (clean, hidden) = split_handoff_context(&wrapped);
            assert_eq!(clean, "Tiếp tục sửa bug");
            assert!(hidden.starts_with(open));
            assert!(hidden.ends_with(HANDOFF_CONTEXT_CLOSE));
            assert!(hidden.contains("Lịch sử cũ"));
        }
        assert_eq!(strip_handoff_context("Tin nhắn thường"), "Tin nhắn thường");
        assert!(!starts_with_handoff_context("Tin nhắn thường"));
        // Thẻ chỉ giống tiền tố nhưng không phải thẻ bàn giao thì giữ nguyên
        let other = "<muop-handoff-contextual>x</muop-handoff-context>\nTiếp";
        assert!(!starts_with_handoff_context(other));
        assert_eq!(
            split_handoff_context("Tin nhắn thường"),
            ("Tin nhắn thường".to_string(), String::new())
        );
    }

    #[test]
    fn legacy_bracket_handoff_wrapper_still_stripped() {
        let wrapped = "[Ngữ cảnh tiếp tục từ máy khác]\nLịch sử cũ...\n[/Ngữ cảnh tiếp tục từ máy khác]\n\nTiếp tục sửa bug";
        assert!(starts_with_handoff_context(wrapped));
        assert_eq!(strip_handoff_context(wrapped), "Tiếp tục sửa bug");
        let (clean, hidden) = split_handoff_context(wrapped);
        assert_eq!(clean, "Tiếp tục sửa bug");
        assert!(hidden.starts_with("[Ngữ cảnh tiếp tục từ máy khác]"));
        assert!(hidden.ends_with("[/Ngữ cảnh tiếp tục từ máy khác]"));
    }
}

#[cfg(test)]
mod image_path_tests {
    use super::is_image_path;
    use std::path::Path;

    #[test]
    fn image_extensions_are_allowed_from_any_directory() {
        assert!(is_image_path(Path::new("/tmp/muop-zalo-img/check.png")));
        assert!(is_image_path(Path::new(
            "/h/Documents/proj/docs/screen.jpg"
        )));
        assert!(is_image_path(Path::new("/mnt/x/icon.webp")));
        assert!(is_image_path(Path::new(
            "/h/.gemini/antigravity/brain/c/s5.jpeg"
        )));
    }

    #[test]
    fn non_image_extensions_are_refused() {
        assert!(!is_image_path(Path::new("/h/proj/notes.txt")));
        assert!(!is_image_path(Path::new("/h/proj/.env")));
        assert!(!is_image_path(Path::new("/h/brain/c/transcript.jsonl")));
        assert!(!is_image_path(Path::new("/etc/passwd")));
    }
}
