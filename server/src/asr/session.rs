//! Phiên nhận dạng giọng nói trực tiếp (`tinyasr::Session`) chạy trên luồng nền riêng theo từng socket.

use crate::asr::audio::{append_words, combine_committed_and_partial, words_to_text};
use serde::Serialize;
use socketioxide::extract::SocketRef;
use std::collections::HashMap;
use std::sync::mpsc::{self, SyncSender};
use std::sync::{Arc, Mutex};
use tokio::sync::oneshot;

/// Số khung âm thanh đệm tối đa trước khi luồng xử lý nhận kịp (~25 giây ở 80ms/khung).
const MAX_PENDING_CHUNKS: usize = 320;

enum WorkerCommand {
    Audio(Vec<f32>),
    Stop(oneshot::Sender<String>),
    Cancel,
}

struct ActiveSession {
    socket_id: String,
    tx: SyncSender<WorkerCommand>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AsrPartialPayload {
    pub session_id: String,
    pub committed: String,
    pub partial: String,
    pub text: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AsrFinalPayload {
    pub session_id: String,
    pub text: String,
}

#[derive(Default)]
pub struct AsrSessionHub {
    sessions: Mutex<HashMap<String, ActiveSession>>,
}

impl AsrSessionHub {
    pub fn new() -> Self {
        Self::default()
    }

    /// Khởi tạo một phiên TinyASR live mới cho `socket`.
    /// Tự hủy phiên cũ của cùng `socket` (nếu còn sót) để tránh chạy chồng.
    pub fn start_session(
        &self,
        socket: SocketRef,
        models: Arc<tinyasr::Models>,
        language: String,
    ) -> Result<String, String> {
        let socket_id = socket.id.to_string();
        self.cancel_for_socket(&socket_id);

        // Kiểm tra ngôn ngữ hợp lệ ngay trước khi mở luồng worker.
        let _ = tinyasr::Session::new(&models, &language, tinyasr::Options::default())?;

        let session_id = uuid::Uuid::new_v4().to_string();
        let (tx, rx) = mpsc::sync_channel::<WorkerCommand>(MAX_PENDING_CHUNKS);
        let worker_sid = session_id.clone();
        let worker_socket = socket.clone();

        std::thread::Builder::new()
            .name(format!("tinyasr-{}", &session_id[..8]))
            .spawn(move || {
                run_session_worker(worker_sid, worker_socket, models, language, rx);
            })
            .map_err(|e| format!("Không tạo được luồng nhận dạng giọng nói: {e}"))?;

        let mut guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        guard.insert(
            session_id.clone(),
            ActiveSession {
                socket_id,
                tx,
            },
        );
        Ok(session_id)
    }

    /// Đẩy một khung mẫu f32 16 kHz mono vào phiên đang chạy.
    pub fn push_audio(&self, socket_id: &str, session_id: &str, samples: Vec<f32>) -> bool {
        if samples.is_empty() {
            return true;
        }
        let tx = {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            match guard.get(session_id) {
                Some(active) if active.socket_id == socket_id => active.tx.clone(),
                _ => return false,
            }
        };
        tx.try_send(WorkerCommand::Audio(samples)).is_ok()
    }

    /// Kết thúc phiên ghi âm, chờ lượt giải mã đầy đủ ngữ cảnh (`finish`) và trả về văn bản cuối.
    pub async fn stop_session(
        &self,
        socket_id: &str,
        session_id: &str,
    ) -> Result<String, String> {
        let active = {
            let mut guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            match guard.get(session_id) {
                Some(a) if a.socket_id == socket_id => guard.remove(session_id),
                _ => None,
            }
        };
        let Some(active) = active else {
            return Err("Phiên ghi âm không tồn tại hoặc đã kết thúc.".to_string());
        };
        let (reply_tx, reply_rx) = oneshot::channel();
        if active.tx.send(WorkerCommand::Stop(reply_tx)).is_err() {
            return Err("Luồng nhận dạng giọng nói đã dừng.".to_string());
        }
        reply_rx
            .await
            .map_err(|_| "Không nhận được kết quả cuối từ TinyASR.".to_string())
    }

    /// Hủy phiên ghi âm mà không chờ kết quả cuối.
    pub fn cancel_session(&self, socket_id: &str, session_id: &str) {
        let removed = {
            let mut guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            match guard.get(session_id) {
                Some(a) if a.socket_id == socket_id => guard.remove(session_id),
                _ => None,
            }
        };
        if let Some(active) = removed {
            let _ = active.tx.try_send(WorkerCommand::Cancel);
        }
    }

    /// Dọn sạch mọi phiên gắn với socket vừa ngắt kết nối.
    pub fn cancel_for_socket(&self, socket_id: &str) {
        let to_cancel: Vec<ActiveSession> = {
            let mut guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let keys: Vec<String> = guard
                .iter()
                .filter(|(_, v)| v.socket_id == socket_id)
                .map(|(k, _)| k.clone())
                .collect();
            keys.into_iter().filter_map(|k| guard.remove(&k)).collect()
        };
        for active in to_cancel {
            let _ = active.tx.try_send(WorkerCommand::Cancel);
        }
    }
}

fn run_session_worker(
    session_id: String,
    socket: SocketRef,
    models: Arc<tinyasr::Models>,
    language: String,
    rx: mpsc::Receiver<WorkerCommand>,
) {
    let mut session = match tinyasr::Session::new(&models, &language, tinyasr::Options::default()) {
        Ok(s) => s,
        Err(e) => {
            tracing::warn!("TinyASR không khởi tạo được phiên ({language}): {e}");
            return;
        }
    };

    let mut committed = String::new();
    let mut partial = String::new();
    let mut last_emitted = String::new();

    let apply_events = |events: Vec<tinyasr::Event>,
                        committed: &mut String,
                        partial: &mut String| {
        for event in events {
            match event {
                tinyasr::Event::Commit(words) => {
                    append_words(committed, &words);
                    partial.clear();
                }
                tinyasr::Event::Replace(words) => {
                    *committed = words_to_text(&words);
                    partial.clear();
                }
                tinyasr::Event::Partial { open, tail } => {
                    let mut p = words_to_text(&open);
                    append_words(&mut p, &tail);
                    *partial = p;
                }
                tinyasr::Event::Eou { .. } => {}
            }
        }
    };

    while let Ok(cmd) = rx.recv() {
        match cmd {
            WorkerCommand::Audio(samples) => {
                let events = session.push(&samples);
                apply_events(events, &mut committed, &mut partial);
                let combined = combine_committed_and_partial(&committed, &partial);
                if combined != last_emitted {
                    last_emitted = combined.clone();
                    let _ = socket.emit(
                        "asr:partial",
                        &AsrPartialPayload {
                            session_id: session_id.clone(),
                            committed: committed.clone(),
                            partial: partial.clone(),
                            text: combined,
                        },
                    );
                }
            }
            WorkerCommand::Stop(reply) => {
                let events = session.finish();
                apply_events(events, &mut committed, &mut partial);
                let final_text = combine_committed_and_partial(&committed, &partial);
                let _ = socket.emit(
                    "asr:final",
                    &AsrFinalPayload {
                        session_id: session_id.clone(),
                        text: final_text.clone(),
                    },
                );
                let _ = reply.send(final_text);
                return;
            }
            WorkerCommand::Cancel => {
                return;
            }
        }
    }
}
