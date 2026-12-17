// muop-agent-tray: biểu tượng menu bar của Mướp Agents.
//
// Do MÁY CHỦ khởi chạy (xem server/src/infra/mac_tray.rs), không phụ thuộc app Flutter.
// Helper chỉ nói chuyện với máy chủ qua REST ở 127.0.0.1 và tự thoát khi máy chủ dừng.
// Build: swiftc -O -framework AppKit -o muop-agent-tray main.swift

import Cocoa

// MARK: - Cấu hình

var serverPort = 8787
let args = CommandLine.arguments
if let i = args.firstIndex(of: "--port"), i + 1 < args.count, let p = Int(args[i + 1]) {
    serverPort = p
}
let baseURL = "http://127.0.0.1:\(serverPort)"

// MARK: - Thoát

/// Chỉ true khi helper tự thoát (máy chủ mất, helper mồ côi). Quit do HỆ THỐNG yêu cầu (ví dụ hộp thoại
/// "Quit & Reopen" sau khi cấp quyền Ghi màn hình) bị từ chối để biểu tượng không biến mất.
var exitRequested = false

func helperExit() {
    exitRequested = true
    NSApp.terminate(nil)
}

final class HelperDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return exitRequested ? .terminateNow : .terminateCancel
    }
}
let helperDelegate = HelperDelegate()

// MARK: - Menu bar

/// Icon menu bar: logo Mướp Agents (assets/images/logo.png, bản 36px đóng gói tại packaging/macos/tray-icon.png).
/// Đặt cạnh binary trong Contents/Resources của bundle máy chủ. Logo là ảnh màu nên KHÔNG dùng template.
/// Không đọc được file (chạy ngoài bundle) thì hiện chữ "Mướp".
func makeTrayIcon() -> NSImage? {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let url = exe.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/tray-icon.png")
    guard let image = NSImage(contentsOf: url) else { return nil }
    image.size = NSSize(width: 18, height: 18)
    image.isTemplate = false
    return image
}

final class TrayController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let toggleItem = NSMenuItem(title: "Quay màn hình", action: #selector(toggleScreen), keyEquivalent: "")
    private let copyItem = NSMenuItem(title: "Sao chép địa chỉ xem màn hình", action: #selector(copyViewerURL), keyEquivalent: "")
    private let openItem = NSMenuItem(title: "Mở Mướp Agents", action: #selector(openApp), keyEquivalent: "")
    private let restartItem = NSMenuItem(title: "Khởi động lại máy chủ", action: #selector(restartServer), keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "Dừng máy chủ", action: #selector(stopServer), keyEquivalent: "")
    private var viewerURL = ""
    private var offlineCount = 0
    private var timer: Timer?

    override init() {
        super.init()
        if let button = statusItem.button {
            if let icon = makeTrayIcon() {
                button.image = icon
                button.imagePosition = .imageOnly
            } else {
                button.title = "Mướp"
            }
            button.toolTip = "Mướp Agents"
        }
        let menu = NSMenu()
        for item in [toggleItem, copyItem] {
            item.target = self
            menu.addItem(item)
        }
        copyItem.isEnabled = false
        menu.addItem(.separator())
        openItem.target = self
        openItem.isHidden = !uiInstalled()
        menu.addItem(openItem)
        restartItem.target = self
        menu.addItem(restartItem)
        stopItem.target = self
        menu.addItem(stopItem)
        statusItem.menu = menu

        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    /// Mỗi 2 giây: máy chủ đã thoát (helper mồ côi, hoặc không trả lời liên tiếp) thì helper cũng thoát
    private func tick() {
        if getppid() == 1 {
            helperExit()
            return
        }
        // Mục "Mở Mướp Agents" chỉ hiện khi đã cài app (gói muop-agent-ui); kiểm tra lại mỗi nhịp để cài sau vẫn hiện
        openItem.isHidden = !uiInstalled()
        refresh()
    }

    /// Đã cài app Mướp Agents (đường dẫn cố định của gói .pkg)
    private func uiInstalled() -> Bool {
        FileManager.default.fileExists(atPath: "/Applications/Mướp Agents.app")
    }

    private func refresh() {
        fetch("/api/screen/status", method: "GET") { [weak self] json in
            DispatchQueue.main.async { self?.apply(json) }
        }
    }

    private func apply(_ status: [String: Any]?) {
        guard let status = status else {
            offlineCount += 1
            if offlineCount >= 3 {
                helperExit()
                return
            }
            toggleItem.title = "Máy chủ đang tắt"
            toggleItem.isEnabled = false
            copyItem.isEnabled = false
            restartItem.isEnabled = false
            stopItem.isEnabled = false
            return
        }
        offlineCount = 0
        let streaming = status["streaming"] as? Bool ?? false
        let starting = status["starting"] as? Bool ?? false
        let error = status["error"] as? String ?? ""
        viewerURL = status["viewerUrl"] as? String ?? ""

        if starting {
            toggleItem.title = "Đang bật quay màn hình…"
        } else if streaming {
            toggleItem.title = "Tắt quay màn hình"
        } else {
            toggleItem.title = "Quay màn hình"
        }
        toggleItem.isEnabled = true
        toggleItem.state = streaming ? .on : .off
        copyItem.isEnabled = !viewerURL.isEmpty
        restartItem.isEnabled = true
        stopItem.isEnabled = true
        statusItem.button?.toolTip = error.isEmpty ? "Mướp Agents" : error
    }

    /// GET/POST tới máy chủ; trả về JSON (nil nếu không trả lời)
    private func fetch(_ path: String, method: String, _ done: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: baseURL + path) else { done(nil); return }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 3
        URLSession.shared.dataTask(with: request) { data, response, _ in
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data else {
                done(nil)
                return
            }
            done(try? JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:])
        }.resume()
    }

    @objc private func toggleScreen() {
        fetch("/api/screen/toggle", method: "POST") { _ in
            // Bật cần vài giây (ffmpeg khởi động): hỏi lại sau đó
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refresh() }
        }
    }

    @objc private func copyViewerURL() {
        guard !viewerURL.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(viewerURL, forType: .string)
    }

    /// Mở app Flutter theo bundle id (không hardcode đường dẫn cài đặt)
    @objc private func openApp() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-b", "vn.muop.agents"]
        try? task.run()
    }

    /// Khởi động lại máy chủ: máy chủ thoát mã khác 0 nên launchd bật lại. Helper này sẽ tự thoát khi máy chủ
    /// cũ mất, và máy chủ mới khởi chạy helper mới.
    @objc private func restartServer() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Khởi động lại máy chủ Mướp Agents?"
        alert.informativeText = "Quay màn hình sẽ tắt và mọi client đang kết nối sẽ kết nối lại sau vài giây. Các lượt chat đang chạy vẫn tiếp tục nếu tiến trình con không bị dừng."
        alert.addButton(withTitle: "Khởi động lại")
        alert.addButton(withTitle: "Hủy")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        toggleItem.title = "Đang khởi động lại máy chủ…"
        toggleItem.isEnabled = false
        restartItem.isEnabled = false
        stopItem.isEnabled = false
        fetch("/api/server/restart", method: "POST") { _ in }
    }

    /// Dừng máy chủ: hỏi xác nhận vì mọi client đang kết nối sẽ bị ngắt
    @objc private func stopServer() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Dừng máy chủ Mướp Agents?"
        alert.informativeText = "Mọi client đang kết nối sẽ bị ngắt và quay màn hình sẽ tắt. Máy chủ sẽ tự khởi động lại khi bạn đăng nhập lần sau."
        alert.addButton(withTitle: "Dừng máy chủ")
        alert.addButton(withTitle: "Hủy")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        fetch("/api/server/shutdown", method: "POST") { _ in
            // Máy chủ thoát sau ~0.3 giây; helper thấy máy chủ mất rồi tự thoát ở lần kiểm tra kế tiếp
        }
    }
}

// MARK: - Khởi chạy

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.delegate = helperDelegate
let tray = TrayController()
app.run()
