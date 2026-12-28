//! Thao tác hệ thống tệp cho Explorer, chạy trên luồng blocking của API.

use crate::infra::paths::home_dir;
use crate::models::ServerFileOperationStatus;
use std::ffi::CString;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::SystemTime;
use uuid::Uuid;

pub const MAX_WRITE_BYTES: usize = 5 * 1024 * 1024;
// Mỗi byte UTF-8 có thể được biểu diễn bằng tối đa sáu byte escape JSON.
pub const MAX_WRITE_BODY_BYTES: usize = 6 * MAX_WRITE_BYTES + 64 * 1024;

#[derive(Debug)]
pub struct FileOpError {
    pub code: &'static str,
    pub message: String,
    pub mtime_ms: i64,
}

impl FileOpError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            mtime_ms: 0,
        }
    }

    fn io(action: &str, error: io::Error) -> Self {
        let code = match error.kind() {
            io::ErrorKind::NotFound => "not_found",
            io::ErrorKind::AlreadyExists => "exists",
            io::ErrorKind::PermissionDenied => "permission_denied",
            _ => "io_error",
        };
        Self::new(code, format!("Không thể {action}: {error}"))
    }
}

impl From<Result<(), FileOpError>> for ServerFileOperationStatus {
    fn from(result: Result<(), FileOpError>) -> Self {
        match result {
            Ok(()) => Self {
                ok: true,
                error: String::new(),
                error_code: "",
            },
            Err(error) => Self {
                ok: false,
                error: error.message,
                error_code: error.code,
            },
        }
    }
}

pub fn normalize_path(raw: &str) -> Result<PathBuf, FileOpError> {
    let path = Path::new(raw);
    if !path.is_absolute() || raw.contains('\0') {
        return Err(FileOpError::new(
            "invalid_path",
            "Đường dẫn phải là đường dẫn tuyệt đối và không chứa ký tự NUL",
        ));
    }

    let mut normalized = PathBuf::from("/");
    for part in path.components() {
        match part {
            Component::Normal(name) => normalized.push(name),
            Component::ParentDir => {
                normalized.pop();
            }
            _ => {}
        }
    }
    Ok(normalized)
}

pub fn mtime_ms(metadata: &Metadata) -> i64 {
    let Ok(modified) = metadata.modified() else {
        return 0;
    };
    let nanos = match modified.duration_since(SystemTime::UNIX_EPOCH) {
        Ok(since) => since.as_nanos() as i128,
        Err(before) => -(before.duration().as_nanos() as i128),
    };
    i64::try_from(nanos.div_euclid(1_000_000)).unwrap_or(0)
}

fn destination_exists() -> FileOpError {
    FileOpError::new("exists", "Đường dẫn đích đã tồn tại")
}

fn mtime_conflict(current_mtime: i64) -> FileOpError {
    FileOpError {
        mtime_ms: current_mtime,
        ..FileOpError::new("conflict", "Tệp đã thay đổi trên máy chủ")
    }
}

fn write_target(
    path: &Path,
    create: bool,
    expected_mtime_ms: Option<i64>,
    create_only: bool,
) -> Result<Option<Metadata>, FileOpError> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(_) if create_only => return Err(destination_exists()),
        Err(e) if create_only && e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Ok(meta) if meta.is_file() => Some(meta),
        Ok(_) => {
            return Err(FileOpError::new(
                "invalid_path",
                "Chỉ có thể ghi vào tệp thường",
            ))
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound && create => None,
        Err(e) => return Err(FileOpError::io("kiểm tra tệp cần ghi", e)),
    };
    let current_mtime = metadata.as_ref().map_or(0, mtime_ms);
    if expected_mtime_ms.is_some_and(|expected| expected != current_mtime) {
        return Err(mtime_conflict(current_mtime));
    }
    Ok(metadata)
}

/// Ghi bằng tệp tạm cùng thư mục. `create_only` dùng đổi tên độc quyền của
/// hệ điều hành, trả lỗi nếu hệ thống tệp không hỗ trợ và không ghi đè.
///
/// Khi thay thế, mutex của API chỉ tuần tự hóa các thao tác trong tiến trình.
/// Kiểm tra mtime là nỗ lực phát hiện xung đột, không khóa tiến trình ngoài.
/// Độ phân giải của hệ thống tệp, mtime đầu vào theo mili giây và khoảng
/// giữa stat cuối và rename vẫn có thể làm lọt thay đổi. Không hoán đổi rồi
/// hoàn tác vì bản lỗi sẽ lộ ra và hoàn tác có thể ghi đè một lượt sửa khác.
pub fn write_file(
    raw: &str,
    content: &str,
    expected_mtime_ms: Option<i64>,
    create: bool,
    create_only: bool,
) -> Result<i64, FileOpError> {
    if content.len() > MAX_WRITE_BYTES {
        return Err(FileOpError::new("too_large", "Nội dung vượt quá 5 MB"));
    }
    let path = normalize_path(raw)?;
    let original = write_target(&path, create, expected_mtime_ms, create_only)?;
    let parent = path
        .parent()
        .ok_or_else(|| FileOpError::new("invalid_path", "Đường dẫn tệp không hợp lệ"))?;
    let (temp, modified) = (|| -> io::Result<_> {
        let (mut file, temp) =
            PendingFile::create(parent.join(format!(".muop-write-{}", Uuid::new_v4())))?;
        file.write_all(content.as_bytes())?;
        if let Some(meta) = &original {
            file.set_permissions(PermissionsExt::from_mode(
                meta.permissions().mode() & 0o7777,
            ))?;
        }
        file.sync_all()?;
        let modified = mtime_ms(&file.metadata()?);
        Ok((temp, modified))
    })()
    .map_err(|e| FileOpError::io("chuẩn bị nội dung tệp", e))?;

    if let Some(original) = original {
        replace_existing(temp, &path, expected_mtime_ms.map(|_| &original))?;
    } else {
        if !create_only {
            // Giữ cách báo conflict của create khi đích xuất hiện trong lúc ghi.
            write_target(&path, create, expected_mtime_ms, false)?;
        }
        install_new(temp, &path)?;
    }
    Ok(modified)
}

fn install_new(mut temp: PendingFile, path: &Path) -> Result<(), FileOpError> {
    rename_exclusive(&temp.path, path).map_err(|e| match e.kind() {
        io::ErrorKind::AlreadyExists => destination_exists(),
        _ => FileOpError::io("tạo tệp mới", e),
    })?;
    temp.keep = true;
    Ok(())
}

fn replace_existing(
    mut temp: PendingFile,
    path: &Path,
    expected: Option<&Metadata>,
) -> Result<(), FileOpError> {
    // Chuẩn bị cả hai chuỗi trước stat để không cấp phát giữa stat và rename.
    let c_path = |p: &Path| {
        CString::new(p.as_os_str().as_bytes())
            .map_err(|_| FileOpError::new("invalid_path", "Đường dẫn chứa ký tự NUL"))
    };
    let from = c_path(&temp.path)?;
    let to = c_path(path)?;
    let current =
        fs::symlink_metadata(path).map_err(|e| FileOpError::io("kiểm tra tệp cần ghi", e))?;
    if !current.is_file() {
        return Err(FileOpError::new(
            "invalid_path",
            "Chỉ có thể ghi vào tệp thường",
        ));
    }
    // Mốc ban đầu đã khớp expectedMtimeMs. Giữ cả phần dưới mili giây khi đối chiếu lại.
    if expected.is_some_and(|old| {
        old.mtime() != current.mtime() || old.mtime_nsec() != current.mtime_nsec()
    }) {
        return Err(mtime_conflict(mtime_ms(&current)));
    }
    // SAFETY: Hai CString còn sống trong suốt lời gọi và đều kết thúc bằng NUL.
    if unsafe { libc::rename(from.as_ptr(), to.as_ptr()) } != 0 {
        return Err(FileOpError::io("ghi tệp", io::Error::last_os_error()));
    }
    temp.keep = true;
    Ok(())
}

pub fn create_path(raw: &str, kind: &str) -> Result<(), FileOpError> {
    let path = normalize_path(raw)?;
    if !matches!(kind, "file" | "dir") {
        return Err(FileOpError::new(
            "invalid_kind",
            "Loại phải là file hoặc dir",
        ));
    }
    let result = (|| {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        if kind == "dir" {
            fs::create_dir(path)
        } else {
            OpenOptions::new().write(true).create_new(true).open(path)?;
            Ok(())
        }
    })();
    result.map_err(|e| FileOpError::io("tạo tệp hoặc thư mục", e))
}

pub fn rename_path(from: &str, to: &str) -> Result<(), FileOpError> {
    let from = normalize_path(from)?;
    let to = normalize_path(to)?;
    let result = (|| {
        fs::symlink_metadata(&from)?;
        match fs::symlink_metadata(&to) {
            Ok(_) => return Err(io::ErrorKind::AlreadyExists.into()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        if let Some(parent) = to.parent() {
            fs::create_dir_all(parent)?;
        }
        rename_exclusive(&from, &to)
    })();
    result.map_err(|e| FileOpError::io("đổi tên", e))
}

fn rename_exclusive(from: &Path, to: &Path) -> io::Result<()> {
    let from = CString::new(from.as_os_str().as_bytes())?;
    let to = CString::new(to.as_os_str().as_bytes())?;
    // Dùng cờ của hệ điều hành để không ghi đè cả khi đích xuất hiện cùng lúc.
    #[cfg(target_os = "linux")]
    let result = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    #[cfg(target_os = "macos")]
    let result = unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) };
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

pub fn delete_path(raw: &str, permanent: bool) -> Result<bool, FileOpError> {
    let path = normalize_path(raw)?;
    let home = home_dir();
    let protected = || FileOpError::new("protected", "Không thể xóa đường dẫn được bảo vệ");
    if path.components().count() < 3
        || home.to_str().and_then(|h| normalize_path(h).ok()).as_ref() == Some(&path)
    {
        return Err(protected());
    }

    let meta = fs::symlink_metadata(&path).map_err(|e| FileOpError::io("kiểm tra đường dẫn", e))?;
    if meta.is_dir() {
        let resolved =
            fs::canonicalize(&path).map_err(|e| FileOpError::io("kiểm tra thư mục cần xóa", e))?;
        if resolved.components().count() < 3 || fs::canonicalize(&home).is_ok_and(|h| h == resolved)
        {
            return Err(protected());
        }
    }

    if !permanent {
        move_to_trash(&path, &home).map_err(|e| {
            FileOpError::new(
                "trash_unavailable",
                format!("Không thể chuyển vào thùng rác: {e}"),
            )
        })?;
        return Ok(true);
    }

    let result = if meta.is_dir() {
        fs::remove_dir_all(path)
    } else {
        fs::remove_file(path)
    };
    result.map_err(|e| FileOpError::io("xóa đường dẫn", e))?;
    Ok(false)
}

struct PendingFile {
    path: PathBuf,
    keep: bool,
}

impl PendingFile {
    fn create(path: PathBuf) -> io::Result<(File, Self)> {
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)?;
        Ok((file, Self { path, keep: false }))
    }
}

impl Drop for PendingFile {
    fn drop(&mut self) {
        if !self.keep {
            let _ = fs::remove_file(&self.path);
        }
    }
}

#[cfg(target_os = "linux")]
fn move_to_trash(path: &Path, home: &Path) -> io::Result<()> {
    let data_home = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| home.join(".local/share"));
    move_to_xdg_trash(path, &data_home.join("Trash"))
}

#[cfg(target_os = "linux")]
fn move_to_xdg_trash(path: &Path, trash: &Path) -> io::Result<()> {
    let files = trash.join("files");
    let info = trash.join("info");
    for dir in [trash, &files, &info] {
        ensure_trash_dir(dir)?;
    }

    let mut encoded_path = String::new();
    for &b in path.as_os_str().as_bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'/' | b'-' | b'_' | b'.' | b'~' => {
                encoded_path.push(char::from(b));
            }
            _ => {
                use std::fmt::Write as _;
                let _ = write!(encoded_path, "%{b:02X}");
            }
        }
    }
    let date = chrono::Local::now().format("%Y-%m-%dT%H:%M:%S");
    try_trash_names(path, 245, |name| {
        let (mut record, mut pending) =
            PendingFile::create(info.join(format!("{name}.trashinfo")))?;
        write!(
            record,
            "[Trash Info]\nPath={encoded_path}\nDeletionDate={date}\n"
        )?;
        record.sync_all()?;
        rename_exclusive(path, &files.join(name))?;
        pending.keep = true;
        Ok(())
    })
}

#[cfg(target_os = "macos")]
fn move_to_trash(path: &Path, home: &Path) -> io::Result<()> {
    let trash = home.join(".Trash");
    ensure_trash_dir(&trash)?;
    try_trash_names(path, 255, |name| rename_exclusive(path, &trash.join(name)))
}

fn ensure_trash_dir(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt};
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)?;
    let meta = fs::symlink_metadata(path)?;
    if !meta.is_dir() || meta.uid() != unsafe { libc::geteuid() } || meta.mode() & 0o022 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Thư mục thùng rác không an toàn hoặc không thuộc người dùng hiện tại",
        ));
    }
    Ok(())
}

fn try_trash_names(
    path: &Path,
    max_name_bytes: usize,
    mut move_entry: impl FnMut(&str) -> io::Result<()>,
) -> io::Result<()> {
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    if name.len() <= max_name_bytes {
        match move_entry(name) {
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            result => return result,
        }
    }

    let suffix = format!(".{}", Uuid::new_v4());
    let mut cutoff = name.len().min(max_name_bytes - suffix.len());
    while !name.is_char_boundary(cutoff) {
        cutoff -= 1;
    }
    move_entry(&format!("{}{suffix}", &name[..cutoff]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("muop-files-{}", Uuid::new_v4()));
            fs::create_dir(&path).unwrap();
            Self(path)
        }

        fn path(&self, name: &str) -> String {
            self.0.join(name).into_os_string().into_string().unwrap()
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn writes_new_file_with_exact_utf8_and_line_endings() {
        let dir = TestDir::new();
        let path = dir.path("new.txt");
        let content = "Tiếng Việt\r\nsecond\n";
        assert_eq!(
            write_file(&path, content, None, false, false)
                .unwrap_err()
                .code,
            "not_found"
        );
        let modified = write_file(&path, content, None, true, false).unwrap();
        assert_eq!(fs::read(&path).unwrap(), content.as_bytes());
        assert_eq!(modified, mtime_ms(&fs::metadata(&path).unwrap()));
        assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
    }

    #[test]
    fn create_only_ignores_create_and_expected_mtime() {
        let dir = TestDir::new();
        let path = dir.path("new.txt");
        let content = "Tệp mới\r\n";
        let modified = write_file(&path, content, Some(123), false, true).unwrap();
        assert_eq!(fs::read(&path).unwrap(), content.as_bytes());
        assert_eq!(modified, mtime_ms(&fs::metadata(&path).unwrap()));
        assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
    }

    #[test]
    fn create_only_rejects_existing_file_and_dangling_symlink() {
        let dir = TestDir::new();
        let path = dir.path("existing.txt");
        fs::write(&path, "bản cũ").unwrap();
        let error = write_file(&path, "mới", Some(-1), true, true).unwrap_err();
        assert_eq!(error.code, "exists");
        assert_eq!(fs::read_to_string(&path).unwrap(), "bản cũ");

        let link = dir.path("link");
        std::os::unix::fs::symlink("missing", &link).unwrap();
        let error = write_file(&link, "mới", None, false, true).unwrap_err();
        assert_eq!(error.code, "exists");
        assert_eq!(fs::read_link(&link).unwrap(), Path::new("missing"));
        assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 2);
    }

    fn staged_file(dir: &TestDir) -> PendingFile {
        let (mut file, temp) = PendingFile::create(dir.0.join(".muop-write-test")).unwrap();
        file.write_all(b"pending").unwrap();
        file.sync_all().unwrap();
        temp
    }

    #[test]
    fn create_only_preserves_late_destination_and_cleans_up() {
        let dir = TestDir::new();
        let path = dir.0.join("late.txt");
        assert!(write_target(&path, false, None, true).unwrap().is_none());
        let temp = staged_file(&dir);
        fs::write(&path, "tiến trình khác").unwrap();

        let error = install_new(temp, &path).unwrap_err();
        assert_eq!(error.code, "exists");
        assert_eq!(fs::read_to_string(&path).unwrap(), "tiến trình khác");
        assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
    }

    #[test]
    fn final_stat_detects_edit_after_staging_and_cleans_up() {
        let dir = TestDir::new();
        let path = dir.0.join("existing.txt");
        fs::write(&path, "cũ").unwrap();
        let original = fs::metadata(&path).unwrap();
        let temp = staged_file(&dir);
        fs::write(&path, "tiến trình khác").unwrap();
        let changed = original.modified().unwrap() + std::time::Duration::from_secs(5);
        File::options()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(changed)
            .unwrap();

        let error = replace_existing(temp, &path, Some(&original)).unwrap_err();
        assert_eq!(error.code, "conflict");
        assert_eq!(error.mtime_ms, mtime_ms(&fs::metadata(&path).unwrap()));
        assert_eq!(fs::read_to_string(&path).unwrap(), "tiến trình khác");
        assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
    }

    #[test]
    fn overwrites_atomically_and_preserves_mode() {
        let dir = TestDir::new();
        let path = dir.path("existing.txt");
        fs::write(&path, "trước").unwrap();
        fs::set_permissions(&path, PermissionsExt::from_mode(0o751)).unwrap();
        let mut previous = File::open(&path).unwrap();
        let expected = mtime_ms(&previous.metadata().unwrap());

        write_file(&path, "sau", Some(expected), false, false).unwrap();

        let mut previous_content = String::new();
        previous.read_to_string(&mut previous_content).unwrap();
        assert_eq!(previous_content, "trước");
        assert_eq!(fs::read_to_string(&path).unwrap(), "sau");
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o7777,
            0o751
        );
        assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
    }

    #[test]
    fn rejects_mtime_conflict_without_mutating_or_leaving_a_temporary_file() {
        let dir = TestDir::new();
        let path = dir.path("existing.txt");
        fs::write(&path, "giữ nguyên").unwrap();
        let current = mtime_ms(&fs::metadata(&path).unwrap());

        let error = write_file(&path, "ghi đè", Some(current - 1), false, false).unwrap_err();

        assert_eq!(error.code, "conflict");
        assert_eq!(error.mtime_ms, current);
        assert_eq!(mtime_ms(&fs::metadata(&path).unwrap()), current);
        assert_eq!(fs::read_to_string(&path).unwrap(), "giữ nguyên");
        assert_eq!(fs::read_dir(&dir.0).unwrap().count(), 1);
    }

    #[test]
    fn create_makes_parents_and_rejects_existing_paths() {
        let dir = TestDir::new();
        let path = dir.path("sub/new.txt");
        create_path(&path, "file").unwrap();
        assert_eq!(fs::metadata(&path).unwrap().len(), 0);
        fs::write(&path, "giữ").unwrap();
        assert_eq!(create_path(&path, "file").unwrap_err().code, "exists");
        assert_eq!(fs::read_to_string(&path).unwrap(), "giữ");
        let path = dir.path("other/sub");
        create_path(&path, "dir").unwrap();
        assert_eq!(create_path(&path, "dir").unwrap_err().code, "exists");
    }

    #[test]
    fn rename_rejects_existing_destination_and_makes_missing_parents() {
        let dir = TestDir::new();
        let from = dir.path("source.txt");
        let to = dir.path("destination.txt");
        fs::write(&from, "nguồn").unwrap();
        fs::write(&to, "đích").unwrap();
        assert_eq!(rename_path(&from, &to).unwrap_err().code, "exists");
        assert_eq!(fs::read_to_string(&from).unwrap(), "nguồn");
        assert_eq!(fs::read_to_string(&to).unwrap(), "đích");

        let nested = dir.path("sub/renamed.txt");
        rename_path(&from, &nested).unwrap();
        assert_eq!(fs::read_to_string(&nested).unwrap(), "nguồn");
        assert_eq!(rename_path(&from, &to).unwrap_err().code, "not_found");
    }

    #[test]
    fn delete_rejects_protected_paths() {
        let home = home_dir();
        for path in ["/", "/tmp", "/tmp/../", home.to_str().unwrap()] {
            assert_eq!(delete_path(path, true).unwrap_err().code, "protected");
        }
    }

    #[test]
    fn permanent_delete_unlinks_symlink_without_removing_target() {
        let dir = TestDir::new();
        let target = dir.path("target");
        let link = dir.path("link");
        fs::create_dir(&target).unwrap();
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(!delete_path(&link, true).unwrap());
        assert!(!Path::new(&link).is_symlink());
        assert!(Path::new(&target).is_dir());
    }

    #[test]
    fn validates_absolute_and_nul_free_paths_and_normalizes_components() {
        for invalid in ["relative.txt", "/tmp/a\0b"] {
            assert_eq!(normalize_path(invalid).unwrap_err().code, "invalid_path");
        }
        assert_eq!(
            normalize_path("/tmp/sub/../note ").unwrap(),
            Path::new("/tmp/note ")
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn trash_records_original_path_and_does_not_overwrite_existing_entries() {
        let dir = TestDir::new();
        let path = dir.path("ghi chú.txt");
        let trash = dir.0.join("Trash");
        for contents in ["first", "second"] {
            fs::write(&path, contents).unwrap();
            move_to_xdg_trash(Path::new(&path), &trash).unwrap();
            assert!(!Path::new(&path).exists());
        }
        let files = trash.join("files");
        assert_eq!(
            fs::read_to_string(files.join("ghi chú.txt")).unwrap(),
            "first"
        );
        assert_eq!(fs::read_dir(files).unwrap().count(), 2);
        let info = fs::read_to_string(trash.join("info/ghi chú.txt.trashinfo")).unwrap();
        assert!(info.starts_with("[Trash Info]\nPath=/"));
        assert!(info.contains("/ghi%20ch%C3%BA.txt\nDeletionDate="));
        assert_eq!(fs::read_dir(trash.join("info")).unwrap().count(), 2);

        let missing = dir.path("missing.txt");
        assert!(move_to_xdg_trash(Path::new(&missing), &trash).is_err());
        assert_eq!(fs::read_dir(trash.join("info")).unwrap().count(), 2);
    }
}
