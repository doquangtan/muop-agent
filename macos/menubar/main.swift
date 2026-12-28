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

/// Icon cho mục menu: SF Symbols của macOS, tương ứng với icon theme (freedesktop) bên tray Linux.
/// Template để macOS tự tô màu theo chế độ sáng/tối.
func symbolImage(_ name: String) -> NSImage? {
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
    image.isTemplate = true
    return image
}

final class TrayController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    // Nhãn và icon theo tray Linux (server/src/infra/tray.rs)
    private let headerItem = NSMenuItem(title: "🦀 Mướp Agent Server (0.0.0.0:\(serverPort))", action: nil, keyEquivalent: "")
    private let toggleItem = NSMenuItem(title: "📺 Stream màn hình (720p, xem trên web)", action: #selector(toggleScreen), keyEquivalent: "")
    private let copyItem = NSMenuItem(title: "🔗 Sao chép địa chỉ xem màn hình", action: #selector(copyViewerURL), keyEquivalent: "")
    private let openItem = NSMenuItem(title: "🚀 Mở Ứng dụng Desktop", action: #selector(openApp), keyEquivalent: "")
    private let restartItem = NSMenuItem(title: "🔄 Khởi động lại Server", action: #selector(restartServer), keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "🛑 Dừng Server", action: #selector(stopServer), keyEquivalent: "")
    // Chọn màn hình quay: chỉ các màn được cấp ở đây mới hiện trong app Flutter (chip chuyển màn hình)
    private let displaysItem = NSMenuItem(title: "📺 Chọn màn hình quay", action: nil, keyEquivalent: "")
    private let displaysMenu = NSMenu()
    // Mã OTP ghép cặp (cùng nội dung với tray Linux): ẩn khi không có yêu cầu
    private let otpCodeItem = NSMenuItem(title: "", action: #selector(copyOTP), keyEquivalent: "")
    private let otpInfoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let otpRejectItem = NSMenuItem(title: "❌ Từ chối yêu cầu ghép cặp OTP", action: #selector(rejectOTP), keyEquivalent: "")
    private let otpSeparator = NSMenuItem.separator()
    private var otpCode = ""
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
        // Dòng tiêu đề (không bấm được), rồi mục OTP ẩn cho đến khi có yêu cầu ghép cặp
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())
        otpCodeItem.target = self
        otpCodeItem.image = symbolImage("key.fill")
        otpInfoItem.isEnabled = false
        otpRejectItem.target = self
        otpRejectItem.image = symbolImage("xmark.circle")
        for item in [otpCodeItem, otpInfoItem, otpRejectItem, otpSeparator] {
            item.isHidden = true
            menu.addItem(item)
        }
        for item in [toggleItem, copyItem] {
            item.target = self
            menu.addItem(item)
        }
        copyItem.image = symbolImage("link")
        copyItem.isEnabled = false
        displaysItem.image = symbolImage("display.2")
        displaysItem.submenu = displaysMenu
        displaysItem.isHidden = true
        menu.addItem(displaysItem)
        menu.delegate = self
        menu.addItem(.separator())
        openItem.target = self
        openItem.image = symbolImage("macwindow")
        openItem.isHidden = !uiInstalled()
        menu.addItem(openItem)
        restartItem.target = self
        restartItem.image = symbolImage("arrow.clockwise")
        menu.addItem(restartItem)
        stopItem.target = self
        stopItem.image = symbolImage("power")
        menu.addItem(stopItem)
        statusItem.menu = menu

        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.tick()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// Khi macOS vừa dậy từ sleep: gọi máy chủ khôi phục luồng quay nếu trước đó đang bật (idempotent).
    @objc private func systemDidWake(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.fetch("/api/screen/resume", method: "POST", timeout: 15) { [weak self] _ in
                DispatchQueue.main.async { self?.refresh() }
            }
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
        refreshOTP()
    }

    /// Hỏi máy chủ có yêu cầu ghép cặp đang chờ không (GET /api/local-auth/pending, chỉ trên 127.0.0.1)
    private func refreshOTP() {
        fetch("/api/local-auth/pending", method: "GET") { [weak self] json in
            DispatchQueue.main.async { self?.applyOTP(json) }
        }
    }

    private func applyOTP(_ json: [String: Any]?) {
        // `pending` là null khi không có yêu cầu; máy chủ không trả lời thì cũng ẩn mục OTP
        guard let json = json, let pending = json["pending"] as? [String: Any] else {
            otpCode = ""
            setOTPVisible(false)
            return
        }
        let code = pending["otpCode"] as? String ?? ""
        let remaining = max(pending["remainingSecs"] as? Int ?? 0, 0)
        let device = pending["deviceName"] as? String ?? ""
        let platform = pending["platform"] as? String ?? ""
        let email = pending["email"] as? String ?? ""
        if code.isEmpty {
            otpCode = ""
            setOTPVisible(false)
            return
        }
        otpCode = code
        otpCodeItem.title = "🔐 Mã OTP ghép cặp: \(code) (còn \(remaining)s — bấm sao chép)"
        // Cùng định dạng với tray Linux: "   📱 thiết bị (nền tảng) · email"
        otpInfoItem.title = "   📱 \(device) (\(platform)) · \(email)"
        setOTPVisible(true)
    }

    private func setOTPVisible(_ visible: Bool) {
        for item in [otpCodeItem, otpInfoItem, otpRejectItem, otpSeparator] {
            item.isHidden = !visible
        }
    }

    /// Sao chép mã 6 số để dán vào app đang chờ ghép cặp
    @objc private func copyOTP() {
        guard !otpCode.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(otpCode, forType: .string)
    }

    /// Từ chối yêu cầu ghép cặp đang chờ (cùng việc với nút trên tray Linux)
    @objc private func rejectOTP() {
        fetch("/api/local-auth/challenge/reject", method: "POST") { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshOTP() }
        }
    }

    /// Đã cài app Mướp Agents (đường dẫn cố định của gói .pkg)
    private func uiInstalled() -> Bool {
        FileManager.default.fileExists(atPath: "/Applications/Mướp Agents.app")
    }

    // MARK: - Chọn màn hình quay

    /// Mở menu: hỏi máy chủ danh sách màn hình quay được rồi dựng lại mục con
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        fetch("/api/screen/displays", method: "GET") { [weak self] json in
            DispatchQueue.main.async { self?.applyDisplays(json) }
        }
    }

    private func applyDisplays(_ json: [String: Any]?) {
        guard let json = json, json["ok"] as? Bool == true,
              let list = json["displays"] as? [[String: Any]], !list.isEmpty else {
            displaysItem.isHidden = true
            return
        }
        displaysMenu.removeAllItems()
        for d in list {
            let index = d["index"] as? Int ?? 0
            let name = d["name"] as? String ?? "Màn hình \(index + 1)"
            let granted = d["granted"] as? Bool ?? false
            let item = NSMenuItem(title: name, action: #selector(toggleDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = granted ? .on : .off
            displaysMenu.addItem(item)
        }
        displaysItem.isHidden = false
    }

    /// Bật/tắt một màn hình trong danh sách được cấp. Máy chủ luôn giữ ít nhất một màn.
    @objc private func toggleDisplay(_ sender: NSMenuItem) {
        var granted = Set<Int>()
        for item in displaysMenu.items where item.state == .on { granted.insert(item.tag) }
        if sender.state == .on { granted.remove(sender.tag) } else { granted.insert(sender.tag) }
        fetch("/api/screen/displays", method: "POST", body: ["granted": granted.sorted()]) { [weak self] json in
            DispatchQueue.main.async {
                if let json = json, json["ok"] as? Bool != true, let error = json["error"] as? String {
                    self?.statusItem.button?.toolTip = error
                }
                self?.refresh()
            }
        }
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

        // Cùng logic với `screen_label` bên tray Linux: đang chờ > đang phát (kèm địa chỉ) > lỗi > mặc định
        if starting {
            toggleItem.title = "📺 Quay màn hình — đang chờ xác nhận…"
        } else if streaming && !viewerURL.isEmpty {
            toggleItem.title = "📺 Đang phát: \(viewerURL)"
        } else if !error.isEmpty {
            toggleItem.title = "📺 Stream màn hình (lỗi: \(error))"
        } else {
            toggleItem.title = "📺 Stream màn hình (720p, xem trên web)"
        }
        toggleItem.isEnabled = true
        toggleItem.state = streaming ? .on : .off
        copyItem.isEnabled = !viewerURL.isEmpty
        restartItem.isEnabled = true
        stopItem.isEnabled = true
        statusItem.button?.toolTip = error.isEmpty ? "Mướp Agents" : error
    }

    /// GET/POST tới máy chủ; trả về JSON (nil nếu không trả lời)
    private func fetch(
        _ path: String,
        method: String,
        body: [String: Any]? = nil,
        timeout: TimeInterval = 3,
        _ done: @escaping ([String: Any]?) -> Void
    ) {
        guard let url = URL(string: baseURL + path) else { done(nil); return }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let body = body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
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
