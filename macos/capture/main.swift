// muop-agent-capture: helper quay riêng một cửa sổ bằng ScreenCaptureKit (macOS 12.3+).
//
//   muop-agent-capture list
//       In mảng JSON các cửa sổ có thể quay ra stdout.
//   muop-agent-capture window <id> [--max-w W] [--max-h H] [--fps N]
//       In header 16 byte ("MUOP", rộng u32 LE, cao u32 LE, 0 u32) rồi các khung RGB24 rộng×cao×3 ra stdout.
//       stderr: dòng "BOUNDS x y w h" (toạ độ toàn cục CoreGraphics) khi cửa sổ đổi vị trí.
//       Mã thoát: 3 = cửa sổ đổi kích thước (server dựng lại), 4 = cửa sổ đã đóng, 1 = lỗi khác.
//
// Build: swiftc -O -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo \
//        -framework Accelerate -framework AppKit -o muop-agent-capture main.swift
// Quyền Ghi màn hình thuộc bundle vn.muop.agent-server (helper nằm trong Contents/MacOS của bundle đó).

import AppKit
import Accelerate
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

let exitResized: Int32 = 3
let exitClosed: Int32 = 4

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func shareableContent() -> SCShareableContent {
    let sem = DispatchSemaphore(value: 0)
    var content: SCShareableContent?
    var failure: Error?
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { c, e in
        content = c
        failure = e
        sem.signal()
    }
    if sem.wait(timeout: .now() + 8) == .timedOut {
        fail("Hết thời gian lấy danh sách cửa sổ (kiểm tra quyền Ghi màn hình)")
    }
    guard let content else {
        fail("Không lấy được danh sách cửa sổ: \(failure?.localizedDescription ?? "thiếu quyền Ghi màn hình")")
    }
    return content
}

/// Khung hiện tại của cửa sổ theo toạ độ toàn cục CoreGraphics; nil khi cửa sổ không còn
func currentBounds(of id: CGWindowID) -> CGRect? {
    guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
          let info = list.first(where: { ($0[kCGWindowNumber as String] as? UInt32) == id }),
          let dict = info[kCGWindowBounds as String] as? [String: Any],
          let rect = CGRect(dictionaryRepresentation: dict as CFDictionary)
    else { return nil }
    return rect
}

func writeStdout(_ bytes: UnsafeRawBufferPointer) {
    guard let base = bytes.baseAddress, bytes.count > 0 else { return }
    if fwrite(base, 1, bytes.count, stdout) != bytes.count {
        exit(0)  // server đã đóng pipe
    }
}

// MARK: - list

func runList() -> Never {
    let content = shareableContent()
    let myPid = ProcessInfo.processInfo.processIdentifier
    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var out: [[String: Any]] = []
    for w in content.windows where w.windowLayer == 0 && w.isOnScreen {
        guard w.frame.width >= 50, w.frame.height >= 50 else { continue }
        let pid = w.owningApplication?.processID ?? 0
        if pid == myPid { continue }
        let app = w.owningApplication?.applicationName ?? ""
        let title = (w.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty && app.isEmpty { continue }
        out.append([
            "id": Int(w.windowID),
            "title": title,
            "app": app,
            "pid": Int(pid),
            "x": Int(w.frame.origin.x.rounded()),
            "y": Int(w.frame.origin.y.rounded()),
            "w": Int(w.frame.width.rounded()),
            "h": Int(w.frame.height.rounded()),
            "focused": frontPid != nil && frontPid == pid,
            "minimized": false,
        ])
    }
    guard let data = try? JSONSerialization.data(withJSONObject: out) else { fail("Không mã hoá được danh sách cửa sổ") }
    FileHandle.standardOutput.write(data)
    exit(0)
}

// MARK: - capture

func alignDown8(_ v: Int) -> Int { max(8, v & ~7) }

/// Kích thước đầu ra: giữ tỉ lệ, không vượt max, làm tròn xuống bội số 8 (khớp `capture::output_size` của server)
func outputSize(srcW: Int, srcH: Int, maxW: Int, maxH: Int) -> (Int, Int) {
    var w = Double(srcW)
    var h = Double(srcH)
    if h > Double(maxH) { w = w * Double(maxH) / h; h = Double(maxH) }
    if w > Double(maxW) { h = h * Double(maxW) / w; w = Double(maxW) }
    return (alignDown8(Int(w)), alignDown8(Int(h)))
}

final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    let windowID: CGWindowID
    let outW: Int
    let outH: Int
    let startRect: CGRect
    private var rgb: UnsafeMutableRawPointer
    private var lastBounds: CGRect?
    private var stream: SCStream?
    private var resizeCandidate: (size: CGSize, since: DispatchTime)?

    init(windowID: CGWindowID, outW: Int, outH: Int, startRect: CGRect) {
        self.windowID = windowID
        self.outW = outW
        self.outH = outH
        self.startRect = startRect
        self.rgb = UnsafeMutableRawPointer.allocate(byteCount: outW * outH * 3, alignment: 16)
        super.init()
    }

    func start(window: SCWindow, fps: Int) {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = outW
        config.height = outH
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.showsCursor = true
        config.queueDepth = 3
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "vn.muop.capture"))
        } catch {
            fail("Không gắn được luồng quay: \(error.localizedDescription)")
        }
        stream = s
        // Header cho server biết kích thước khung
        var header = [UInt8](repeating: 0, count: 16)
        header[0] = 0x4D; header[1] = 0x55; header[2] = 0x4F; header[3] = 0x50  // "MUOP"
        withUnsafeBytes(of: UInt32(outW).littleEndian) { for i in 0..<4 { header[4 + i] = $0[i] } }
        withUnsafeBytes(of: UInt32(outH).littleEndian) { for i in 0..<4 { header[8 + i] = $0[i] } }
        header.withUnsafeBytes { writeStdout($0) }
        fflush(stdout)
        s.startCapture { error in
            if let error {
                fail("Không bắt đầu được quay cửa sổ: \(error.localizedDescription)")
            }
        }
        watchBounds()
    }

    /// Theo dõi vị trí/kích thước/đóng của cửa sổ (không có tín hiệu riêng nên hỏi CoreGraphics 4 lần/giây)
    func watchBounds() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(250))
        timer.setEventHandler { [self] in
            guard let rect = currentBounds(of: windowID) else {
                exit(exitClosed)
            }
            if lastBounds != rect {
                lastBounds = rect
                FileHandle.standardError.write(Data(
                    "BOUNDS \(rect.origin.x) \(rect.origin.y) \(rect.width) \(rect.height)\n".utf8))
            }
            checkResize(rect)
        }
        timer.resume()
        boundsTimer = timer
    }
    private var boundsTimer: DispatchSourceTimer?

    private func checkResize(_ rect: CGRect) {
        guard abs(rect.width - startRect.width) > 1 || abs(rect.height - startRect.height) > 1 else {
            resizeCandidate = nil
            return
        }
        // Đóng cửa sổ cũng có thể đổi kích thước trong lúc animation còn chạy.
        // Chờ kích thước ổn định để không dựng lại luồng cho cửa sổ đang đóng.
        let now = DispatchTime.now()
        if let candidate = resizeCandidate, candidate.size == rect.size {
            if now >= candidate.since + .milliseconds(400) {
                exit(exitResized)
            }
        } else {
            resizeCandidate = (rect.size, now)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pixels = sampleBuffer.imageBuffer
        else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let w = CVPixelBufferGetWidth(pixels)
        let h = CVPixelBufferGetHeight(pixels)
        guard w == outW, h == outH else { return }
        var src = vImage_Buffer(data: base, height: vImagePixelCount(h), width: vImagePixelCount(w),
                                rowBytes: CVPixelBufferGetBytesPerRow(pixels))
        var dst = vImage_Buffer(data: rgb, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 3)
        guard vImageConvert_BGRA8888toRGB888(&src, &dst, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return }
        writeStdout(UnsafeRawBufferPointer(start: rgb, count: w * h * 3))
        fflush(stdout)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        FileHandle.standardError.write(Data("Luồng quay dừng: \(error.localizedDescription)\n".utf8))
        // CoreGraphics có thể còn thấy cửa sổ trong vài frame sau khi SCStream dừng.
        let id = windowID
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) {
            exit(currentBounds(of: id) == nil ? exitClosed : 1)
        }
    }
}

func runWindow(_ args: [String]) -> Never {
    guard let idArg = args.first, let id = UInt32(idArg) else { fail("Thiếu id cửa sổ") }
    func opt(_ name: String, _ fallback: Int) -> Int {
        guard let i = args.firstIndex(of: name), i + 1 < args.count, let v = Int(args[i + 1]), v > 0 else { return fallback }
        return v
    }
    let maxW = opt("--max-w", 2560)
    let maxH = opt("--max-h", 1080)
    let fps = opt("--fps", 30)

    let content = shareableContent()
    guard let window = content.windows.first(where: { $0.windowID == id }) else { fail("Không tìm thấy cửa sổ \(id)", code: exitClosed) }
    guard let rect = currentBounds(of: id) else { fail("Cửa sổ \(id) không còn", code: exitClosed) }

    // Điểm → pixel: nhân hệ số của màn hình chứa cửa sổ (Retina = 2)
    let scale = NSScreen.screens.first(where: { $0.frame.intersects(rect) })?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    let (w, h) = outputSize(srcW: Int(rect.width * scale), srcH: Int(rect.height * scale), maxW: maxW, maxH: maxH)
    signal(SIGPIPE, SIG_IGN)
    let capturer = Capturer(windowID: id, outW: w, outH: h, startRect: rect)
    capturer.start(window: window, fps: fps)
    RunLoop.main.run()
    exit(0)
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "list":
    runList()
case "window":
    runWindow(Array(args.dropFirst()))
default:
    fail("Cách dùng: muop-agent-capture list | window <id> [--max-w W] [--max-h H] [--fps N]")
}
