//! Quản lý mô hình nhận dạng giọng nói TinyASR (tải tự động từ HuggingFace, nạp bộ nhớ và chạy phiên).

pub mod audio;
pub mod catalog;
pub mod session;

use crate::asr::audio::{append_words, decode_audio_to_16k_mono};
use crate::asr::catalog::{
    find_pack, model_download_url, AsrModelInfo, DEFAULT_LANGUAGE, MODEL_PACKS, VAD_APPROX_BYTES,
    VAD_ARCHIVE_NAME, VAD_FILE_NAME,
};
use crate::asr::session::AsrSessionHub;
use flate2::read::GzDecoder;
use futures_util::StreamExt;
use serde::Serialize;
use socketioxide::SocketIo;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const SETTING_ASR_LANGUAGE: &str = "asr_language";

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AsrStatus {
    pub language: String,
    pub language_label: String,
    pub ready: bool,
    pub vad_installed: bool,
    pub downloading: bool,
    pub download_language: String,
    pub download_stage: String,
    pub download_progress: f64,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub error: String,
    pub sample_rate: u32,
    pub models: Vec<AsrModelInfo>,
}

#[derive(Default)]
struct DownloadState {
    downloading: bool,
    language: String,
    stage: String,
    downloaded_bytes: u64,
    total_bytes: u64,
    error: String,
}

pub struct AsrManager {
    io: SocketIo,
    models_dir: PathBuf,
    download: Mutex<DownloadState>,
    loaded: Mutex<HashMap<String, Arc<tinyasr::Models>>>,
    pub sessions: AsrSessionHub,
}

impl AsrManager {
    pub fn new(io: SocketIo, data_dir: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            io,
            models_dir: data_dir.join("asr"),
            download: Mutex::new(DownloadState::default()),
            loaded: Mutex::new(HashMap::new()),
            sessions: AsrSessionHub::new(),
        })
    }

    pub fn vad_path(&self) -> PathBuf {
        self.models_dir.join(VAD_FILE_NAME)
    }

    pub fn model_path(&self, file_name: &str) -> PathBuf {
        self.models_dir.join(file_name)
    }

    pub fn is_file_ready(path: &Path) -> bool {
        fs::metadata(path)
            .map(|m| m.is_file() && m.len() > 1024)
            .unwrap_or(false)
    }

    pub fn current_language(&self) -> String {
        crate::infra::store::get_app_setting(SETTING_ASR_LANGUAGE)
            .filter(|code| find_pack(code).is_some())
            .unwrap_or_else(|| DEFAULT_LANGUAGE.to_string())
    }

    pub fn set_language(&self, code: &str) -> Result<AsrStatus, String> {
        let Some(pack) = find_pack(code) else {
            return Err(format!("Ngôn ngữ TinyASR không được hỗ trợ: {code}"));
        };
        crate::infra::store::set_app_setting(SETTING_ASR_LANGUAGE, pack.code);
        let status = self.status();
        self.emit_status(&status);
        Ok(status)
    }

    pub fn status(&self) -> AsrStatus {
        let lang = self.current_language();
        let pack = find_pack(&lang).unwrap_or(&MODEL_PACKS[0]);
        let vad_ok = Self::is_file_ready(&self.vad_path());
        let models: Vec<AsrModelInfo> = MODEL_PACKS
            .iter()
            .map(|p| AsrModelInfo {
                code: p.code.to_string(),
                label: p.label.to_string(),
                file_name: p.file_name.to_string(),
                size_mb: p.size_mb,
                installed: Self::is_file_ready(&self.model_path(p.file_name)),
            })
            .collect();
        let ready = vad_ok && Self::is_file_ready(&self.model_path(pack.file_name));

        let dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
        let progress = if dl.downloading && dl.total_bytes > 0 {
            (dl.downloaded_bytes as f64 / dl.total_bytes as f64).clamp(0.0, 1.0)
        } else if ready && !dl.downloading {
            1.0
        } else {
            0.0
        };
        AsrStatus {
            language: pack.code.to_string(),
            language_label: pack.label.to_string(),
            ready,
            vad_installed: vad_ok,
            downloading: dl.downloading,
            download_language: dl.language.clone(),
            download_stage: dl.stage.clone(),
            download_progress: progress,
            downloaded_bytes: dl.downloaded_bytes,
            total_bytes: dl.total_bytes,
            error: dl.error.clone(),
            sample_rate: tinyasr::SAMPLE_RATE,
            models,
        }
    }

    pub fn emit_status(&self, status: &AsrStatus) {
        if let Some(ns) = self.io.of("/") {
            let _ = ns.emit("asr:status", status);
        }
    }

    /// Nạp (hoặc lấy từ cache) `tinyasr::Models` cho mã ngôn ngữ đã chọn.
    pub fn load_models(
        &self,
        language: Option<&str>,
    ) -> Result<(String, Arc<tinyasr::Models>), (String, String)> {
        let code = language
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| self.current_language());
        let Some(pack) = find_pack(&code) else {
            return Err((
                "unsupported_language".to_string(),
                format!("Ngôn ngữ TinyASR không được hỗ trợ: {code}"),
            ));
        };

        {
            let dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
            if dl.downloading && dl.language == pack.code {
                return Err((
                    "model_downloading".to_string(),
                    format!("Đang tải mô hình TinyASR ({})…", pack.label),
                ));
            }
        }

        let vad_path = self.vad_path();
        let model_path = self.model_path(pack.file_name);
        if !Self::is_file_ready(&vad_path) || !Self::is_file_ready(&model_path) {
            return Err((
                "model_not_installed".to_string(),
                format!(
                    "Chưa tải mô hình TinyASR ({}). Bấm \"Tải mô hình\" để tải (~{:.0} MB).",
                    pack.label, pack.size_mb
                ),
            ));
        }

        if let Some(cached) = self
            .loaded
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(pack.file_name)
            .cloned()
        {
            return Ok((pack.code.to_string(), cached));
        }

        let mut loaded = tinyasr::Models::load_file(&model_path, &vad_path).map_err(|e| {
            (
                "model_load_failed".to_string(),
                format!("Không nạp được mô hình TinyASR ({}): {e}", pack.label),
            )
        })?;
        let threads = std::thread::available_parallelism()
            .map(|n| n.get().clamp(2, 4))
            .unwrap_or(2);
        loaded.set_threads(threads);

        let arc = Arc::new(loaded);
        let mut cache = self.loaded.lock().unwrap_or_else(|e| e.into_inner());
        // Giữ tối đa 2 gói trong RAM (~120 MB mỗi gói) để không phình bộ nhớ máy chủ.
        if cache.len() >= 2 && !cache.contains_key(pack.file_name) {
            cache.clear();
        }
        cache.insert(pack.file_name.to_string(), arc.clone());
        Ok((pack.code.to_string(), arc))
    }

    /// Bắt đầu tải bất đồng bộ Silero VAD (nếu thiếu) và gói mô hình TinyASR cho `language`.
    pub fn start_download(self: &Arc<Self>, language: Option<&str>) -> Result<AsrStatus, String> {
        let code = language
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| self.current_language());
        let Some(pack) = find_pack(&code) else {
            return Err(format!("Ngôn ngữ TinyASR không được hỗ trợ: {code}"));
        };

        {
            let mut dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
            if dl.downloading {
                drop(dl);
                return Ok(self.status());
            }
            let need_vad = !Self::is_file_ready(&self.vad_path());
            let need_model = !Self::is_file_ready(&self.model_path(pack.file_name));
            if !need_vad && !need_model {
                dl.error.clear();
                drop(dl);
                let status = self.status();
                self.emit_status(&status);
                return Ok(status);
            }
            let approx_total = (if need_vad { VAD_APPROX_BYTES } else { 0 })
                + (if need_model {
                    (pack.size_mb as u64) * 1_048_576
                } else {
                    0
                });
            dl.downloading = true;
            dl.language = pack.code.to_string();
            dl.stage = format!("Đang kết nối tải mô hình {}…", pack.label);
            dl.downloaded_bytes = 0;
            dl.total_bytes = approx_total;
            dl.error.clear();
        }

        let initial = self.status();
        self.emit_status(&initial);

        let manager = Arc::clone(self);
        tokio::spawn(async move {
            if let Err(err) = manager.run_download_task(pack).await {
                tracing::warn!("Tải mô hình TinyASR ({}) lỗi: {err}", pack.code);
                let mut dl = manager.download.lock().unwrap_or_else(|e| e.into_inner());
                dl.downloading = false;
                dl.stage.clear();
                dl.error = err;
            } else {
                let mut dl = manager.download.lock().unwrap_or_else(|e| e.into_inner());
                dl.downloading = false;
                dl.stage.clear();
                dl.error.clear();
            }
            let final_status = manager.status();
            manager.emit_status(&final_status);
        });

        Ok(initial)
    }

    async fn run_download_task(&self, pack: &'static catalog::ModelPackSpec) -> Result<(), String> {
        fs::create_dir_all(&self.models_dir)
            .map_err(|e| format!("Không tạo được thư mục lưu mô hình: {e}"))?;

        let client = reqwest::Client::builder()
            .user_agent("muop-agent-server/tinyasr")
            .connect_timeout(Duration::from_secs(20))
            .build()
            .map_err(|e| format!("Không khởi tạo được HTTP client: {e}"))?;

        let need_vad = !Self::is_file_ready(&self.vad_path());
        let need_model = !Self::is_file_ready(&self.model_path(pack.file_name));

        let mut base_downloaded: u64 = 0;
        let est_model = if need_model {
            (pack.size_mb as u64) * 1_048_576
        } else {
            0
        };

        if need_vad {
            let vad_size = self
                .download_and_gunzip(
                    &client,
                    &model_download_url(VAD_ARCHIVE_NAME),
                    &self.vad_path(),
                    "Đang tải bộ lọc giọng nói Silero VAD…",
                    base_downloaded,
                    est_model,
                )
                .await?;
            base_downloaded += vad_size;
        }

        if need_model {
            let stage = format!("Đang tải mô hình TinyASR ({})…", pack.label);
            self.download_and_gunzip(
                &client,
                &model_download_url(pack.archive_name),
                &self.model_path(pack.file_name),
                &stage,
                base_downloaded,
                0,
            )
            .await?;
        }

        // Nạp thử ngay sau khi tải để kiểm tra tính toàn vẹn tệp.
        {
            let mut dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
            dl.stage = "Đang kiểm tra mô hình…".to_string();
        }
        self.emit_status(&self.status());

        let vad_path = self.vad_path();
        let model_path = self.model_path(pack.file_name);
        let file_name = pack.file_name.to_string();
        let loaded = tokio::task::spawn_blocking(move || {
            let mut m = tinyasr::Models::load_file(&model_path, &vad_path)
                .map_err(|e| format!("Tệp mô hình không hợp lệ sau khi tải: {e}"))?;
            let threads = std::thread::available_parallelism()
                .map(|n| n.get().clamp(2, 4))
                .unwrap_or(2);
            m.set_threads(threads);
            Ok::<_, String>(Arc::new(m))
        })
        .await
        .map_err(|e| format!("Lỗi tác vụ kiểm tra mô hình: {e}"))??;

        let mut cache = self.loaded.lock().unwrap_or_else(|e| e.into_inner());
        cache.insert(file_name, loaded);
        Ok(())
    }

    async fn download_and_gunzip(
        &self,
        client: &reqwest::Client,
        url: &str,
        dest_path: &Path,
        stage_label: &str,
        base_downloaded: u64,
        remaining_other_bytes: u64,
    ) -> Result<u64, String> {
        {
            let mut dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
            dl.stage = stage_label.to_string();
        }
        self.emit_status(&self.status());

        let resp = client
            .get(url)
            .send()
            .await
            .map_err(|e| format!("Không tải được từ máy chủ mô hình: {e}"))?;
        if !resp.status().is_success() {
            return Err(format!(
                "Máy chủ mô hình trả mã lỗi HTTP {} cho {url}",
                resp.status().as_u16()
            ));
        }

        let content_len = resp.content_length().unwrap_or(0);
        if content_len > 0 {
            let mut dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
            dl.total_bytes = base_downloaded + content_len + remaining_other_bytes;
        }

        let gz_part = dest_path.with_extension("gz.part");
        let mut out_file = tokio::fs::File::create(&gz_part)
            .await
            .map_err(|e| format!("Không tạo được tệp tạm: {e}"))?;

        let mut stream = resp.bytes_stream();
        let mut file_downloaded: u64 = 0;
        let mut last_emit = Instant::now();

        use tokio::io::AsyncWriteExt;
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.map_err(|e| {
                let _ = fs::remove_file(&gz_part);
                format!("Mất kết nối khi đang tải mô hình: {e}")
            })?;
            out_file.write_all(&chunk).await.map_err(|e| {
                let _ = fs::remove_file(&gz_part);
                format!("Lỗi ghi đĩa khi tải mô hình: {e}")
            })?;
            file_downloaded += chunk.len() as u64;

            if last_emit.elapsed() >= Duration::from_millis(160) {
                last_emit = Instant::now();
                {
                    let mut dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
                    dl.downloaded_bytes = base_downloaded + file_downloaded;
                }
                self.emit_status(&self.status());
            }
        }
        out_file
            .flush()
            .await
            .map_err(|e| format!("Lỗi hoàn tất ghi đĩa: {e}"))?;
        drop(out_file);

        {
            let mut dl = self.download.lock().unwrap_or_else(|e| e.into_inner());
            dl.downloaded_bytes = base_downloaded + file_downloaded;
            dl.stage = "Đang giải nén mô hình…".to_string();
        }
        self.emit_status(&self.status());

        let dest = dest_path.to_path_buf();
        let gz_for_unpack = gz_part.clone();
        tokio::task::spawn_blocking(move || gunzip_atomic(&gz_for_unpack, &dest))
            .await
            .map_err(|e| format!("Lỗi tác vụ giải nén: {e}"))??;

        Ok(file_downloaded)
    }

    /// Chuyển đổi một đoạn âm thanh đã ghi sẵn (WAV hoặc PCM16 16kHz mono) thành văn bản bằng TinyASR.
    pub fn transcribe_offline(
        &self,
        raw_audio: &[u8],
        language: Option<&str>,
    ) -> Result<(String, String), (String, String)> {
        let samples =
            decode_audio_to_16k_mono(raw_audio).map_err(|e| ("invalid_audio".to_string(), e))?;
        let (lang, models) = self.load_models(language)?;
        let mut tr = tinyasr::Transcription::new(&models, &lang, tinyasr::DEFAULT_BEAM)
            .map_err(|e| ("transcribe_failed".to_string(), e))?;
        tr.push(&samples);
        tr.finish();
        let mut out = String::new();
        for piece in tr {
            append_words(&mut out, &piece);
        }
        Ok((lang, out.trim().to_string()))
    }
}

fn gunzip_atomic(gz_path: &Path, dest_path: &Path) -> Result<(), String> {
    let tmp_path = dest_path.with_extension("tmp");
    let result = (|| -> Result<(), String> {
        let input = File::open(gz_path).map_err(|e| format!("Không mở được tệp nén: {e}"))?;
        let mut decoder = GzDecoder::new(input);
        let mut output =
            File::create(&tmp_path).map_err(|e| format!("Không tạo được tệp giải nén: {e}"))?;
        io::copy(&mut decoder, &mut output)
            .map_err(|e| format!("Không giải nén được tệp mô hình: {e}"))?;
        output
            .sync_all()
            .map_err(|e| format!("Không đồng bộ được tệp mô hình: {e}"))?;
        fs::rename(&tmp_path, dest_path).map_err(|e| format!("Không lưu được tệp mô hình: {e}"))?;
        Ok(())
    })();
    let _ = fs::remove_file(gz_path);
    if result.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    result
}
