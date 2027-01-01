//! Per-root durable change index. A source ordinal identifies a transcript record,
//! never a revision. Coalescing by step ID retains the last change (including a
//! tombstone) since *any* cursor. A watch freezes its result in SQLite before ACK.
use crate::{
    chat::{thread, AppState},
    infra::{paths, store},
    models::{AgentStep, ChatTurnStreamState, ConversationSession},
    scanner,
};
use axum::{extract::Query, Json};
use rusqlite::{params, Connection, OptionalExtension};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    io::{Read, Seek, SeekFrom},
    path::Path,
    sync::{Mutex, MutexGuard},
    time::Duration,
};
use uuid::Uuid;

const PAGE: usize = 100;
const TTL: i64 = 600;
const MAX_SYNCS: usize = 128;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
const GONE: &str = "Hội thoại không tồn tại hoặc đã bị ẩn.";
const STARTING: &str = "Hội thoại đang được tạo, thử lại sau ít giây.";
const EXPIRED: &str = "Phiên đồng bộ đã hết hạn. Vui lòng kết nối lại.";
const RETRY: &str = "Chưa đọc được đầy đủ chỉ mục hội thoại. Vui lòng thử lại.";

fn valid(id: &str) -> bool {
    !id.is_empty() && id.len() <= 512 && !id.contains(['/', '\\', '\0']) && !id.contains("..")
}

pub fn root_id(id: &str) -> String {
    let mut id = id.trim().to_owned();
    let mut seen = HashSet::new();
    while valid(&id) && seen.len() < 64 && seen.insert(id.clone()) {
        let parent = crate::delegation::root_for_delegated_child(&id)
            .or_else(|| {
                store::thread_member(&id)
                    .map(|m| m.thread_id)
                    .filter(|p| p != &id)
            })
            .or_else(|| scanner::agy_parent(&id));
        let Some(parent) = parent else { return id };
        id = parent;
    }
    String::new()
}

fn source_exists(id: &str) -> bool {
    // Gồm cả conversation agy, Claude, Codex và OpenCode
    scanner::agy_transcript_exists(id)
        || crate::claude::code::find_session_file_any_root(id).is_some()
        || scanner::codex_rollout::path_of(id).is_some()
        || scanner::opencode_history::session_exists(id)
}

// Serialize reads from providers through commit and socket emission for a root.
// Fixed stripes also bound the memory used by arbitrary incoming IDs.
fn lock(root: &str) -> MutexGuard<'static, ()> {
    static LOCKS: [Mutex<()>; 64] = [const { Mutex::new(()) }; 64];
    LOCKS[Sha256::digest(root)[0] as usize % LOCKS.len()]
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

/// A growing file is not always an append: providers can compact and replace
/// transcripts between scans. Check the previous boundary with bounded I/O.
pub(crate) fn index_tail(path: &Path, end: u64) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let start = end.saturating_sub(4096);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = vec![0; (end - start) as usize];
    file.read_exact(&mut bytes).ok()?;
    Some(hex::encode(Sha256::digest(bytes)))
}

pub(crate) fn can_append(path: &Path, end: u64, digest: &str) -> bool {
    digest.is_empty() || index_tail(path, end).as_deref() == Some(digest)
}

fn open() -> Result<Connection> {
    let dir = paths::app_data_dir();
    std::fs::create_dir_all(&dir)?;
    let path = dir.join("conversation-sync.db");
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(&path)?;
    }
    init(Connection::open(path)?)
}

fn init(mut db: Connection) -> Result<Connection> {
    db.busy_timeout(Duration::from_secs(8))?;
    db.execute_batch("
        PRAGMA journal_mode=WAL;
        PRAGMA foreign_keys=ON;
        PRAGMA temp_store=FILE;
        CREATE TABLE IF NOT EXISTS roots(
            root TEXT PRIMARY KEY, generation TEXT NOT NULL, rev INTEGER NOT NULL,
            metadata TEXT NOT NULL, touched INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS sources(
            root TEXT REFERENCES roots ON DELETE CASCADE, member TEXT, kind TEXT, epoch TEXT,
            first INTEGER, total INTEGER, PRIMARY KEY(root,member)
        );
        CREATE TABLE IF NOT EXISTS steps(
            root TEXT REFERENCES roots ON DELETE CASCADE, id TEXT, member TEXT,
            seq INTEGER, stamp TEXT, rev INTEGER NOT NULL, body TEXT, PRIMARY KEY(root,id)
        );
        CREATE INDEX IF NOT EXISTS by_revision ON steps(root,rev);
        CREATE INDEX IF NOT EXISTS by_date ON steps(root,stamp,id) WHERE body IS NOT NULL;
        CREATE INDEX IF NOT EXISTS by_source ON steps(root,member,seq);
        CREATE INDEX IF NOT EXISTS by_record ON steps(root,member,stamp,seq) WHERE body IS NOT NULL;
        CREATE TABLE IF NOT EXISTS message_links(
            root TEXT REFERENCES roots ON DELETE CASCADE, step TEXT, client TEXT,
            PRIMARY KEY(root,step), UNIQUE(root,client)
        );
        CREATE TABLE IF NOT EXISTS tool_calls(
            root TEXT REFERENCES roots ON DELETE CASCADE, member TEXT, call TEXT, seq INTEGER, brief TEXT,
            PRIMARY KEY(root,member,call)
        );
        CREATE TABLE IF NOT EXISTS watches(
            token TEXT PRIMARY KEY, root TEXT REFERENCES roots ON DELETE CASCADE,
            mode TEXT, cursor TEXT, metadata TEXT, stream TEXT, expires INTEGER
        );
        CREATE TABLE IF NOT EXISTS items(
            token TEXT REFERENCES watches ON DELETE CASCADE, pos INTEGER,
            id TEXT, body TEXT, PRIMARY KEY(token,pos)
        );
        CREATE TEMP TABLE incoming(
            id TEXT PRIMARY KEY, member TEXT, seq INTEGER, stamp TEXT, body TEXT
        );
        CREATE TEMP TABLE scanned(
            member TEXT PRIMARY KEY, kind TEXT, epoch TEXT, first INTEGER, total INTEGER, start INTEGER
        );")?;
    let ver: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if ver < 1 {
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        // Kết nối khác có thể đã nâng phiên bản trong lúc chờ khóa ghi.
        let ver: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if ver < 1 {
            tx.execute("UPDATE sources SET epoch = '__rescan_v1__'", [])?;
            tx.execute_batch("PRAGMA user_version = 1;")?;
        }
        tx.commit()?;
    }
    Ok(db)
}

#[derive(Deserialize)]
struct Index {
    #[serde(default)]
    account_id: String,
    #[serde(default)]
    sync_epoch: String,
    #[serde(alias = "total_step_count")]
    steps_count: usize,
    #[serde(default)]
    tool_results: Vec<(String, String)>,
}
fn index(member: &str, kind: &str) -> Result<Index> {
    // Chỉ mục agy, Claude và Codex của tài khoản sandbox được khóa `<account>::<id>` (Main giữ nguyên id)
    let key = match kind {
        "agy" => scanner::agy_index_key(member),
        "claude" => crate::claude::code::resolve_root_of(member)
            .ok_or(RETRY)?
            .0
            .index_key(member),
        "codex" => scanner::codex_rollout::index_key(member),
        "opencode" => member.to_string(),
        _ => member.to_string(),
    };
    let raw = store::transcript_state_get(kind, &key).ok_or(RETRY)?;
    Ok(serde_json::from_str(&raw)?)
}

fn range(member: &str, kind: &str, start: usize, end: usize) -> Result<Vec<AgentStep>> {
    let count = end - start;
    let steps = match kind {
        "agy" => scanner::agy_sync_range(member, start, end),
        "claude" => {
            crate::claude::code::get_steps_page_any_root(member, Some(end), count).map(|p| p.steps)
        }
        "codex" => scanner::codex_rollout::get_steps_page_any_root(member, Some(end), count)
            .map(|p| p.steps),
        "opencode" => {
            scanner::opencode_history::get_steps_page(member, Some(end), count).map(|p| p.steps)
        }
        _ => None,
    }
    .ok_or(RETRY)?;
    if steps.len() != count
        || (kind != "agy"
            && steps
                .iter()
                .enumerate()
                .any(|(i, s)| s.step_index != start + i))
    {
        return Err(RETRY.into());
    }
    Ok(steps)
}

fn stage(db: &Connection, root: &str, member: &str, seq: usize, step: AgentStep) -> Result<()> {
    let mut parts = vec![step];
    scanner::strip_pm_context_in_steps(&mut parts);
    for part in parts {
        let suffix = if part.step_type == "PM_EVENT" {
            ":pm"
        } else {
            ""
        };
        let stamp =
            thread::step_time(&part.created_at).to_rfc3339_opts(chrono::SecondsFormat::Nanos, true);
        // Keep the ID of a surviving record when deletion or compaction
        // moves it. Equal timestamps are disambiguated in file order. The
        // suffix distinguishes a PM envelope split into two display rows.
        let id=db.prepare_cached("SELECT s.id FROM steps s
            WHERE s.root=?1 AND s.member=?2 AND s.stamp=?3 AND s.body IS NOT NULL
              AND (s.seq=?5 OR EXISTS(
                  SELECT 1 FROM scanned m JOIN sources o ON o.member=m.member AND o.root=?1
                  WHERE m.member=?2 AND (m.epoch<>o.epoch OR m.total<o.total)))
              AND (substr(s.id,-3)=':pm')=?4 AND NOT EXISTS(SELECT 1 FROM incoming i WHERE i.id=s.id)
            ORDER BY (s.seq=?5) DESC, s.seq LIMIT 1")?
            .query_row(params![root,member,stamp,!suffix.is_empty(),seq],|r|r.get::<_,String>(0)).optional()?
            .unwrap_or_else(||format!("{member}:{seq:020}:{stamp}{suffix}"));
        let mut body = serde_json::to_value(&part)?;
        body["stepId"] = json!(id);
        body["memberId"] = json!(member);
        db.prepare_cached("INSERT OR REPLACE INTO incoming VALUES(?,?,?,?,?)")?
            .execute(params![id, member, seq, stamp, body.to_string()])?;
    }
    Ok(())
}

fn stage_range(
    db: &Connection,
    root: &str,
    member: &str,
    kind: &str,
    start: usize,
    end: usize,
) -> Result<()> {
    for lo in (start..end).step_by(PAGE) {
        let hi = (lo + PAGE).min(end);
        for (i, step) in range(member, kind, lo, hi)?.into_iter().enumerate() {
            stage(db, root, member, lo + i, step)?;
        }
    }
    Ok(())
}

fn scan(db: &Connection, root: &str, member: &str, kind: &str, new_root: bool) -> Result<String> {
    let idx = index(member, kind)?;
    let total = idx.steps_count;
    let prior = db
        .query_row(
            "SELECT epoch,first,total FROM sources WHERE root=? AND member=?",
            params![root, member],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, usize>(1)?,
                    r.get::<_, usize>(2)?,
                ))
            },
        )
        .optional()?;
    // First open only reads a tail. A newly attached member, however, can
    // already have produced hundreds of records since the root's last cursor.
    let tail = total.saturating_sub(PAGE);
    let (first, start) = match prior {
        Some((epoch, first, n)) if epoch == idx.sync_epoch && total >= n => {
            (first, first.max(n.saturating_sub(PAGE)))
        }
        Some((_, first, _)) => (first.min(tail), first.min(tail)),
        None if new_root => (tail, tail),
        None => (0, 0),
    };
    db.execute(
        "INSERT INTO scanned VALUES(?,?,?,?,?,?)",
        params![member, kind, idx.sync_epoch, first, total, start],
    )?;
    stage_range(db, root, member, kind, start, total)?;
    // A late tool result can patch a call even before the overlap. Revisit
    // only the indexed calls whose brief changed, not the intervening history.
    if start > first && !idx.tool_results.is_empty() {
        let mut stmt=db.prepare("SELECT seq FROM tool_calls WHERE root=? AND member=? AND call=? AND seq<? AND brief<>?")?;
        let mut changed = HashSet::new();
        for (key, brief) in idx.tool_results {
            if let Some(seq) = stmt
                .query_row(params![root, member, key, start, brief], |r| {
                    r.get::<_, usize>(0)
                })
                .optional()?
            {
                changed.insert(seq);
            }
        }
        for seq in changed {
            if seq >= first {
                stage_range(db, root, member, kind, seq, seq + 1)?;
            }
        }
    }
    Ok(idx.account_id)
}

/// Use the send ledger for the exact source member. Never assign an ID
/// twice, or infer one from a stream. Leave ambiguous and unrecorded sends
/// unlinked. Once attached, an ID survives edits and ledger expiry.
fn link_messages(
    db: &Connection,
    root: &str,
    member: &str,
    links: &[store::ClientMessageRecord],
) -> Result<()> {
    let mut users = db.prepare(
        "SELECT i.id,i.stamp,json_extract(i.body,'$.content'),l.client
        FROM incoming i LEFT JOIN message_links l ON l.root=?1 AND l.step=i.id
        WHERE i.member=?2 AND json_extract(i.body,'$.type')='USER_INPUT'
        AND json_extract(i.body,'$.clientMessageId') IS NULL ORDER BY i.seq",
    )?;
    let mut updates = HashMap::<String, Option<String>>::new();
    let mut rows = users.query(params![root, member])?;
    while let Some(row) = rows.next()? {
        let step: String = row.get(0)?;
        if let Some(client) = row.get::<_, Option<String>>(3)? {
            updates.insert(client, Some(step));
            continue;
        }
        if links.is_empty() {
            continue;
        }
        let text: String = row.get(2)?;
        let digest = hex::encode(Sha256::digest(text.trim().as_bytes()));
        let at = thread::step_time(&row.get::<_, String>(1)?);
        let mut matches = links.iter().filter(|r| {
            if r.prompt_digest != digest
                || r.conversation_id != member
                || !matches!(
                    r.effective_status(store::process_boot_id()),
                    store::CLIENT_MSG_PENDING | store::CLIENT_MSG_ACCEPTED
                )
            {
                return false;
            }
            // agy rounds creation times to the second.
            let delay = at - thread::step_time(&r.created_at);
            (-1000..=15000).contains(&delay.num_milliseconds())
        });
        if let Some(link) = matches.next().filter(|_| matches.next().is_none()) {
            let used = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM message_links WHERE root=? AND client=?)",
                params![root, link.client_id],
                |r| r.get::<_, bool>(0),
            )?;
            if !used {
                updates
                    .entry(link.client_id.clone())
                    .and_modify(|v| *v = None)
                    .or_insert(Some(step));
            }
        }
    }
    drop(rows);
    for (client, step) in updates {
        if let Some(id) = step {
            db.execute(
                "UPDATE incoming SET body=json_set(body,'$.clientMessageId',?) WHERE id=?",
                params![client, id],
            )?;
        }
    }
    Ok(())
}

fn save_links(db: &Connection, root: &str) -> Result<()> {
    db.execute(
        "INSERT OR IGNORE INTO message_links
        SELECT ?,id,json_extract(body,'$.clientMessageId') FROM incoming
        WHERE json_extract(body,'$.clientMessageId')<>''",
        [root],
    )?;
    Ok(())
}

fn stage_session(db: &Connection, session: &ConversationSession) -> Result<String> {
    let root = &session.id;
    let new_root = !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM roots WHERE root=?)",
        [root],
        |r| r.get::<_, bool>(0),
    )?;
    let mut members = vec![(root, &session.source)];
    // session_view may omit a member on a transient read error. Do not turn
    // this into a deletion of every cached step of that provider.
    if store::thread_members(root).iter().any(|m| {
        m.conversation_id != *root
            && !session
                .merged_members
                .iter()
                .any(|s| s.id == m.conversation_id)
    }) {
        return Err(RETRY.into());
    }
    for m in &session.merged_members {
        if m.id != *root {
            members.push((&m.id, &m.source));
        }
    }
    let mut root_account = String::new();
    for (id, source) in members {
        let kind = match source.as_str() {
            "claude-cli" => "claude",
            "codex" | "codex-cli" => "codex",
            "opencode" => "opencode",
            "agy" => "agy",
            _ => return Err(RETRY.into()),
        };
        let account = scan(db, root, id, kind, new_root)?;
        if id == root && kind != "agy" {
            root_account = account;
        }
        link_messages(db, root, id, &store::client_message_links(id))?;
    }
    Ok(root_account)
}

struct Head {
    generation: String,
    rev: i64,
}

impl Head {
    fn cursor(&self, rev: i64) -> String {
        format!("{}:{rev}", self.generation)
    }
    fn parse(&self, cursor: &str) -> Option<i64> {
        let (generation, n) = cursor.split_once(':')?;
        let rev = n.parse().ok()?;
        (generation == self.generation && (1..=self.rev).contains(&rev)).then_some(rev)
    }
}

fn current(db: &Connection, root: &str) -> Result<Head> {
    Ok(db.query_row(
        "SELECT generation,rev FROM roots WHERE root=?",
        [root],
        |r| {
            Ok(Head {
                generation: r.get(0)?,
                rev: r.get(1)?,
            })
        },
    )?)
}

// Only index tool IDs from changed rows. Avoid parsing all previous JSON on reconnect.
fn index_calls(db: &Connection, root: &str) -> Result<()> {
    db.execute(
        "INSERT OR REPLACE INTO tool_calls SELECT ?1,s.member,json_extract(t.value,'$.toolUseId'),
        s.seq,coalesce(json_extract(t.value,'$.resultBrief'),'') FROM incoming s,
        json_each(s.body,'$.toolCalls') t WHERE json_extract(t.value,'$.toolUseId')<>''",
        [root],
    )?;
    Ok(())
}

// incoming and scanned are private to this connection. Only hold the writer
// lock for the diff and its watermark. No file I/O or emission inside commit.
fn commit(db: &mut Connection, root: &str, metadata: &str) -> Result<(Head, i64)> {
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let now = chrono::Utc::now().timestamp();
    tx.execute("DELETE FROM watches WHERE expires<=?", [now])?;
    tx.execute(
        "DELETE FROM roots WHERE touched<? AND root<>?",
        params![now - 30 * 86400, root],
    )?;
    tx.execute(
        "INSERT OR IGNORE INTO roots VALUES(?,?,0,'',?)",
        params![root, Uuid::new_v4().to_string(), now],
    )?;
    let mut head = current(&tx, root)?;
    let before = head.rev;
    // A missing row is a deletion only inside a range we actually scanned,
    // or when its entire member has left the root.
    tx.execute(
        "INSERT INTO incoming
        SELECT s.id,s.member,s.seq,s.stamp,NULL FROM scanned m CROSS JOIN steps s
        WHERE s.root=?1 AND s.member=m.member AND s.seq>=m.start AND s.body IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM incoming i WHERE i.id=s.id)
        UNION ALL
        SELECT s.id,s.member,s.seq,s.stamp,NULL FROM sources old CROSS JOIN steps s
        WHERE old.root=?1 AND old.member NOT IN (SELECT member FROM scanned)
          AND s.root=?1 AND s.member=old.member AND s.body IS NOT NULL",
        [root],
    )?;
    tx.execute(
        "DELETE FROM tool_calls WHERE root=?1 AND member IN
        (SELECT o.member FROM sources o LEFT JOIN scanned m ON o.member=m.member
         WHERE o.root=?1 AND (m.member IS NULL OR m.epoch<>o.epoch OR m.total<o.total))",
        [root],
    )?;
    index_calls(&tx, root)?;
    save_links(&tx, root)?;
    tx.execute("DELETE FROM incoming WHERE EXISTS(
        SELECT 1 FROM steps s WHERE s.root=? AND s.id=incoming.id AND s.seq=incoming.seq AND s.body IS incoming.body)",[root])?;
    let writes = tx.execute(
        "INSERT OR REPLACE INTO steps
        SELECT ?1,id,member,seq,stamp,?2+row_number() OVER (ORDER BY stamp,id),body FROM incoming",
        params![root, before],
    )?;
    tx.execute("DELETE FROM sources WHERE root=?", [root])?;
    tx.execute(
        "INSERT INTO sources SELECT ?,member,kind,epoch,first,total FROM scanned",
        [root],
    )?;
    let meta_changed: bool = tx.query_row(
        "SELECT metadata<>? FROM roots WHERE root=?",
        params![metadata, root],
        |r| r.get(0),
    )?;
    head.rev += if writes == 0 && meta_changed {
        1
    } else {
        writes as i64
    };
    tx.execute(
        "UPDATE roots SET rev=?,metadata=?,touched=? WHERE root=?",
        params![head.rev, metadata, now, root],
    )?;
    tx.commit()?;
    Ok((head, before))
}

fn freeze(
    db: &mut Connection,
    root: &str,
    cursor: Option<&str>,
    view: &str,
    stream: &Value,
) -> Result<Value> {
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let h = current(&tx, root)?;
    let cursor = cursor.filter(|s| !s.is_empty());
    let from = cursor.and_then(|c| h.parse(c));
    let mode = if from.is_some() { "delta" } else { "latest" };
    let through = h.cursor(h.rev);
    let token = Uuid::new_v4().to_string();
    let now = chrono::Utc::now().timestamp();
    tx.execute(
        "DELETE FROM watches WHERE expires<=? OR token IN
        (SELECT token FROM watches ORDER BY expires DESC,rowid DESC LIMIT -1 OFFSET ?)",
        params![now, MAX_SYNCS - 1],
    )?;
    tx.execute(
        "INSERT INTO watches SELECT ?,root,?,?,metadata,?,? FROM roots WHERE root=?",
        params![token, mode, through, stream.to_string(), now + TTL, root],
    )?;
    if let Some(rev) = from {
        tx.execute(
            "INSERT INTO items SELECT ?,row_number() OVER (ORDER BY stamp,id),id,body
            FROM steps WHERE root=? AND rev>?",
            params![token, root, rev],
        )?;
    } else {
        tx.execute("INSERT INTO items SELECT ?,row_number() OVER (ORDER BY stamp,id),id,body FROM
            (SELECT id,body,stamp FROM steps WHERE root=? AND body IS NOT NULL ORDER BY stamp DESC,id DESC LIMIT ?)",
            params![token,root,PAGE])?;
    }
    tx.commit()?;
    let mut ack = json!({"ok":true,"rootId":root,"viewId":view,"mode":mode,"throughCursor":through,"syncId":token});
    if cursor.is_some() && from.is_none() {
        ack["resetRequired"] = json!(true);
        ack["reason"] = json!("Mốc đồng bộ không còn hợp lệ. Đã lấy trang mới nhất.");
    }
    Ok(ack)
}

fn read_items(rows: &mut rusqlite::Rows<'_>) -> Result<(Vec<Value>, Vec<String>)> {
    let mut upserts = Vec::new();
    let mut removed = Vec::new();
    while let Some(row) = rows.next()? {
        match row.get::<_, Option<String>>(1)? {
            Some(body) => upserts.push(serde_json::from_str(&body)?),
            None => removed.push(row.get(0)?),
        }
    }
    Ok((upserts, removed))
}

fn page(
    db: &Connection,
    token: &str,
    offset: i64,
    authorize: impl FnOnce(&str, &str) -> bool,
) -> Result<Value> {
    if offset < 0 || offset % PAGE as i64 != 0 {
        return Err("Mã trang không hợp lệ.".into());
    }
    let tx = db.unchecked_transaction()?;
    let (root,mode,cursor,project)=tx.query_row(
        "SELECT root,mode,cursor,json_extract(metadata,'$.projectName') FROM watches WHERE token=? AND expires>?",
        params![token,chrono::Utc::now().timestamp()],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,String>(3)?))
    ).optional()?.ok_or(EXPIRED)?;
    if !authorize(&root, &project) {
        return Err(GONE.into());
    }
    let mut q =
        tx.prepare("SELECT id,body FROM items WHERE token=? AND pos>? ORDER BY pos LIMIT ?")?;
    let (upserts, removed) = read_items(&mut q.query(params![token, offset, PAGE])?)?;
    let count = upserts.len() + removed.len();
    if count == 0 && offset != 0 {
        return Err("Mã trang không hợp lệ.".into());
    }
    let next = offset + count as i64;
    let more: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM items WHERE token=? AND pos>?)",
        params![token, next],
        |r| r.get(0),
    )?;
    let mut response = json!({"ok":true,"rootId":root,"mode":mode,"throughCursor":cursor,
        "upserts":upserts,"removedStepIds":removed,"hasMore":more});
    if more {
        response["nextPageToken"] = json!(next.to_string());
    } else {
        let (meta, stream) = tx.query_row(
            "SELECT metadata,stream FROM watches WHERE token=?",
            [token],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )?;
        response["session"] = serde_json::from_str(&meta)?;
        response["stream"] = serde_json::from_str(&stream)?;
    }
    Ok(response)
}

fn emit(
    state: &AppState,
    db: &Connection,
    root: &str,
    h: &Head,
    mut after: i64,
    metadata: &Value,
) -> Result<()> {
    while after < h.rev {
        let Some(ns) = state.io.of("/") else {
            break;
        };
        let end = (after + PAGE as i64).min(h.rev);
        let mut q =
            db.prepare("SELECT id,body FROM steps WHERE root=? AND rev>? AND rev<=? ORDER BY rev")?;
        let (upserts, removed) = read_items(&mut q.query(params![root, after, end])?)?;
        let mut event = json!({"rootId":root,"fromCursor":h.cursor(after),"toCursor":h.cursor(end),
            "upserts":upserts,"removedStepIds":removed});
        if end == h.rev {
            event["session"] = metadata.clone();
        }
        if let Err(e) = ns
            .to(format!("conversation:{root}"))
            .emit("conversation:update", &event)
        {
            tracing::warn!("conversation:update {root}: {e:?}");
        }
        after = end;
    }
    Ok(())
}

fn visible(root: &str, project: &str) -> bool {
    valid(root)
        && !store::hidden_conversation_ids().contains(root)
        && !store::hidden_project_names().contains(project)
        && root_id(root) == root
}

fn streams(state: &AppState) -> HashMap<String, ChatTurnStreamState> {
    state
        .active_streams
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
}

fn refresh(
    state: &AppState,
    db: &mut Connection,
    root: &str,
    supplied: Option<&ConversationSession>,
) -> Result<Head> {
    if !valid(root) || store::hidden_conversation_ids().contains(root) {
        return Err(GONE.into());
    }
    let loaded;
    let session = match supplied.filter(|s| s.id == root) {
        Some(s) => s,
        None => {
            loaded = thread::session_view(root, &streams(state)).ok_or(GONE)?;
            &loaded
        }
    };
    if session.id != root || !visible(root, &session.project_name) {
        return Err(GONE.into());
    }
    let cli_account = stage_session(db, session)?;
    let mut metadata = serde_json::to_value(session)?;
    if let Some(obj) = metadata.as_object_mut() {
        obj.remove("steps");
    }
    scanner::insert_cli_account_id_json(&mut metadata, &cli_account);
    let (h, previous) = commit(db, root, &metadata.to_string())?;
    if previous > 0 {
        emit(state, db, root, &h, previous, &metadata)?;
    }
    Ok(h)
}

fn response(result: Result<Value>) -> Value {
    result.unwrap_or_else(|e| {
        tracing::warn!("conversation sync: {e}");
        let text = e.to_string();
        let error = match text.as_str() {
            GONE | EXPIRED | "Mã trang không hợp lệ." => text.as_str(),
            _ => RETRY,
        };
        let code = match error {
            GONE => "not_found",
            EXPIRED => "sync_expired",
            "Mã trang không hợp lệ." => "invalid_page",
            _ => "sync_failed",
        };
        json!({"ok":false,"error":error,"errorCode":code})
    })
}

/// Mã lỗi `pending`: hội thoại vừa được tạo, lượt đang chạy nhưng transcript chưa ghi xuống đĩa.
/// Khác `not_found` (đã mất): client thử lại watch thay vì đóng hội thoại.
pub(crate) fn watch_failure(error: &str, running: bool) -> Option<(&'static str, &'static str)> {
    (error == GONE && running).then_some((STARTING, "pending"))
}

pub fn watch(state: &AppState, root: &str, cursor: Option<&str>, view_id: &str) -> Value {
    let _guard = lock(root);
    let result = (|| {
        let mut db = open()?;
        refresh(state, &mut db, root, None)?;
        let stream = thread::root_streams(&streams(state)).remove(root);
        freeze(
            &mut db,
            root,
            cursor,
            view_id,
            &serde_json::to_value(stream)?,
        )
    })();
    let mut ack = match result {
        Err(e) => {
            let running = valid(root)
                && !store::hidden_conversation_ids().contains(root)
                && streams(state).get(root).is_some_and(|s| s.is_running);
            match watch_failure(&e.to_string(), running) {
                Some((error, code)) => json!({"ok":false,"error":error,"errorCode":code}),
                None => response(Err(e)),
            }
        }
        ok => response(ok),
    };
    ack["viewId"] = json!(view_id);
    ack["rootId"] = json!(root);
    ack
}

pub fn head(_state: &AppState, root: &str) -> Value {
    let _guard = lock(root);
    response((|| {
        let db = open()?;
        let project: String = db
            .query_row(
                "SELECT json_extract(metadata,'$.projectName') FROM roots WHERE root=?",
                [root],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(GONE)?;
        if !visible(root, &project) || !source_exists(root) {
            return Err(GONE.into());
        }
        let h = current(&db, root)?;
        Ok(json!({"ok":true,"rootId":root,"throughCursor":h.cursor(h.rev)}))
    })())
}

pub fn publish(state: &AppState, session: &ConversationSession) {
    let root = root_id(&session.id);
    let _guard = lock(&root);
    if let Err(e) = open().and_then(|mut db| refresh(state, &mut db, &root, Some(session))) {
        tracing::warn!("conversation:publish {root}: {e}");
    }
}

pub async fn handle_sync(Query(params): Query<HashMap<String, String>>) -> Json<Value> {
    let task = tokio::task::spawn_blocking(move || {
        let token = params.get("syncId").ok_or(EXPIRED)?;
        let offset = params
            .get("pageToken")
            .filter(|s| !s.is_empty())
            .map_or(Ok(0), |s| s.parse::<i64>())
            .map_err(|_| "Mã trang không hợp lệ.")?;
        page(&open()?, token, offset, |root, project| {
            visible(root, project) && source_exists(root)
        })
    });
    Json(response(task.await.unwrap_or_else(|e| Err(e.into()))))
}

/// Previous pages use the same IDs as watch and live updates. Extend the
/// indexed window backwards only when the reader reaches its start. These
/// records predate the first cursor and must not appear as new delta rows.
pub(crate) fn history(
    root: &str,
    before_id: Option<&str>,
    before_at: Option<&str>,
    before_step: Option<usize>,
    limit: usize,
) -> Result<Option<Value>> {
    let _guard = lock(root);
    let mut db = open()?;
    let Some((project, source, account)) = db
        .query_row(
            "SELECT json_extract(metadata,'$.projectName'),json_extract(metadata,'$.source'),
                    json_extract(metadata,'$.cliAccountId') FROM roots WHERE root=?",
            [root],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, Option<String>>(2)?,
                ))
            },
        )
        .optional()?
    else {
        return Ok(None);
    };
    if !visible(root, &project) || !source_exists(root) {
        return Err(GONE.into());
    }
    // Liên kết có thể đã đổi từ lần watch trước. Không trả bước đã lưu
    // của tài khoản cũ cho id trùng nhau, để caller đọc lại từ scanner.
    if matches!(source.as_deref(), Some("claude-cli" | "codex"))
        && account.unwrap_or_default() != scanner::cli_session_account_id(root)
    {
        return Ok(None);
    }
    let bound = if let Some(id) = before_id {
        let stamp = db.query_row(
            "SELECT stamp FROM steps WHERE root=? AND id=?",
            params![root, id],
            |r| r.get::<_, String>(0),
        )?;
        (stamp, id.to_string())
    } else if let Some(time) = before_at {
        // Dart timestamps have microsecond precision.
        let stamp = thread::step_time(time).to_rfc3339_opts(chrono::SecondsFormat::Micros, true);
        let prefix = stamp.trim_end_matches('Z');
        db.query_row(
            "SELECT stamp,id FROM steps WHERE root=? AND stamp>=? AND stamp<?
                    AND body IS NOT NULL AND (? IS NULL OR json_extract(body,'$.stepIndex')=?)
                    ORDER BY stamp,id LIMIT 1",
            params![root, prefix, format!("{prefix}Z"), before_step, before_step],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .unwrap_or_else(|| (prefix.to_owned(), String::new()))
    } else if let Some(step) = before_step {
        let Some(bound) = db
            .query_row(
                "SELECT stamp,id FROM steps WHERE root=? AND body IS NOT NULL
            AND json_extract(body,'$.stepIndex')=? ORDER BY stamp,id LIMIT 1",
                params![root, step],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
        else {
            return Ok(None);
        };
        bound
    } else {
        // Legacy callers requesting just the last page expect a fresh scan.
        return Ok(None);
    };
    let sources = db
        .prepare("SELECT member,kind,first,total,epoch FROM sources WHERE root=?")?
        .query_map([root], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, usize>(2)?,
                r.get::<_, usize>(3)?,
                r.get::<_, String>(4)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut total = 0;
    for (member, kind, mut first, n, epoch) in sources {
        total += n;
        while first > 0 {
            let enough: bool = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM steps WHERE root=? AND member=? AND body IS NOT NULL
                AND (stamp,id)<(?,?) LIMIT 1 OFFSET ?)",
                params![root, member, bound.0, bound.1, limit],
                |r| r.get(0),
            )?;
            if enough {
                break;
            }
            let start = first.saturating_sub(limit + 1);
            db.execute("DELETE FROM incoming", [])?;
            stage_range(&db, root, &member, &kind, start, first)?;
            link_messages(&db, root, &member, &store::client_message_links(&member))?;
            if index(&member, &kind)?.sync_epoch != epoch {
                return Err(RETRY.into());
            }
            let tx = db.transaction()?;
            index_calls(&tx, root)?;
            save_links(&tx, root)?;
            tx.execute(
                "INSERT OR IGNORE INTO steps SELECT ?,id,member,seq,stamp,0,body FROM incoming",
                [root],
            )?;
            tx.execute(
                "UPDATE sources SET first=? WHERE root=? AND member=?",
                params![start, root, member],
            )?;
            tx.commit()?;
            first = start;
        }
    }
    let mut q = db.prepare(
        "SELECT id,body FROM steps WHERE root=? AND body IS NOT NULL AND (stamp,id)<(?,?)
        ORDER BY stamp DESC,id DESC LIMIT ?",
    )?;
    let (mut steps, _) = read_items(&mut q.query(params![root, bound.0, bound.1, limit + 1])?)?;
    let more = steps.len() > limit;
    steps.truncate(limit);
    steps.reverse();
    let earliest = steps
        .first()
        .and_then(|s| s["stepIndex"].as_u64())
        .unwrap_or(0);
    Ok(Some(
        json!({"sessionId":root,"steps":steps,"hasMore":more,"totalSteps":total,"earliestStepIndex":earliest}),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    const META: &str = r#"{"projectName":"p","id":"r"}"#;

    #[test]
    fn watch_reports_pending_only_for_running_missing_conversation() {
        // Chat mới: lượt đang chạy, transcript chưa có → pending (client thử lại, không đóng).
        assert_eq!(watch_failure(GONE, true), Some((STARTING, "pending")));
        // Đã xóa / không có lượt chạy → not_found như cũ.
        assert_eq!(watch_failure(GONE, false), None);
        // Lỗi khác không bao giờ được đổi thành pending.
        assert_eq!(watch_failure(RETRY, true), None);
    }

    fn fixture(db: &Connection, member: &str, n: usize, change: Option<usize>) {
        db.execute(
            "INSERT INTO scanned VALUES(?,'agy','v1',0,?,0)",
            params![member, n],
        )
        .unwrap();
        fixture_rows(db, member, n, change);
    }
    fn fixture_rows(db: &Connection, member: &str, n: usize, change: Option<usize>) {
        for seq in 0..n {
            stage(
                db,
                "r",
                member,
                seq,
                AgentStep {
                    step_index: [9, 9, 2][seq % 3],
                    created_at: "2026-12-23T15:45:00Z".to_string(),
                    content: if change == Some(seq) {
                        "edit".into()
                    } else {
                        "orig".into()
                    },
                    ..Default::default()
                },
            )
            .unwrap();
        }
    }
    fn write(db: &mut Connection, n: usize, change: Option<usize>) -> String {
        db.execute_batch("DELETE FROM incoming; DELETE FROM scanned;")
            .unwrap();
        fixture(db, "r", n, change);
        let (h, _) = commit(db, "r", META).unwrap();
        h.cursor(h.rev)
    }
    fn get(db: &Connection, ack: &Value, offset: i64) -> Value {
        page(db, ack["syncId"].as_str().unwrap(), offset, |_, _| true).unwrap()
    }

    #[test]
    fn agy_index_gap_history_and_rewrite() {
        // store owns a process-wide SQLite connection. A subprocess keeps
        // HOME, provider catalogs and fixtures isolated from the real daemon.
        use std::io::Write;
        if std::env::var_os("MUOP_SYNC_FIXTURE").is_none() {
            let home = std::env::temp_dir().join(format!("sync-{}", Uuid::new_v4()));
            std::fs::create_dir_all(&home).unwrap();
            let result = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "conversation_sync::tests::agy_index_gap_history_and_rewrite",
                ])
                .env("HOME", &home)
                .env("CODEX_HOME", home.join(".codex"))
                .env("MUOP_SYNC_FIXTURE", &home)
                .status()
                .unwrap();
            std::fs::remove_dir_all(home).unwrap();
            assert!(result.success());
            return;
        }
        assert_eq!(
            std::env::var_os("MUOP_SYNC_FIXTURE"),
            std::env::var_os("HOME")
        );
        let codex = "01a29d4c-34dd-7771-be86-4163df6ed0e6";
        let sessions = scanner::codex_rollout::sessions_dir();
        std::fs::create_dir_all(&sessions).unwrap();
        let roll = sessions.join(format!("rollout-test-{codex}.jsonl"));
        let ts = "2026-12-23T14:00:00Z";
        let event = json!({"timestamp":ts,"type":"event_msg","payload":{"type":"user_message","message":"Codex"}});
        std::fs::write(&roll, format!("{event}\n")).unwrap();
        let claude = crate::claude::code::projects_dir().join("sample");
        std::fs::create_dir_all(&claude).unwrap();
        let msg =
            json!({"timestamp":ts,"type":"user","message":{"role":"user","content":"Claude"}});
        std::fs::write(claude.join("c.jsonl"), format!("{msg}\n")).unwrap();
        let file = scanner::brain_root().join("r/.system_generated/logs/transcript.jsonl");
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let record = |i: usize| {
            format!(
                "{}\n",
                json!({"type":"GENERIC","step_index":([9,9,2][i%3]),
            "created_at":chrono::DateTime::from_timestamp(1750000000+i as i64,0).unwrap().to_rfc3339(),
            "content":format!("line-{i:04}")})
            )
        };
        let sync = || {
            let _ = scanner::get_session_steps_page("r", None, 1).unwrap();
            let mut db = open().unwrap();
            let fresh = current(&db, "r").is_err();
            scan(&db, "r", "r", "agy", fresh).unwrap();
            let (h, _) = commit(&mut db, "r", META).unwrap();
            h.cursor(h.rev)
        };
        std::fs::write(&file, (0..130).map(record).collect::<String>()).unwrap();
        let first = sync();
        let mut db = open().unwrap();
        let ack = freeze(&mut db, "r", None, "v", &Value::Null).unwrap();
        let latest = get(&db, &ack, 0);
        let first_id = latest["upserts"][0]["stepId"].as_str().unwrap();
        assert_eq!(latest["upserts"][0]["content"], "line-0030");
        let history = history("r", Some(first_id), None, None, 50)
            .unwrap()
            .unwrap();
        assert_eq!(history["steps"].as_array().unwrap().len(), 30);
        assert_eq!(history["steps"][29]["content"], "line-0029");
        assert_eq!(first, sync());
        let mut out = std::fs::OpenOptions::new()
            .append(true)
            .open(&file)
            .unwrap();
        out.write_all((130..660).map(record).collect::<String>().as_bytes())
            .unwrap();
        drop(out);
        let second = sync();
        let gap = freeze(&mut db, "r", Some(&first), "v", &Value::Null).unwrap();
        assert_eq!(get(&db, &gap, 500)["upserts"].as_array().unwrap().len(), 30);
        let raw = std::fs::read_to_string(&file)
            .unwrap()
            .replace("line-0012", "edit-0012");
        std::fs::write(&file, raw).unwrap();
        sync();
        let edit = freeze(&mut db, "r", Some(&second), "v", &Value::Null).unwrap();
        let delta = get(&db, &edit, 0);
        assert_eq!(delta["upserts"].as_array().unwrap().len(), 1);
        assert_eq!(
            delta["upserts"][0]["stepId"],
            history["steps"][12]["stepId"]
        );
        assert_eq!(delta["upserts"][0]["content"], "edit-0012");

        for (id, kind) in [("c", "claude-cli"), (codex, "codex")] {
            assert!(store::thread_upsert_member(&store::ThreadMemberRow {
                conversation_id: id.into(),
                thread_id: "c".into(),
                provider: kind.into(),
                is_active: id == codex,
                created_at: ts.into()
            }));
        }
        assert_eq!(root_id(codex), "c");
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        state.active_streams.lock().unwrap().insert(
            codex.into(),
            ChatTurnStreamState {
                conversation_id: codex.into(),
                is_running: true,
                started_at: ts.into(),
                ..Default::default()
            },
        );
        let ack = watch(&state, "c", None, "view");
        assert_eq!(ack["ok"], true, "{ack}");
        assert_eq!(ack["throughCursor"], head(&state, "c")["throughCursor"]);
        let full = get(&db, &ack, 0);
        assert_eq!(full["upserts"].as_array().unwrap().len(), 2);
        assert!(full["session"].get("steps").is_none());
        assert_eq!(full["stream"]["conversationId"], "c");
        assert_eq!(full["stream"]["isRunning"], true);
        let mut rollout = std::fs::OpenOptions::new().append(true).open(roll).unwrap();
        writeln!(rollout, "{event}").unwrap();
        let delta = watch(&state, "c", ack["throughCursor"].as_str(), "view2");
        assert_eq!(delta["mode"], "delta", "{delta}");
        let changes = get(&db, &delta, 0);
        assert_eq!(changes["upserts"].as_array().unwrap().len(), 1);
        assert_eq!(changes["upserts"][0]["memberId"], codex);
    }

    #[test]
    fn pm_handoff_echo_links_original_prompt_with_image() {
        use crate::chat::attachments::{HANDOFF_CONTEXT_CLOSE, HANDOFF_CONTEXT_FULL_OPEN};
        let db = init(Connection::open_in_memory().unwrap()).unwrap();
        let prompt = "Xem ảnh\nvà kiểm tra lỗi";
        let pm = r#"<muop-pm-context mode="delta">PM active</muop-pm-context>"#;
        let link = store::ClientMessageRecord {
            conversation_id: "r".into(),
            client_id: "original".into(),
            status: "accepted".into(),
            created_at: "2026-12-23T11:00:00Z".into(),
            prompt_digest: hex::encode(Sha256::digest(prompt.as_bytes())),
            ..Default::default()
        };
        for provider in ["agy", "claude-cli", "codex-cli"] {
            let step = AgentStep {
                step_type: "USER_INPUT".into(),
                provider: provider.into(),
                content: format!(
                    "{pm}\n{HANDOFF_CONTEXT_FULL_OPEN}\nLịch sử cũ\n{HANDOFF_CONTEXT_CLOSE}\n\n{prompt}"
                ),
                image_count: 1,
                created_at: "2026-12-23T11:00:01Z".into(),
                ..Default::default()
            };
            stage(&db, "r", "r", 0, step).unwrap();
            link_messages(&db, "r", "r", std::slice::from_ref(&link)).unwrap();
            let body: String = db
                .query_row("SELECT body FROM incoming", [], |row| row.get(0))
                .unwrap();
            let echo: Value = serde_json::from_str(&body).unwrap();
            assert_eq!(echo["content"], prompt);
            assert_eq!(echo["vietnameseDetail"], "Xem ảnh");
            assert_eq!(echo["clientMessageId"], "original");
            assert_eq!(echo["imageCount"], 1);
            assert_eq!(echo["pmMode"], true);
            assert_eq!(
                echo["hiddenPmContext"],
                format!("{pm}\n\n{HANDOFF_CONTEXT_FULL_OPEN}\nLịch sử cũ\n{HANDOFF_CONTEXT_CLOSE}")
            );
            db.execute("DELETE FROM incoming", []).unwrap();
        }
    }

    #[test]
    fn send_links_are_one_to_one_and_survive_refresh() {
        let mut db = init(Connection::open_in_memory().unwrap()).unwrap();
        let step = AgentStep {
            step_type: "USER_INPUT".into(),
            content: "one".into(),
            created_at: "2026-12-23T11:00:01Z".into(),
            ..Default::default()
        };
        let link = store::ClientMessageRecord {
            conversation_id: "r".into(),
            client_id: "m".into(),
            status: "accepted".into(),
            created_at: "2026-12-23T11:00:00Z".into(),
            prompt_digest: hex::encode(Sha256::digest(b"one")),
            ..Default::default()
        };
        db.execute("INSERT INTO scanned VALUES('r','agy','a',0,1,0)", [])
            .unwrap();
        stage(&db, "r", "r", 0, step.clone()).unwrap();
        link_messages(&db, "r", "r", std::slice::from_ref(&link)).unwrap();
        commit(&mut db, "r", META).unwrap();
        db.execute("DELETE FROM incoming", []).unwrap();
        stage(&db, "r", "r", 0, step.clone()).unwrap();
        stage(&db, "r", "r", 1, step).unwrap();
        link_messages(&db, "r", "r", &[link]).unwrap();
        commit(&mut db, "r", META).unwrap();
        let ack = freeze(&mut db, "r", None, "v", &Value::Null).unwrap();
        let latest = get(&db, &ack, 0);
        assert_eq!(latest["upserts"][0]["clientMessageId"], "m");
        assert!(latest["upserts"][1].get("clientMessageId").is_none());
    }

    #[test]
    fn pm_context_migration_preserves_step_and_message_ids() {
        let path = std::env::temp_dir().join(format!("sync-{}.sqlite", Uuid::new_v4()));
        let mut db = init(Connection::open(&path).unwrap()).unwrap();
        let mut step = AgentStep {
            step_type: "USER_INPUT".into(),
            content: "Yêu cầu gốc".into(),
            pm_mode: true,
            ..Default::default()
        };
        db.execute("INSERT INTO scanned VALUES('r','agy','a',0,1,0)", [])
            .unwrap();
        stage(&db, "r", "r", 0, step.clone()).unwrap();
        db.execute(
            "UPDATE incoming SET body=json_set(body,'$.clientMessageId','m')",
            [],
        )
        .unwrap();
        let (head, _) = commit(&mut db, "r", META).unwrap();
        let old = freeze(&mut db, "r", None, "old", &Value::Null).unwrap();
        let old_step = &get(&db, &old, 0)["upserts"][0];
        assert!(old_step.get("hiddenPmContext").is_none());
        let step_id = old_step["stepId"].clone();
        db.execute_batch("PRAGMA user_version = 0;").unwrap();
        drop(db);

        let mut db = init(Connection::open(&path).unwrap()).unwrap();
        let epoch = |db: &Connection| {
            db.query_row("SELECT epoch FROM sources", [], |r| r.get::<_, String>(0))
                .unwrap()
        };
        assert_eq!(epoch(&db), "__rescan_v1__");
        db.execute("INSERT INTO scanned VALUES('r','agy','a',0,1,0)", [])
            .unwrap();
        let block = r#"<muop-pm-context mode="delta">PM active</muop-pm-context>"#;
        step.content = format!("{block}\n\n{}", step.content);
        stage(&db, "r", "r", 0, step).unwrap();
        link_messages(&db, "r", "r", &[]).unwrap();
        commit(&mut db, "r", META).unwrap();
        let delta = freeze(
            &mut db,
            "r",
            Some(&head.cursor(head.rev)),
            "new",
            &Value::Null,
        )
        .unwrap();
        let delta = get(&db, &delta, 0);
        let step = &delta["upserts"][0];
        assert_eq!(step["stepId"], step_id);
        assert_eq!(step["clientMessageId"], "m");
        assert_eq!(step["content"], "Yêu cầu gốc");
        assert_eq!(step["hiddenPmContext"], block);
        assert_eq!(delta["removedStepIds"], json!([]));
        drop(db);

        let db = init(Connection::open(&path).unwrap()).unwrap();
        assert_eq!(epoch(&db), "a");
        drop(db);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn repeated_and_backwards_indices_edit_delete_and_replay() {
        let mut db = init(Connection::open_in_memory().unwrap()).unwrap();
        let first = write(&mut db, 4, None);
        assert_eq!(write(&mut db, 4, None), first);
        let ack = freeze(&mut db, "r", None, "a", &Value::Null).unwrap();
        let initial = get(&db, &ack, 0);
        let rows = initial["upserts"].as_array().unwrap();
        assert_eq!(
            rows.iter()
                .map(|r| r["stepId"].as_str().unwrap())
                .collect::<HashSet<_>>()
                .len(),
            4
        );
        assert_eq!(rows[0]["stepIndex"], rows[1]["stepIndex"]);
        assert_eq!(rows[2]["stepIndex"], 2);
        let edited = write(&mut db, 3, Some(1));
        let ack = freeze(&mut db, "r", Some(&first), "b", &Value::Null).unwrap();
        let delta = get(&db, &ack, 0);
        assert_eq!(delta["mode"], "delta");
        assert_eq!(delta["upserts"].as_array().unwrap().len(), 1);
        assert_eq!(delta["upserts"][0]["stepId"], rows[1]["stepId"]);
        assert_eq!(delta["upserts"][0]["content"], "edit");
        assert_eq!(delta["removedStepIds"], json!([rows[3]["stepId"]]));
        assert_eq!(delta["throughCursor"], edited);
        let same = freeze(&mut db, "r", Some(&edited), "c", &json!({"isRunning":true})).unwrap();
        let same = get(&db, &same, 0);
        assert_eq!(same["upserts"], json!([]));
        assert_eq!(same["removedStepIds"], json!([]));
        assert_eq!(same["stream"]["isRunning"], true);
        assert_eq!(same["session"]["projectName"], "p");
    }

    #[test]
    fn removing_middle_record_preserves_surviving_ids() {
        let mut db = init(Connection::open_in_memory().unwrap()).unwrap();
        db.execute("INSERT INTO scanned VALUES('r','agy','a',0,3,0)", [])
            .unwrap();
        let step = |n| AgentStep {
            created_at: format!("2026-12-23T12:00:0{n}Z"),
            ..Default::default()
        };
        for n in 0..3 {
            stage(&db, "r", "r", n, step(n)).unwrap();
        }
        let (h, _) = commit(&mut db, "r", META).unwrap();
        let ack = freeze(&mut db, "r", None, "a", &Value::Null).unwrap();
        let latest = get(&db, &ack, 0);
        db.execute_batch("DELETE FROM incoming; UPDATE scanned SET total=2,epoch='b'")
            .unwrap();
        stage(&db, "r", "r", 0, step(0)).unwrap();
        stage(&db, "r", "r", 1, step(2)).unwrap();
        commit(&mut db, "r", META).unwrap();
        let delta = freeze(&mut db, "r", Some(&h.cursor(h.rev)), "b", &Value::Null).unwrap();
        let delta = get(&db, &delta, 0);
        assert_eq!(
            delta["removedStepIds"],
            json!([latest["upserts"][1]["stepId"]])
        );
        assert_eq!(
            delta["upserts"][0]["stepId"],
            latest["upserts"][2]["stepId"]
        );
    }

    #[test]
    fn restart_and_late_change_during_six_pages() {
        let path = std::env::temp_dir().join(format!("sync-{}.sqlite", Uuid::new_v4()));
        let mut db = init(Connection::open(&path).unwrap()).unwrap();
        let first = write(&mut db, 2, None);
        drop(db);
        let mut db = init(Connection::open(&path).unwrap()).unwrap();
        let through = write(&mut db, 559, None);
        let ack = freeze(&mut db, "r", Some(&first), "v", &json!({"isRunning":true})).unwrap();
        assert_eq!(ack["mode"], "delta");
        assert_eq!(ack["throughCursor"], through);
        let p1 = get(&db, &ack, 0);
        assert!(p1.get("session").is_none());
        let newer = write(&mut db, 560, Some(450));
        drop(db);
        let mut db = init(Connection::open(&path).unwrap()).unwrap();
        assert_eq!(get(&db, &ack, 0), p1);
        let mut seen = HashSet::new();
        let mut offset = 0;
        loop {
            let p = get(&db, &ack, offset);
            assert_eq!(p["throughCursor"], through);
            for s in p["upserts"].as_array().unwrap() {
                assert_eq!(s["content"], "orig");
                assert!(seen.insert(s["stepId"].as_str().unwrap().to_string()));
            }
            if p["hasMore"] == false {
                assert_eq!(p["stream"]["isRunning"], true);
                break;
            }
            offset = p["nextPageToken"].as_str().unwrap().parse().unwrap();
        }
        assert_eq!(seen.len(), 557);
        let follow = freeze(&mut db, "r", Some(&through), "v2", &Value::Null).unwrap();
        assert_eq!(follow["throughCursor"], newer);
        assert_eq!(get(&db, &follow, 0)["upserts"].as_array().unwrap().len(), 2);
        let latest = freeze(&mut db, "r", Some("wrong:1"), "v3", &Value::Null).unwrap();
        assert_eq!(latest["mode"], "latest");
        assert_eq!(latest["resetRequired"], true);
        assert_eq!(
            get(&db, &latest, 0)["upserts"].as_array().unwrap().len(),
            PAGE
        );
        drop(db);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn equal_timestamps_across_members_expiry_and_metadata_only_revision() {
        let mut db = init(Connection::open_in_memory().unwrap()).unwrap();
        for id in ["r", "other", "claude"] {
            fixture(&db, id, 1, None);
        }
        let (h, _) = commit(&mut db, "r", META).unwrap();
        assert!(h.parse(&h.cursor(h.rev + 1)).is_none());
        let a = freeze(&mut db, "r", None, "v", &Value::Null).unwrap();
        let ids = get(&db, &a, 0);
        let members: Vec<_> = ids["upserts"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| s["memberId"].as_str().unwrap())
            .collect();
        assert_eq!(members, ["claude", "other", "r"]);
        db.execute("DELETE FROM incoming", []).unwrap();
        for id in ["r", "other", "claude"] {
            fixture_rows(&db, id, 1, None);
        }
        let (h2, _) = commit(&mut db, "r", r#"{"projectName":"p","status":"running"}"#).unwrap();
        assert_eq!(h2.rev, h.rev + 1);
        let token = a["syncId"].as_str().unwrap();
        assert!(page(&db, token, 0, |_, _| false).is_err());
        assert!(page(&db, token, 1, |_, _| true).is_err());
        db.execute("UPDATE watches SET expires=0", []).unwrap();
        assert!(page(&db, token, 0, |_, _| true).is_err());
        freeze(&mut db, "r", None, "w", &Value::Null).unwrap();
        assert_eq!(
            db.query_row("SELECT count(*) FROM items WHERE token=?", [token], |r| r
                .get::<_, i64>(
                0
            ))
            .unwrap(),
            0
        );
    }

    #[test]
    fn cli_sandbox_sync_uses_account_root_and_key() {
        if std::env::var_os("MUOP_CLI_SYNC_SB_TEST").is_none() {
            let home = std::env::temp_dir().join(format!("sync-codex-sb-{}", Uuid::new_v4()));
            std::fs::create_dir_all(&home).unwrap();
            let result = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "conversation_sync::tests::cli_sandbox_sync_uses_account_root_and_key",
                ])
                .env("HOME", &home)
                .env("CODEX_HOME", home.join(".codex"))
                .env("MUOP_CLI_SYNC_SB_TEST", &home)
                .status()
                .unwrap();
            let _ = std::fs::remove_dir_all(home);
            assert!(result.success());
            return;
        }

        let codex = "01a29d4c-34dd-7771-be86-4163df6ed0e6";
        let sb_id = "sb-eeeeeeeeeeee";
        let main_sessions = scanner::codex_rollout::sessions_dir();
        let sb_home = scanner::codex_rollout::codex_home_for(Some(sb_id)).unwrap();
        let sb_sessions = sb_home.join("sessions");
        std::fs::create_dir_all(&main_sessions).unwrap();
        std::fs::create_dir_all(&sb_sessions).unwrap();

        store::save_cli_sandbox_account(&store::CliSandboxAccountRow {
            provider: "codex".into(),
            id: sb_id.into(),
            label: sb_id.into(),
            created_at: "2026-12-28T00:00:00Z".into(),
            share_git: false,
            share_ssh: false,
        })
        .unwrap();

        let ts = "2026-12-28T10:00:00Z";
        std::fs::write(
            main_sessions.join(format!("rollout-main-{codex}.jsonl")),
            format!(
                "{}\n",
                json!({"timestamp":ts,"type":"event_msg","payload":{"type":"user_message","message":"Main msg"}})
            ),
        )
        .unwrap();
        std::fs::write(
            sb_sessions.join(format!("rollout-sb-{codex}.jsonl")),
            format!(
                "{}\n",
                json!({"timestamp":ts,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"Sandbox msg"}]}}})
            ),
        )
        .unwrap();

        let active = HashMap::new();
        scanner::codex_rollout::scan_sessions(&active);
        scanner::codex_rollout::scan_sessions_in_root(&sb_home, &active, Some(sb_id));

        store::set_conversation_cli_account(codex, "codex", sb_id).unwrap();
        assert!(source_exists(codex));
        assert_eq!(index(codex, "codex").unwrap().steps_count, 1);
        let steps = range(codex, "codex", 0, 1).unwrap();
        assert_eq!(steps[0].content, "Sandbox msg");
        // Chỉ mục Main vẫn còn nguyên dưới khóa gốc `codex`
        assert!(store::transcript_state_get("codex", codex).is_some());

        // Cùng một id Claude ở hai HOME. Nạp Main trước để kiểm tra
        // cả đường phân trang có cache khi gắn lại tài khoản.
        let claude = "claude-sync-duplicate";
        store::save_cli_sandbox_account(&store::CliSandboxAccountRow {
            provider: "claude-cli".into(),
            id: sb_id.into(),
            label: sb_id.into(),
            created_at: ts.into(),
            share_git: false,
            share_ssh: false,
        })
        .unwrap();
        for (account, messages) in [
            (None, vec!["Main"]),
            (Some(sb_id), vec!["Sandbox", "Second"]),
        ] {
            let dir = crate::claude::code::projects_dir_for(account)
                .unwrap()
                .join("sample");
            std::fs::create_dir_all(&dir).unwrap();
            let lines: String = messages
                .into_iter()
                .map(|msg| {
                    format!(
                        "{}\n",
                        json!({
                            "timestamp":ts,"type":"user","message":{"role":"user","content":msg}
                        })
                    )
                })
                .collect();
            std::fs::write(dir.join(format!("{claude}.jsonl")), lines).unwrap();
        }
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let main = watch(&state, claude, None, "main");
        assert_eq!(main["ok"], true, "{main}");
        let db = open().unwrap();
        assert_eq!(get(&db, &main, 0)["upserts"][0]["content"], "Main");
        store::set_conversation_cli_account(claude, "claude-cli", sb_id).unwrap();
        assert!(history(claude, None, None, Some(1), 1).unwrap().is_none());
        let sandbox = watch(&state, claude, None, "sandbox");
        assert_eq!(sandbox["ok"], true, "{sandbox}");
        let full = get(&db, &sandbox, 0);
        assert_eq!(full["session"]["cliAccountId"], sb_id);
        assert_eq!(full["upserts"].as_array().unwrap().len(), 2);
        assert_eq!(range(claude, "claude", 0, 1).unwrap()[0].content, "Sandbox");
        assert!(store::transcript_state_get("claude", claude).is_some());
    }

    #[test]
    fn opencode_conversation_sync_watch_and_history_paging() {
        const CHILD: &str = "MUOP_SYNC_OPENCODE_FIXTURE";
        if std::env::var_os(CHILD).is_none() {
            let home = std::env::temp_dir().join(format!("sync-opencode-{}", Uuid::new_v4()));
            std::fs::create_dir_all(&home).unwrap();
            let result = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "conversation_sync::tests::opencode_conversation_sync_watch_and_history_paging",
                ])
                .env("HOME", &home)
                .env("XDG_DATA_HOME", home.join("xdg-data"))
                .env("CODEX_HOME", home.join(".codex"))
                .env("MUOP_ISOLATED", "1")
                .env(CHILD, &home)
                .status()
                .unwrap();
            let _ = std::fs::remove_dir_all(home);
            assert!(result.success());
            return;
        }

        let db_file = scanner::opencode_history::db_path();
        std::fs::create_dir_all(db_file.parent().unwrap()).unwrap();
        let oc = Connection::open(&db_file).unwrap();
        oc.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL, name TEXT, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, sandboxes TEXT NOT NULL DEFAULT '[]');
             CREATE TABLE session_v2 (
                 id TEXT PRIMARY KEY, project_id TEXT NOT NULL, workspace_id TEXT, parent_id TEXT,
                 slug TEXT NOT NULL DEFAULT '', directory TEXT NOT NULL, path TEXT, title TEXT,
                 version TEXT NOT NULL DEFAULT '2.7.0', summary_diffs TEXT, cost REAL DEFAULT 0 NOT NULL,
                 tokens_input INTEGER DEFAULT 0 NOT NULL, tokens_output INTEGER DEFAULT 0 NOT NULL,
                 tokens_reasoning INTEGER DEFAULT 0 NOT NULL, tokens_cache_read INTEGER DEFAULT 0 NOT NULL,
                 tokens_cache_write INTEGER DEFAULT 0 NOT NULL, revert TEXT, agent TEXT, model TEXT,
                 time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, time_busy INTEGER,
                 time_idle INTEGER, idle_outcome TEXT, time_archived INTEGER
             );
             CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
             CREATE TABLE session_part (message_id TEXT NOT NULL, session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, type TEXT NOT NULL, call_id TEXT, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY (message_id, ordinal));",
        )
        .unwrap();
        let sid = "ses_sync_oc_1";
        oc.execute(
            "INSERT INTO project (id, worktree, name, time_created, time_updated) VALUES ('p1', '/tmp/oc-sync', 'oc-sync', 1798737600000, 1798737600000)",
            [],
        )
        .unwrap();
        oc.execute(
            "INSERT INTO session_v2 (id, project_id, slug, directory, title, time_created, time_updated, time_busy, time_idle, idle_outcome)
             VALUES (?1, 'p1', 'sync-slug', '/tmp/oc-sync', 'Sync OpenCode Title', 1798737650000, 1798737655000, 1798737650000, 1798737655000, 'succeeded')",
            params![sid],
        )
        .unwrap();
        oc.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m1', ?1, 'user', 1, 1798737650000, 1798737650000, ?2)",
            params![sid, json!({"text":"First prompt"}).to_string()],
        )
        .unwrap();
        oc.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m2', ?1, 'assistant', 2, 1798737651000, 1798737655000, ?2)",
            params![
                sid,
                json!({
                    "time":{"created":1798737651000i64,"completed":1798737655000i64},
                    "model":{"providerID":"opencode","id":"deepseek-v4.1-flash-free","variant":"low"},
                    "finish":"stop"
                })
                .to_string()
            ],
        )
        .unwrap();
        oc.execute(
            "INSERT INTO session_part (message_id, session_id, ordinal, type, call_id, time_created, time_updated, data)
             VALUES ('m2', ?1, 0, 'text', NULL, 1798737652000, 1798737655000, ?2)",
            params![sid, json!({"type":"text","text":"First reply"}).to_string()],
        )
        .unwrap();
        drop(oc);

        assert!(source_exists(sid));
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let ack = watch(&state, sid, None, "v1");
        assert_eq!(ack["ok"], true, "{ack}");
        let db = open().unwrap();
        let first_page = get(&db, &ack, 0);
        assert_eq!(first_page["session"]["source"], "opencode");
        assert_eq!(first_page["session"]["title"], "Sync OpenCode Title");
        let upserts = first_page["upserts"].as_array().unwrap();
        assert_eq!(upserts.len(), 2);
        assert_eq!(upserts[0]["content"], "First prompt");
        assert_eq!(upserts[1]["content"], "First reply");
        assert_eq!(upserts[1]["provider"], "opencode");

        let h = head(&state, sid);
        assert_eq!(h["ok"], true, "{h}");

        let older = history(sid, None, None, Some(1), 5).unwrap().unwrap();
        assert_eq!(older["steps"].as_array().unwrap().len(), 1);
        assert_eq!(older["steps"][0]["content"], "First prompt");
        assert_eq!(older["hasMore"], false);
    }
}
