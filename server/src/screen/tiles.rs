//! Bộ so sánh và nén khung hình 1080p theo từng ô (Dirty-Tile Delta, kiểu VNC/RDP).
//!
//! Thay vì nén và gửi lại toàn bộ 1920×1080 pixel mỗi khung:
//! - So sánh trực tiếp buffer RGB24 hiện tại với khung trước theo lưới ô 128×128 (~0,3 ms/khung).
//! - Nếu màn hình không đổi (0 ô bẩn): không nén, không gửi gì (0 byte/s).
//! - Nếu chỉ đổi một phần (di chuột, gõ code, log terminal — ≤55% số ô): chỉ nén JPEG chất lượng cao
//!   (q=82) cho các ô thay đổi (~3–18 KB/khung, chữ 1080p sắc nét).
//! - Nếu đổi trên 55% màn hình cùng lúc (cuộn toàn trang, chuyển cửa sổ): gửi 1 khung FULL (q=62) cho
//!   nhanh, rồi tự nâng cấp 1 khung FULL sắc nét (q=82) khi màn hình dừng chuyển động.
//!
//! Giao thức nhị phân `GET /api/screen/tiles`:
//! - Header 20 byte: `"MUOP"` (4B) | `kind` (1=FULL, 2=TILES) | `reserved` (0) | `w` (u16) | `h` (u16) | `seq` (u64) | `count` (u16)
//! - Mỗi ô: `x` (u16) | `y` (u16) | `w` (u16) | `h` (u16) | `len` (u32) | `<len byte JPEG>`

use image::codecs::jpeg::JpegEncoder;
use image::ExtendedColorType;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::watch;

/// Kích thước cạnh mỗi ô so sánh (pixel). 128×128 cho 135 ô ở 1920×1080 — cân bằng giữa
/// kích thước gói nhỏ khi di chuột/gõ chữ và ít tiêu đề JPEG khi cuộn cửa sổ.
pub const TILE_SIZE: u32 = 128;

/// Ngưỡng tỉ lệ ô thay đổi để chuyển sang gửi 1 khung FULL thay vì gửi lẻ từng ô
const FULL_FRAME_THRESHOLD_NUM: usize = 55;
const FULL_FRAME_THRESHOLD_DEN: usize = 100;

/// Chất lượng JPEG cho từng ô bẩn (rất nét cho chữ 1080p, ~2–3 KB/ô)
pub const TILE_JPEG_QUALITY: u8 = 76;
/// Chất lượng JPEG cho khung FULL khi kết nối mới / làm nét sau khi dừng cuộn
pub const FULL_SHARP_QUALITY: u8 = 74;
/// Chất lượng JPEG cho khung FULL khi cả màn hình đang chuyển động mạnh
pub const FULL_MOTION_QUALITY: u8 = 58;

/// Số delta gần nhất giữ trong ring buffer để tránh ResyncFull không cần thiết khi di chuột nhanh qua WiFi
const MAX_HISTORY: usize = 32;
/// Số gói delta tối đa gửi bù trước khi nhảy sang ResyncFull
const MAX_CATCHUP_PACKETS: usize = 24;

pub const PACKET_MAGIC: &[u8; 4] = b"MUOP";
pub const PACKET_KIND_FULL: u8 = 1;
pub const PACKET_KIND_TILES: u8 = 2;

#[derive(Debug, Clone)]
pub struct EncodedTile {
    pub x: u16,
    pub y: u16,
    pub w: u16,
    pub h: u16,
    pub jpeg: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct TilePacket {
    pub seq: u64,
    pub is_full: bool,
    /// Dữ liệu nhị phân đã đóng gói sẵn (client đọc thẳng, không phải serialize lại theo từng kết nối)
    pub wire: Arc<Vec<u8>>,
}

/// Đóng gói 1 khung (FULL hoặc TILES) sang gói nhị phân `MUOP`.
pub fn encode_wire_packet(
    seq: u64,
    width: u16,
    height: u16,
    is_full: bool,
    tiles: &[EncodedTile],
) -> Vec<u8> {
    let body_len: usize = tiles.iter().map(|t| 12 + t.jpeg.len()).sum();
    let mut out = Vec::with_capacity(20 + body_len);
    out.extend_from_slice(PACKET_MAGIC);
    out.push(if is_full {
        PACKET_KIND_FULL
    } else {
        PACKET_KIND_TILES
    });
    out.push(0);
    out.extend_from_slice(&width.to_be_bytes());
    out.extend_from_slice(&height.to_be_bytes());
    out.extend_from_slice(&seq.to_be_bytes());
    out.extend_from_slice(&(tiles.len() as u16).to_be_bytes());
    for t in tiles {
        out.extend_from_slice(&t.x.to_be_bytes());
        out.extend_from_slice(&t.y.to_be_bytes());
        out.extend_from_slice(&t.w.to_be_bytes());
        out.extend_from_slice(&t.h.to_be_bytes());
        out.extend_from_slice(&(t.jpeg.len() as u32).to_be_bytes());
        out.extend_from_slice(&t.jpeg);
    }
    out
}

/// Nén toàn bộ khung RGB24 sang JPEG
pub fn encode_full_rgb_jpeg(rgb: &[u8], width: u32, height: u32, quality: u8) -> Option<Vec<u8>> {
    let expected = (width as usize) * (height as usize) * 3;
    if rgb.len() < expected || width == 0 || height == 0 {
        return None;
    }
    let mut out = Vec::with_capacity(expected / 12);
    let mut enc = JpegEncoder::new_with_quality(&mut out, quality);
    enc.encode(&rgb[..expected], width, height, ExtendedColorType::Rgb8)
        .ok()?;
    Some(out)
}

/// Trích và nén JPEG một ô hình chữ nhật `(x, y, tw, th)` từ khung RGB24
fn encode_tile_rgb_jpeg(
    rgb: &[u8],
    frame_w: u32,
    x: u32,
    y: u32,
    tw: u32,
    th: u32,
    quality: u8,
) -> Option<EncodedTile> {
    let stride = (frame_w as usize) * 3;
    let row_bytes = (tw as usize) * 3;
    let mut scratch = Vec::with_capacity(row_bytes * (th as usize));
    for row in y..(y + th) {
        let start = (row as usize) * stride + (x as usize) * 3;
        scratch.extend_from_slice(&rgb[start..start + row_bytes]);
    }
    let mut jpeg = Vec::with_capacity(4096);
    let mut enc = JpegEncoder::new_with_quality(&mut jpeg, quality);
    enc.encode(&scratch, tw, th, ExtendedColorType::Rgb8).ok()?;
    Some(EncodedTile {
        x: x as u16,
        y: y as u16,
        w: tw as u16,
        h: th as u16,
        jpeg,
    })
}

/// Tìm danh sách tọa độ `(x, y, tw, th)` của các ô có ít nhất 1 byte khác khung trước.
pub fn find_dirty_tiles(
    prev: &[u8],
    curr: &[u8],
    width: u32,
    height: u32,
) -> Vec<(u32, u32, u32, u32)> {
    let stride = (width as usize) * 3;
    let mut dirty = Vec::new();
    let mut y = 0u32;
    while y < height {
        let th = TILE_SIZE.min(height - y);
        let mut x = 0u32;
        while x < width {
            let tw = TILE_SIZE.min(width - x);
            let row_bytes = (tw as usize) * 3;
            let mut changed = false;
            for row in y..(y + th) {
                let start = (row as usize) * stride + (x as usize) * 3;
                let end = start + row_bytes;
                if prev[start..end] != curr[start..end] {
                    changed = true;
                    break;
                }
            }
            if changed {
                dirty.push((x, y, tw, th));
            }
            x += TILE_SIZE;
        }
        y += TILE_SIZE;
    }
    dirty
}

/// Nén toàn bộ khung RGB24 thành lưới 4×2 ô lớn song song trên nhiều nhân CPU (~10–14 ms cho 1080p
/// thay vì ~80 ms đơn luồng), giúp giữ vững ≥24 FPS ngay cả khi cuộn toàn màn hình.
pub fn encode_full_parallel_tiles(
    rgb: &[u8],
    width: u32,
    height: u32,
    quality: u8,
) -> Vec<EncodedTile> {
    let expected = (width as usize) * (height as usize) * 3;
    if rgb.len() < expected || width == 0 || height == 0 {
        return Vec::new();
    }
    if width < 640 || height < 480 {
        return encode_full_rgb_jpeg(rgb, width, height, quality)
            .map(|jpeg| {
                vec![EncodedTile {
                    x: 0,
                    y: 0,
                    w: width as u16,
                    h: height as u16,
                    jpeg,
                }]
            })
            .unwrap_or_default();
    }
    let cols = 4u32;
    let rows = 2u32;
    let mut rects = Vec::with_capacity((cols * rows) as usize);
    for r in 0..rows {
        let y0 = r * height / rows;
        let y1 = (r + 1) * height / rows;
        for c in 0..cols {
            let x0 = c * width / cols;
            let x1 = (c + 1) * width / cols;
            rects.push((x0, y0, x1 - x0, y1 - y0));
        }
    }
    let mut results: Vec<Option<EncodedTile>> = vec![None; rects.len()];
    std::thread::scope(|s| {
        for (slot, &(x, y, tw, th)) in results.iter_mut().zip(rects.iter()) {
            s.spawn(move || {
                *slot = encode_tile_rgb_jpeg(rgb, width, x, y, tw, th, quality);
            });
        }
    });
    results.into_iter().flatten().collect()
}

/// Nén danh sách ô bẩn sang JPEG (chạy song song theo số nhân CPU, tối đa 8 luồng)
fn encode_tiles_batch(
    rgb: &[u8],
    frame_w: u32,
    rects: &[(u32, u32, u32, u32)],
    quality: u8,
) -> Vec<EncodedTile> {
    if rects.len() < 8 {
        return rects
            .iter()
            .filter_map(|&(x, y, tw, th)| encode_tile_rgb_jpeg(rgb, frame_w, x, y, tw, th, quality))
            .collect();
    }
    let max_threads = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .min(8);
    let chunks = max_threads.min(rects.len());
    let per = rects.len().div_ceil(chunks);
    let mut results: Vec<Vec<EncodedTile>> = vec![Vec::new(); chunks];
    std::thread::scope(|s| {
        for (slot, chunk) in results.iter_mut().zip(rects.chunks(per)) {
            s.spawn(move || {
                for &(x, y, tw, th) in chunk {
                    if let Some(t) = encode_tile_rgb_jpeg(rgb, frame_w, x, y, tw, th, quality) {
                        slot.push(t);
                    }
                }
            });
        }
    });
    let mut out = Vec::with_capacity(rects.len());
    for part in results {
        out.extend(part);
    }
    out
}

/// Bộ so sánh khung chạy tuần tự trên một luồng encoder: giữ `Arc<Vec<u8>>` khung RGB24 trước đó (zero-copy).
pub struct TileDiffer {
    width: u32,
    height: u32,
    prev_rgb: Option<Arc<Vec<u8>>>,
    /// Đánh dấu khung trước là khung FULL nén nhanh (q=52), cần làm nét lại khi màn hình dừng
    needs_refine: bool,
}

pub enum DiffOutput {
    Unchanged,
    Full { tiles: Vec<EncodedTile> },
    Tiles(Vec<EncodedTile>),
}

impl TileDiffer {
    pub fn new(width: u32, height: u32) -> Self {
        Self {
            width,
            height,
            prev_rgb: None,
            needs_refine: false,
        }
    }

    pub fn needs_refine(&self) -> bool {
        self.needs_refine && self.prev_rgb.is_some()
    }

    /// Tạo khung làm nét FULL (song song 4×2 ô, q=74) từ khung RGB hiện đang giữ khi màn hình vừa dừng
    pub fn refine_current(&mut self) -> Option<Vec<EncodedTile>> {
        if !self.needs_refine {
            return None;
        }
        let rgb = self.prev_rgb.as_ref()?;
        self.needs_refine = false;
        let tiles = encode_full_parallel_tiles(rgb, self.width, self.height, FULL_SHARP_QUALITY);
        (!tiles.is_empty()).then_some(tiles)
    }

    /// Xử lý khung RGB24 mới: trả về `(DiffOutput, old_rgb_to_recycle)`.
    pub fn process(&mut self, rgb: Arc<Vec<u8>>) -> (DiffOutput, Option<Arc<Vec<u8>>>) {
        let expected = (self.width as usize) * (self.height as usize) * 3;
        if rgb.len() != expected {
            return (DiffOutput::Unchanged, Some(rgb));
        }
        let Some(prev) = self.prev_rgb.as_ref() else {
            let tiles =
                encode_full_parallel_tiles(&rgb, self.width, self.height, FULL_SHARP_QUALITY);
            if tiles.is_empty() {
                return (DiffOutput::Unchanged, Some(rgb));
            }
            self.prev_rgb = Some(rgb);
            self.needs_refine = false;
            return (DiffOutput::Full { tiles }, None);
        };

        let dirty = find_dirty_tiles(prev, &rgb, self.width, self.height);
        if dirty.is_empty() {
            return (DiffOutput::Unchanged, Some(rgb));
        }

        let total_tiles =
            (self.width.div_ceil(TILE_SIZE) as usize) * (self.height.div_ceil(TILE_SIZE) as usize);
        let use_full =
            dirty.len() * FULL_FRAME_THRESHOLD_DEN > total_tiles * FULL_FRAME_THRESHOLD_NUM;

        if use_full {
            let tiles =
                encode_full_parallel_tiles(&rgb, self.width, self.height, FULL_MOTION_QUALITY);
            if tiles.is_empty() {
                return (DiffOutput::Unchanged, Some(rgb));
            }
            let old = self.prev_rgb.replace(rgb);
            self.needs_refine = true;
            return (DiffOutput::Full { tiles }, old);
        }

        let tiles = encode_tiles_batch(&rgb, self.width, &dirty, TILE_JPEG_QUALITY);
        let old = self.prev_rgb.replace(rgb);
        if tiles.is_empty() {
            return (DiffOutput::Unchanged, old);
        }
        (DiffOutput::Tiles(tiles), old)
    }

    pub fn current_rgb(&self) -> Option<Arc<Vec<u8>>> {
        self.prev_rgb.clone()
    }
}

struct HubState {
    width: u16,
    height: u16,
    latest_seq: u64,
    /// Khung RGB24 đầy đủ mới nhất để dựng keyframe tức thì cho client vừa kết nối hoặc bị tụt hậu
    latest_rgb: Option<Arc<Vec<u8>>>,
    /// Cache gói nhị phân FULL (`MUOP`) theo `seq`
    cached_full_wire: Option<(u64, Arc<Vec<u8>>)>,
    /// Cache JPEG đơn toàn khung theo `seq` (chỉ nén khi có client Web/legacy gọi `/api/screen/frame`)
    cached_full_jpeg: Option<(u64, Arc<Vec<u8>>)>,
    history: VecDeque<Arc<TilePacket>>,
}

/// Hub chia sẻ các gói cập nhật ô 1080p cho mọi client `/api/screen/tiles`, đồng thời cấp khung JPEG
/// đầy đủ theo yêu cầu cho client cũ (`/api/screen/frame`, `/api/screen/stream`).
pub struct TileHub {
    state: Mutex<HubState>,
    tx: watch::Sender<u64>,
    _rx: watch::Receiver<u64>,
    next_seq: AtomicU64,
    epoch: AtomicU64,
}

pub enum NextPackets {
    /// Gửi tuần tự các gói delta (không mất ô nào)
    Packets(Vec<Arc<TilePacket>>),
    /// Client vừa kết nối hoặc tụt quá xa: gửi 1 khung FULL mới nhất để đồng bộ sạch
    ResyncFull { seq: u64, wire: Arc<Vec<u8>> },
}

impl TileHub {
    pub fn new() -> Arc<Self> {
        let (tx, _rx) = watch::channel(0u64);
        Arc::new(Self {
            state: Mutex::new(HubState {
                width: 0,
                height: 0,
                latest_seq: 0,
                latest_rgb: None,
                cached_full_wire: None,
                cached_full_jpeg: None,
                history: VecDeque::with_capacity(MAX_HISTORY),
            }),
            tx,
            _rx,
            next_seq: AtomicU64::new(0),
            epoch: AtomicU64::new(0),
        })
    }

    pub fn current_epoch(&self) -> u64 {
        self.epoch.load(Ordering::SeqCst)
    }

    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.tx.subscribe()
    }

    /// Đăng khung FULL mới (1 ô hoặc lưới 4×2 ô nén song song) kèm buffer RGB gốc.
    /// Trả về `(seq, old_rgb)` để caller tái sử dụng buffer nếu không còn ai giữ.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn publish_full_tiles(
        &self,
        width: u16,
        height: u16,
        rgb: Arc<Vec<u8>>,
        tiles: Vec<EncodedTile>,
    ) -> (u64, Option<Arc<Vec<u8>>>) {
        self.publish_full_tiles_for_epoch(self.current_epoch(), width, height, rgb, tiles)
    }

    /// Phiên bản kiểm tra `epoch`: bỏ qua nếu `clear()` đã xảy ra trong lúc luồng cũ đang nén.
    pub fn publish_full_tiles_for_epoch(
        &self,
        epoch: u64,
        width: u16,
        height: u16,
        rgb: Arc<Vec<u8>>,
        tiles: Vec<EncodedTile>,
    ) -> (u64, Option<Arc<Vec<u8>>>) {
        if self.epoch.load(Ordering::SeqCst) != epoch {
            return (0, Some(rgb));
        }
        let seq = self.next_seq.fetch_add(1, Ordering::Relaxed) + 1;
        let single_jpeg = (tiles.len() == 1).then(|| Arc::new(tiles[0].jpeg.clone()));
        let wire = Arc::new(encode_wire_packet(seq, width, height, true, &tiles));
        let pkt = Arc::new(TilePacket {
            seq,
            is_full: true,
            wire: wire.clone(),
        });
        let old_rgb = if let Ok(mut st) = self.state.lock() {
            if self.epoch.load(Ordering::SeqCst) != epoch {
                return (0, Some(rgb));
            }
            st.width = width;
            st.height = height;
            st.latest_seq = seq;
            let prev = st.latest_rgb.replace(rgb);
            st.cached_full_wire = Some((seq, wire));
            st.cached_full_jpeg = single_jpeg.map(|j| (seq, j));
            st.history.clear();
            st.history.push_back(pkt);
            prev
        } else {
            None
        };
        let _ = self.tx.send_replace(seq);
        (seq, old_rgb)
    }

    /// Bản chụp RGB24 mới nhất đang lưu trong hub (dùng giữ cache trước khi đổi sang màn khác)
    pub fn snapshot_latest(&self) -> Option<(u16, u16, Arc<Vec<u8>>)> {
        let st = self.state.lock().ok()?;
        let rgb = st.latest_rgb.as_ref()?.clone();
        (st.width > 0 && st.height > 0).then_some((st.width, st.height, rgb))
    }

    /// Đăng ngay một khung RGB24 đã đệm sẵn thành khung FULL (dùng khi chuyển màn hình tĩnh).
    pub fn publish_rgb_snapshot(
        &self,
        epoch: u64,
        width: u16,
        height: u16,
        rgb: Arc<Vec<u8>>,
    ) -> Option<u64> {
        let tiles =
            encode_full_parallel_tiles(&rgb, width as u32, height as u32, FULL_SHARP_QUALITY);
        if tiles.is_empty() {
            return None;
        }
        let (seq, _) = self.publish_full_tiles_for_epoch(epoch, width, height, rgb, tiles);
        (seq > 0).then_some(seq)
    }

    /// Đăng khung cập nhật các ô bẩn (delta); trả về `(seq, old_rgb)` để tái sử dụng buffer.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn publish_tiles(
        &self,
        width: u16,
        height: u16,
        rgb: Arc<Vec<u8>>,
        tiles: Vec<EncodedTile>,
    ) -> (u64, Option<Arc<Vec<u8>>>) {
        self.publish_tiles_for_epoch(self.current_epoch(), width, height, rgb, tiles)
    }

    /// Phiên bản kiểm tra `epoch` cho delta tiles.
    pub fn publish_tiles_for_epoch(
        &self,
        epoch: u64,
        width: u16,
        height: u16,
        rgb: Arc<Vec<u8>>,
        tiles: Vec<EncodedTile>,
    ) -> (u64, Option<Arc<Vec<u8>>>) {
        if self.epoch.load(Ordering::SeqCst) != epoch {
            return (0, Some(rgb));
        }
        let seq = self.next_seq.fetch_add(1, Ordering::Relaxed) + 1;
        let wire = Arc::new(encode_wire_packet(seq, width, height, false, &tiles));
        let pkt = Arc::new(TilePacket {
            seq,
            is_full: false,
            wire,
        });
        let old_rgb = if let Ok(mut st) = self.state.lock() {
            if self.epoch.load(Ordering::SeqCst) != epoch {
                return (0, Some(rgb));
            }
            st.width = width;
            st.height = height;
            st.latest_seq = seq;
            let prev = st.latest_rgb.replace(rgb);
            if st.history.len() >= MAX_HISTORY {
                st.history.pop_front();
            }
            st.history.push_back(pkt);
            prev
        } else {
            None
        };
        let _ = self.tx.send_replace(seq);
        (seq, old_rgb)
    }

    /// Xóa dữ liệu khi luồng dừng hoặc đổi màn hình (tăng `epoch` để chặn worker cũ ghi đè).
    pub fn clear(&self) {
        self.epoch.fetch_add(1, Ordering::SeqCst);
        if let Ok(mut st) = self.state.lock() {
            st.latest_rgb = None;
            st.cached_full_wire = None;
            st.cached_full_jpeg = None;
            st.history.clear();
        }
    }

    /// Nhánh nhanh không cần nén: trả `Some(NextPackets)` ngay trên luồng async nếu đã có sẵn trong lịch sử hoặc cache FULL.
    /// Trả `Err(())` chỉ khi cần nén khung FULL mới (khi đó mới đẩy sang `spawn_blocking`).
    pub fn try_next_fast(&self, last_seq: u64) -> Result<Option<NextPackets>, ()> {
        let Ok(st) = self.state.lock() else {
            return Ok(None);
        };
        if st.latest_seq == 0 || st.latest_seq <= last_seq || st.latest_rgb.is_none() {
            return Ok(None);
        }
        if last_seq > 0 {
            if let Some(first) = st.history.front() {
                let continuous =
                    first.seq <= last_seq + 1 || (first.is_full && first.seq > last_seq);
                if continuous {
                    let pkts: Vec<Arc<TilePacket>> = st
                        .history
                        .iter()
                        .filter(|p| p.seq > last_seq)
                        .cloned()
                        .collect();
                    if !pkts.is_empty() && pkts.len() <= MAX_CATCHUP_PACKETS {
                        return Ok(Some(NextPackets::Packets(pkts)));
                    }
                }
            }
        }
        if let Some((cseq, wire)) = st.cached_full_wire.as_ref() {
            if *cseq == st.latest_seq {
                return Ok(Some(NextPackets::ResyncFull {
                    seq: st.latest_seq,
                    wire: wire.clone(),
                }));
            }
        }
        Err(())
    }

    /// Lấy gói kế tiếp sau `last_seq` cho một client `/api/screen/tiles`.
    /// - Nếu `last_seq == 0` hoặc client tụt quá lịch sử: dựng/lấy khung FULL song song 4×2 ô (`ResyncFull`).
    /// - Nếu còn đủ chuỗi delta liên tiếp: trả đúng các gói `seq > last_seq`.
    pub fn next_for(&self, last_seq: u64) -> Option<NextPackets> {
        let (seq, w, h, rgb_opt, cached_wire) = {
            let st = self.state.lock().ok()?;
            if st.latest_seq == 0 || st.latest_seq <= last_seq || st.latest_rgb.is_none() {
                return None;
            }
            if last_seq > 0 {
                if let Some(first) = st.history.front() {
                    let continuous =
                        first.seq <= last_seq + 1 || (first.is_full && first.seq > last_seq);
                    if continuous {
                        let pkts: Vec<Arc<TilePacket>> = st
                            .history
                            .iter()
                            .filter(|p| p.seq > last_seq)
                            .cloned()
                            .collect();
                        if !pkts.is_empty() && pkts.len() <= MAX_CATCHUP_PACKETS {
                            return Some(NextPackets::Packets(pkts));
                        }
                    }
                }
            }
            let cached = st
                .cached_full_wire
                .as_ref()
                .filter(|(cseq, _)| *cseq == st.latest_seq)
                .map(|(_, wire)| wire.clone());
            (
                st.latest_seq,
                st.width,
                st.height,
                st.latest_rgb.clone(),
                cached,
            )
        };
        if let Some(wire) = cached_wire {
            return Some(NextPackets::ResyncFull { seq, wire });
        }
        let rgb = rgb_opt?;
        let tiles = encode_full_parallel_tiles(&rgb, w as u32, h as u32, FULL_SHARP_QUALITY);
        if tiles.is_empty() {
            return None;
        }
        let wire = Arc::new(encode_wire_packet(seq, w, h, true, &tiles));
        if let Ok(mut st) = self.state.lock() {
            if st.latest_seq == seq {
                st.cached_full_wire = Some((seq, wire.clone()));
            }
        }
        Some(NextPackets::ResyncFull { seq, wire })
    }

    /// Lấy khung JPEG đơn đầy đủ mới nhất (dùng cho client Web / endpoint `/api/screen/frame` tương thích ngược)
    pub fn latest_full_jpeg(&self) -> Option<(u64, Arc<Vec<u8>>)> {
        let (seq, w, h, rgb_opt, cached_jpeg) = {
            let st = self.state.lock().ok()?;
            if st.latest_seq == 0 || st.latest_rgb.is_none() {
                return None;
            }
            let cached = st
                .cached_full_jpeg
                .as_ref()
                .filter(|(cseq, _)| *cseq == st.latest_seq)
                .map(|(_, jpeg)| jpeg.clone());
            (
                st.latest_seq,
                st.width,
                st.height,
                st.latest_rgb.clone(),
                cached,
            )
        };
        if let Some(jpeg) = cached_jpeg {
            return Some((seq, jpeg));
        }
        let rgb = rgb_opt?;
        let jpeg = encode_full_rgb_jpeg(&rgb, w as u32, h as u32, FULL_SHARP_QUALITY)?;
        let jpeg_arc = Arc::new(jpeg);
        if let Ok(mut st) = self.state.lock() {
            if st.latest_seq == seq {
                st.cached_full_jpeg = Some((seq, jpeg_arc.clone()));
            }
        }
        Some((seq, jpeg_arc))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn solid_rgb(w: u32, h: u32, r: u8, g: u8, b: u8) -> Vec<u8> {
        let mut out = vec![0u8; (w * h * 3) as usize];
        for px in out.chunks_exact_mut(3) {
            px[0] = r;
            px[1] = g;
            px[2] = b;
        }
        out
    }

    #[test]
    fn dirty_tiles_detects_only_changed_region() {
        let w = 256;
        let h = 256;
        let f1 = solid_rgb(w, h, 20, 30, 40);
        let mut f2 = f1.clone();
        // Đổi 1 pixel ở góc dưới phải (thuộc ô (128, 128, 128, 128))
        let idx = (200 * w as usize + 200) * 3;
        f2[idx] = 255;

        assert!(find_dirty_tiles(&f1, &f1, w, h).is_empty());
        let dirty = find_dirty_tiles(&f1, &f2, w, h);
        assert_eq!(dirty, vec![(128, 128, 128, 128)]);
    }

    #[test]
    fn differ_emits_full_then_tiles_then_unchanged() {
        let w = 384;
        let h = 256;
        let mut differ = TileDiffer::new(w, h);
        let f1 = solid_rgb(w, h, 10, 10, 10);

        // Khung đầu luôn là FULL
        match differ.process(Arc::new(f1.clone())).0 {
            DiffOutput::Full { tiles } => {
                assert!(!differ.needs_refine());
                assert!(!tiles.is_empty());
                assert_eq!(&tiles[0].jpeg[..2], &[0xFF, 0xD8]);
            }
            _ => panic!("khung đầu phải là Full"),
        }

        // Khung giống hệt -> Unchanged
        assert!(matches!(
            differ.process(Arc::new(f1.clone())).0,
            DiffOutput::Unchanged
        ));

        // Đổi 1 ô nhỏ -> Tiles (chỉ 1 ô)
        let mut f2 = f1.clone();
        f2[0] = 240;
        match differ.process(Arc::new(f2)).0 {
            DiffOutput::Tiles(tiles) => {
                assert_eq!(tiles.len(), 1);
                assert_eq!(
                    (tiles[0].x, tiles[0].y, tiles[0].w, tiles[0].h),
                    (0, 0, 128, 128)
                );
                assert_eq!(&tiles[0].jpeg[..2], &[0xFF, 0xD8]);
            }
            _ => panic!("đổi 1 ô phải trả về Tiles"),
        }

        // Đổi toàn bộ màn hình (>55%) -> Full (motion) + đánh dấu cần refine
        let f3 = solid_rgb(w, h, 200, 180, 160);
        match differ.process(Arc::new(f3)).0 {
            DiffOutput::Full { .. } => assert!(differ.needs_refine()),
            _ => panic!("đổi cả màn hình phải trả về Full"),
        }
        assert!(differ.needs_refine());
        let refined = differ.refine_current().expect("phải tạo được khung refine");
        assert!(!refined.is_empty());
        assert_eq!(&refined[0].jpeg[..2], &[0xFF, 0xD8]);
        assert!(!differ.needs_refine());
    }

    #[test]
    fn parallel_full_tiles_covers_1080p_without_gaps() {
        let rgb = solid_rgb(1920, 1080, 30, 40, 50);
        let tiles = encode_full_parallel_tiles(&rgb, 1920, 1080, 74);
        assert_eq!(tiles.len(), 8);
        let total_area: u64 = tiles.iter().map(|t| t.w as u64 * t.h as u64).sum();
        assert_eq!(total_area, 1920 * 1080);
    }

    #[test]
    fn wire_packet_roundtrip_header_and_hub_resync() {
        let hub = TileHub::new();
        let rgb = Arc::new(solid_rgb(256, 128, 50, 60, 70));
        let full_tiles = encode_full_parallel_tiles(&rgb, 256, 128, 74);
        let (seq1, _) = hub.publish_full_tiles(256, 128, rgb.clone(), full_tiles);

        // Client mới (last_seq = 0) nhận ResyncFull
        match hub.next_for(0).unwrap() {
            NextPackets::ResyncFull { seq, wire } => {
                assert_eq!(seq, seq1);
                assert_eq!(&wire[0..4], b"MUOP");
                assert_eq!(wire[4], PACKET_KIND_FULL);
                assert_eq!(u16::from_be_bytes([wire[6], wire[7]]), 256);
                assert_eq!(u16::from_be_bytes([wire[8], wire[9]]), 128);
            }
            _ => panic!("client mới phải nhận ResyncFull"),
        }

        // Đăng 1 delta tile -> client đã có seq1 nhận Packets([seq2])
        let tile = EncodedTile {
            x: 128,
            y: 0,
            w: 128,
            h: 128,
            jpeg: vec![0xFF, 0xD8, 0xFF, 0xD9],
        };
        let (seq2, _) = hub.publish_tiles(256, 128, rgb, vec![tile]);
        match hub.next_for(seq1).unwrap() {
            NextPackets::Packets(pkts) => {
                assert_eq!(pkts.len(), 1);
                assert_eq!(pkts[0].seq, seq2);
                assert!(!pkts[0].is_full);
                assert_eq!(pkts[0].wire[4], PACKET_KIND_TILES);
            }
            _ => panic!("client liên tiếp phải nhận Packets"),
        }
    }

    #[test]
    fn clear_bumps_epoch_and_blocks_stale_workers() {
        let hub = TileHub::new();
        let old_epoch = hub.current_epoch();
        hub.clear();
        let new_epoch = hub.current_epoch();
        assert_ne!(old_epoch, new_epoch);

        let stale_rgb = Arc::new(solid_rgb(256, 128, 10, 20, 30));
        let stale_tiles = encode_full_parallel_tiles(&stale_rgb, 256, 128, 74);
        let (stale_seq, _) =
            hub.publish_full_tiles_for_epoch(old_epoch, 256, 128, stale_rgb, stale_tiles);
        assert_eq!(stale_seq, 0);
        assert!(hub.latest_full_jpeg().is_none());

        let fresh_rgb = Arc::new(solid_rgb(320, 240, 40, 50, 60));
        let seq = hub
            .publish_rgb_snapshot(new_epoch, 320, 240, fresh_rgb)
            .expect("phải đăng được snapshot với epoch mới");
        assert!(seq > 0);
        assert!(hub.next_for(0).is_some());
    }
}
