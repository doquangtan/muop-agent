//! Chuyển đổi âm thanh PCM16 / WAV sang f32 mono 16 kHz cho TinyASR và ghép từ thành văn bản.

use tinyasr::Word;

pub const TARGET_SAMPLE_RATE: u32 = tinyasr::SAMPLE_RATE;

/// Chuyển mảng byte PCM 16-bit little-endian signed thành mẫu f32 trong `[-1.0, 1.0]`.
pub fn pcm16le_to_f32(bytes: &[u8]) -> Vec<f32> {
    let n = bytes.len() / 2;
    let mut out = Vec::with_capacity(n);
    for chunk in bytes.chunks_exact(2) {
        let sample = i16::from_le_bytes([chunk[0], chunk[1]]);
        out.push(f32::from(sample) / 32768.0);
    }
    out
}

/// Giải mã đầu vào âm thanh cho API REST `/api/asr/transcribe`:
/// - Nếu có tiêu đề RIFF/WAVE: đọc số kênh, tần số mẫu, bit depth (16-bit PCM hoặc 32-bit float),
///   trộn về mono và resample tuyến tính về 16 kHz nếu cần.
/// - Ngược lại: coi là PCM 16-bit little-endian mono 16 kHz thô.
pub fn decode_audio_to_16k_mono(bytes: &[u8]) -> Result<Vec<f32>, String> {
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WAVE" {
        decode_wav_to_16k_mono(bytes)
    } else {
        Ok(pcm16le_to_f32(bytes))
    }
}

fn decode_wav_to_16k_mono(bytes: &[u8]) -> Result<Vec<f32>, String> {
    let mut offset = 12usize;
    let mut audio_format: u16 = 0;
    let mut channels: u16 = 0;
    let mut sample_rate: u32 = 0;
    let mut bits_per_sample: u16 = 0;
    let mut data_slice: Option<&[u8]> = None;

    while offset + 8 <= bytes.len() {
        let id = &bytes[offset..offset + 4];
        let size = u32::from_le_bytes([
            bytes[offset + 4],
            bytes[offset + 5],
            bytes[offset + 6],
            bytes[offset + 7],
        ]) as usize;
        offset += 8;
        let end = offset.saturating_add(size).min(bytes.len());
        let chunk = &bytes[offset..end];
        if id == b"fmt " {
            if chunk.len() < 16 {
                return Err("Tệp WAV có phần fmt không hợp lệ.".to_string());
            }
            audio_format = u16::from_le_bytes([chunk[0], chunk[1]]);
            channels = u16::from_le_bytes([chunk[2], chunk[3]]);
            sample_rate = u32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]);
            bits_per_sample = u16::from_le_bytes([chunk[14], chunk[15]]);
        } else if id == b"data" {
            data_slice = Some(chunk);
            break;
        }
        offset = end + (size % 2);
    }

    let raw = data_slice.ok_or_else(|| "Tệp WAV không có dữ liệu âm thanh.".to_string())?;
    if channels == 0 || sample_rate == 0 {
        return Err("Tệp WAV thiếu thông số kênh hoặc tần số mẫu.".to_string());
    }

    let ch = channels as usize;
    let mono: Vec<f32> = match (audio_format, bits_per_sample) {
        (1, 16) => {
            let frame_bytes = ch * 2;
            let frames = raw.len() / frame_bytes;
            let mut out = Vec::with_capacity(frames);
            for frame in raw.chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..ch {
                    let s = i16::from_le_bytes([frame[c * 2], frame[c * 2 + 1]]);
                    sum += f32::from(s) / 32768.0;
                }
                out.push(sum / ch as f32);
            }
            out
        }
        (3, 32) => {
            let frame_bytes = ch * 4;
            let frames = raw.len() / frame_bytes;
            let mut out = Vec::with_capacity(frames);
            for frame in raw.chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..ch {
                    let s = f32::from_le_bytes([
                        frame[c * 4],
                        frame[c * 4 + 1],
                        frame[c * 4 + 2],
                        frame[c * 4 + 3],
                    ]);
                    sum += s;
                }
                out.push((sum / ch as f32).clamp(-1.0, 1.0));
            }
            out
        }
        _ => {
            return Err(format!(
                "Chỉ hỗ trợ WAV PCM 16-bit hoặc Float 32-bit (nhận format={audio_format}, bits={bits_per_sample})."
            ));
        }
    };

    if sample_rate == TARGET_SAMPLE_RATE {
        Ok(mono)
    } else {
        Ok(resample_linear(&mono, sample_rate, TARGET_SAMPLE_RATE))
    }
}

fn resample_linear(input: &[f32], src_rate: u32, dst_rate: u32) -> Vec<f32> {
    if input.is_empty() || src_rate == 0 || dst_rate == 0 {
        return Vec::new();
    }
    let ratio = src_rate as f64 / dst_rate as f64;
    let out_len = ((input.len() as f64) / ratio).round().max(1.0) as usize;
    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let pos = i as f64 * ratio;
        let idx = pos.floor() as usize;
        let frac = (pos - idx as f64) as f32;
        let s0 = input.get(idx).copied().unwrap_or(0.0);
        let s1 = input.get(idx + 1).copied().unwrap_or(s0);
        out.push(s0 + (s1 - s0) * frac);
    }
    out
}

/// Ghép danh sách `tinyasr::Word` thành chuỗi văn bản, tôn trọng cờ `join`.
pub fn words_to_text(words: &[Word]) -> String {
    let mut out = String::new();
    append_words(&mut out, words);
    out
}

pub fn append_words(target: &mut String, words: &[Word]) {
    for w in words {
        let text = w.text.as_str();
        if text.is_empty() {
            continue;
        }
        if !w.join && !target.is_empty() && !target.ends_with([' ', '\n']) {
            target.push(' ');
        }
        target.push_str(text);
    }
}

/// Kết hợp phần đã chốt (`committed`) và phần đang mở (`partial`) thành chuỗi hiển thị liền mạch.
pub fn combine_committed_and_partial(committed: &str, partial: &str) -> String {
    let c = committed.trim();
    let p = partial.trim();
    match (c.is_empty(), p.is_empty()) {
        (true, true) => String::new(),
        (false, true) => c.to_string(),
        (true, false) => p.to_string(),
        (false, false) => format!("{c} {p}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pcm16_conversion_handles_extremes_and_silence() {
        let mut raw = Vec::new();
        raw.extend_from_slice(&0i16.to_le_bytes());
        raw.extend_from_slice(&16384i16.to_le_bytes());
        raw.extend_from_slice(&(-32768i16).to_le_bytes());
        let samples = pcm16le_to_f32(&raw);
        assert_eq!(samples.len(), 3);
        assert!((samples[0] - 0.0).abs() < 1e-6);
        assert!((samples[1] - 0.5).abs() < 1e-6);
        assert!((samples[2] - (-1.0)).abs() < 1e-6);
    }

    #[test]
    fn wav_16k_mono_decodes_cleanly() {
        let mut wav = Vec::new();
        let data_bytes = 4u32;
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(36u32 + data_bytes).to_le_bytes());
        wav.extend_from_slice(b"WAVE");
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
        wav.extend_from_slice(&1u16.to_le_bytes()); // mono
        wav.extend_from_slice(&16000u32.to_le_bytes());
        wav.extend_from_slice(&32000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&data_bytes.to_le_bytes());
        wav.extend_from_slice(&8192i16.to_le_bytes());
        wav.extend_from_slice(&(-8192i16).to_le_bytes());

        let samples = decode_audio_to_16k_mono(&wav).unwrap();
        assert_eq!(samples.len(), 2);
        assert!((samples[0] - 0.25).abs() < 1e-5);
        assert!((samples[1] + 0.25).abs() < 1e-5);
    }

    #[test]
    fn words_to_text_respects_join_flag() {
        let words = vec![
            Word {
                text: "Xin".into(),
                start: 0.0,
                end: 0.2,
                join: false,
            },
            Word {
                text: "chào".into(),
                start: 0.2,
                end: 0.4,
                join: false,
            },
            Word {
                text: "!".into(),
                start: 0.4,
                end: 0.5,
                join: true,
            },
        ];
        assert_eq!(words_to_text(&words), "Xin chào!");
    }
}
