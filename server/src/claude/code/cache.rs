use super::*;

/// Metadata session Claude (không bước, lanes, lệnh) từ chỉ mục SQLite (Main). Đọc chỉ mục nếu file đổi.
#[allow(dead_code)]
pub(super) fn load_meta(path: &Path, _fp: (u64, u64)) -> Option<(ConversationSession, usize)> {
    meta_indexed(path)
}

/// Metadata session Claude tại đúng gốc `root` (tách chỉ mục theo gốc/tài khoản).
pub(super) fn load_meta_in_root(
    root: &Path,
    path: &Path,
    _fp: (u64, u64),
    account_id: Option<&str>,
) -> Option<(ConversationSession, usize)> {
    meta_indexed_in_root(root, path, account_id)
}

/// Session đầy đủ cho chi tiết và lanes (tối đa `TAIL_STEPS` bước cuối, Main). Dựng từ chỉ mục, không giữ trong RAM.
#[allow(dead_code)]
pub(super) fn load_full(path: &Path, _fp: (u64, u64)) -> Option<ConversationSession> {
    session_indexed(path, false, true, TAIL_STEPS).map(|(session, _)| session)
}

/// Session đầy đủ cho chi tiết và lanes tại đúng gốc `root` (tách chỉ mục theo gốc/tài khoản).
pub(super) fn load_full_in_root(
    root: &Path,
    path: &Path,
    _fp: (u64, u64),
    account_id: Option<&str>,
) -> Option<ConversationSession> {
    session_indexed_in_root(Some(root), path, false, true, TAIL_STEPS, account_id)
        .map(|(session, _)| session)
}
