//! Danh mục mô hình TinyASR (TelegramMessenger/TinyASR trên HuggingFace).
//! Tệp nén `.tzf.gz` và `silero_vad.onnx.gz` được tải theo yêu cầu vào `app_data_dir()/asr/`.

use serde::Serialize;

pub const HF_MODELS_BASE_URL: &str =
    "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models";

pub const VAD_ARCHIVE_NAME: &str = "silero_vad.onnx.gz";
pub const VAD_FILE_NAME: &str = "silero_vad.onnx";
pub const VAD_APPROX_BYTES: u64 = 1_850_000;

pub const DEFAULT_LANGUAGE: &str = "vi";

#[derive(Clone, Copy, Debug)]
pub struct ModelPackSpec {
    /// Mã ngôn ngữ truyền vào `tinyasr::Session::new` / `Transcription::new`.
    pub code: &'static str,
    /// Nhãn hiển thị tiếng Việt.
    pub label: &'static str,
    /// Tên tệp `.tzf.gz` trên HuggingFace.
    pub archive_name: &'static str,
    /// Tên tệp `.tzf` sau khi giải nén trên đĩa.
    pub file_name: &'static str,
    /// Dung lượng ước lượng của tệp nén (MB, dùng hiển thị khi chưa có Content-Length).
    pub size_mb: f32,
}

pub const MODEL_PACKS: &[ModelPackSpec] = &[
    ModelPackSpec {
        code: "vi",
        label: "Tiếng Việt",
        archive_name: "vi.tzf.gz",
        file_name: "vi.tzf",
        size_mb: 35.1,
    },
    ModelPackSpec {
        code: "en",
        label: "Tiếng Anh",
        archive_name: "en-es-it-pt.tzf.gz",
        file_name: "en-es-it-pt.tzf",
        size_mb: 30.7,
    },
    ModelPackSpec {
        code: "ja",
        label: "Tiếng Nhật",
        archive_name: "ja.tzf.gz",
        file_name: "ja.tzf",
        size_mb: 37.0,
    },
    ModelPackSpec {
        code: "ko",
        label: "Tiếng Hàn",
        archive_name: "ko.tzf.gz",
        file_name: "ko.tzf",
        size_mb: 36.0,
    },
    ModelPackSpec {
        code: "zh",
        label: "Tiếng Trung",
        archive_name: "zh.tzf.gz",
        file_name: "zh.tzf",
        size_mb: 35.5,
    },
    ModelPackSpec {
        code: "fr",
        label: "Tiếng Pháp",
        archive_name: "fr-de.tzf.gz",
        file_name: "fr-de.tzf",
        size_mb: 30.8,
    },
    ModelPackSpec {
        code: "de",
        label: "Tiếng Đức",
        archive_name: "fr-de.tzf.gz",
        file_name: "fr-de.tzf",
        size_mb: 30.8,
    },
    ModelPackSpec {
        code: "ru",
        label: "Tiếng Nga",
        archive_name: "en-ru-uk.tzf.gz",
        file_name: "en-ru-uk.tzf",
        size_mb: 31.9,
    },
];

pub fn find_pack(code: &str) -> Option<&'static ModelPackSpec> {
    let trimmed = code.trim();
    MODEL_PACKS
        .iter()
        .find(|p| p.code.eq_ignore_ascii_case(trimmed))
}

/// Chỉ cho phép tải đúng tệp VAD hoặc tệp `.tzf` có trong danh mục (chặn path traversal).
pub fn is_allowed_model_file(name: &str) -> bool {
    if name.is_empty() || name.contains('/') || name.contains('\\') || name.contains("..") {
        return false;
    }
    name == VAD_FILE_NAME || MODEL_PACKS.iter().any(|p| p.file_name == name)
}

pub fn model_download_url(archive_name: &str) -> String {
    format!("{HF_MODELS_BASE_URL}/{archive_name}")
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AsrModelInfo {
    pub code: String,
    pub label: String,
    pub file_name: String,
    pub size_mb: f32,
    pub installed: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allows_catalog_files() {
        assert!(is_allowed_model_file("vi.tzf"));
        assert!(is_allowed_model_file("silero_vad.onnx"));
        assert!(is_allowed_model_file("en-es-it-pt.tzf"));
    }

    #[test]
    fn rejects_invalid_names() {
        for name in [
            "",
            "../muop-agent.db",
            "vi.tzf.gz",
            "a/vi.tzf",
            "..\\vi.tzf",
            "/etc/passwd",
            "unknown.bin",
        ] {
            assert!(!is_allowed_model_file(name), "phải từ chối: {name}");
        }
    }
}
