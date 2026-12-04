import AppKit
import WebKit

final class MonitorApp: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var status: NSTextField!
    private var toolbar: NSStackView!
    private var themePicker: NSPopUpButton!
    private var theme = MonitorTheme.current
    private var authenticationScript: String?
    private var tasksController: TasksWindow?
    private let backend = MonitorBackend()
    private var connecting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        toolbar = NSStackView()
        toolbar.orientation = .horizontal
        toolbar.spacing = 10
        toolbar.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        toolbar.addArrangedSubview(button("主机总览", symbol: "rectangle.grid.2x2", action: #selector(home)))
        toolbar.addArrangedSubview(button("刷新", symbol: "arrow.clockwise", action: #selector(refresh)))
        toolbar.addArrangedSubview(button("远程任务", symbol: "play.rectangle", action: #selector(remoteTasks)))
        toolbar.addArrangedSubview(button("接入指南", symbol: "questionmark.circle", action: #selector(connectionGuide)))
        themePicker = NSPopUpButton(frame: .zero, pullsDown: false)
        themePicker.addItems(withTitles: ["深空监控", "原始主题"])
        themePicker.selectItem(at: theme == .neon ? 0 : 1)
        themePicker.target = self
        themePicker.action = #selector(changeTheme(_:))
        themePicker.setAccessibilityLabel("界面主题")
        themePicker.toolTip = "切换界面主题，选择会自动保存"
        toolbar.addArrangedSubview(themePicker)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        toolbar.addArrangedSubview(spacer)
        status = NSTextField(labelWithString: "正在启动本地监控…")
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        toolbar.addArrangedSubview(status)
        let content = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(toolbar)
        content.addSubview(webView)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: content.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 840),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "HostGPU · 多主机监控"
        window.minSize = NSSize(width: 820, height: 580)
        window.contentView = content
        applyNativeTheme()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        backend.onUnexpectedExit = { [weak self] in
            self?.status.stringValue = "监控服务已停止，点击刷新重连"
        }
        connect()
    }

    private func button(_ title: String, symbol: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.bezelStyle = .rounded
        return button
    }

    private func installMenus() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let app = NSMenu()
        app.addItem(withTitle: "关于 HostGPU", action: #selector(about), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "退出 HostGPU", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let view = NSMenu(title: "查看")
        view.addItem(withTitle: "主机总览", action: #selector(home), keyEquivalent: "1")
        view.addItem(withTitle: "刷新", action: #selector(refresh), keyEquivalent: "r")
        view.addItem(withTitle: "远程任务", action: #selector(remoteTasks), keyEquivalent: "2")
        view.addItem(withTitle: "在浏览器中打开", action: #selector(openBrowser), keyEquivalent: "")
        viewItem.submenu = view
        let helpItem = NSMenuItem()
        main.addItem(helpItem)
        let help = NSMenu(title: "帮助")
        help.addItem(withTitle: "接入 Windows / Linux / 远程服务器", action: #selector(connectionGuide), keyEquivalent: "")
        help.addItem(withTitle: "打开数据目录", action: #selector(openData), keyEquivalent: "")
        help.addItem(withTitle: "打开日志目录", action: #selector(openLogs), keyEquivalent: "")
        helpItem.submenu = help
        for menu in [app, view, help] {
            for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        }
        NSApp.mainMenu = main
    }

    private func connect() {
        guard !connecting else { return }
        connecting = true
        let destination = webView.url.flatMap { MonitorNavigation.isInternal($0) ? $0 : nil } ?? MonitorNavigation.home
        status.stringValue = "正在连接本地监控…"
        Task { @MainActor in
            defer { self.connecting = false }
            do {
                try await self.backend.start()
                // Complete authentication before the web UI mounts its login loader.
                self.status.stringValue = "正在自动登录…"
                let controller = self.webView.configuration.userContentController
                self.authenticationScript = try await self.backend.automaticLoginScript()
                try self.installPageScripts(controller)
                self.webView.load(URLRequest(url: destination))
                self.status.stringValue = "本地服务已连接 · 支持多主机"
            } catch {
                self.status.stringValue = "连接失败"
                let alert = NSAlert()
                alert.messageText = "无法启动监控"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "重试")
                alert.addButton(withTitle: "关闭")
                alert.beginSheetModal(for: self.window) { response in
                    if response == .alertFirstButtonReturn { self.connect() }
                }
            }
        }
    }

    @objc private func home() { webView.load(URLRequest(url: MonitorNavigation.home)) }
    @objc private func refresh() { connect() }
    @objc private func openBrowser() { NSWorkspace.shared.open(webView.url ?? MonitorNavigation.home) }
    @objc private func openData() { NSWorkspace.shared.open(backend.paths.root) }
    @objc private func openLogs() { NSWorkspace.shared.open(backend.paths.logs) }
    @objc private func remoteTasks() {
        if tasksController == nil { tasksController = TasksWindow(root: backend.paths.root) }
        tasksController?.present(appearance: window.appearance)
    }

    private func pageThemeScript() throws -> String {
        guard let url = Bundle.main.url(forResource: "Neon", withExtension: "css") else {
            throw MonitorError.message("App 中缺少主题文件。")
        }
        return try theme.webScript(css: String(contentsOf: url, encoding: .utf8))
    }

    private func installPageScripts(_ controller: WKUserContentController) throws {
        controller.removeAllUserScripts()
        if let script = authenticationScript {
            controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        controller.addUserScript(WKUserScript(source: try pageThemeScript(), injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    private func applyNativeTheme() {
        window.appearance = theme == .neon ? NSAppearance(named: .darkAqua) : nil
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = (theme == .neon
            ? NSColor(calibratedRed: 0.085, green: 0.085, blue: 0.12, alpha: 1)
            : NSColor.windowBackgroundColor).cgColor
        toolbar.layer?.borderWidth = theme == .neon ? 0.5 : 0
        toolbar.layer?.borderColor = NSColor(calibratedRed: 0.25, green: 0.25, blue: 0.32, alpha: 1).cgColor
        status.textColor = theme == .neon ? NSColor(calibratedRed: 0.66, green: 0.8, blue: 0.76, alpha: 1) : .secondaryLabelColor
        for case let button as NSButton in toolbar.arrangedSubviews {
            button.contentTintColor = theme == .neon ? NSColor(calibratedRed: 0.84, green: 0.85, blue: 0.9, alpha: 1) : nil
        }
    }

    @objc private func changeTheme(_ sender: NSPopUpButton) {
        theme = sender.indexOfSelectedItem == 0 ? .neon : .original
        UserDefaults.standard.set(theme.rawValue, forKey: "HostGPUTheme")
        applyNativeTheme()
        do {
            try installPageScripts(webView.configuration.userContentController)
            webView.evaluateJavaScript(try pageThemeScript()) { [weak self] _, error in
                if error != nil { self?.status.stringValue = "主题将在页面加载后生效" }
            }
        } catch {
            status.stringValue = "主题加载失败，请重新打开 App"
        }
    }
    @objc private func about() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "HostGPU", .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.2.2",
            .credits: NSAttributedString(string: "多主机 GPU 与系统监控\n基于 Beszel v0.21.2 · MIT License")
        ])
    }

    @objc private func connectionGuide() {
        let alert = NSAlert()
        alert.messageText = "接入多台主机与远程服务器"
        alert.informativeText = """
        1. 在主机总览点击“添加系统”，分别填写每台设备的名称、IP 或域名和采集端端口（默认 45876）。
        2. 每台 Windows / Linux 主机都需运行 Beszel 采集端，并配置添加系统时显示的公钥。Windows 的 OpenSSH 22 端口不能代替采集端。
        3. 打开设备详情，选择“1 分钟”实时视图，查看 GPU、显存、温度、功耗及系统状态。

        远程服务器：先通过 Tailscale、WireGuard 或已有 VPN 建立可信网络，再添加服务器的可达 IP / 域名。公网直连建议使用 HTTPS WebSocket，需要另外部署可达的 HTTPS 管理端。

        当前 App 在这台 Mac 上提供管理界面，不要求所有设备使用同一种操作系统。显卡指标取决于目标系统、驱动和采集器支持。
        """
        alert.addButton(withTitle: "主机总览")
        alert.addButton(withTitle: "官方采集端安装说明")
        alert.addButton(withTitle: "关闭")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { self.home() }
            if response == .alertSecondButtonReturn {
                NSWorkspace.shared.open(URL(string: "https://beszel.dev/guide/agent-installation")!)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let tasksController, tasksController.hasActiveJobs else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "仍有远程任务在运行"
        alert.informativeText = "退出 App 会断开任务的 SSH 连接，可能中断远端计算。可以先停止任务再退出；断开后需重新查询远端状态。"
        alert.addButton(withTitle: "取消退出")
        alert.addButton(withTitle: "停止任务并退出")
        alert.addButton(withTitle: "断开连接并退出")
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn {
                Task { @MainActor in
                    let stopped = await tasksController.stopAll()
                    if !stopped { tasksController.present(appearance: self.window.appearance) }
                    NSApp.reply(toApplicationShouldTerminate: stopped)
                }
            } else if response == .alertThirdButtonReturn {
                tasksController.prepareDisconnect()
                NSApp.reply(toApplicationShouldTerminate: true)
            } else { NSApp.reply(toApplicationShouldTerminate: false) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        TaskProcess.disconnectAll()
        backend.stop()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if MonitorNavigation.isInternal(url) {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
            } else { decisionHandler(.allow) }
        } else {
            decisionHandler(.cancel)
            if ["https", "http"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        window.title = "HostGPU · \(webView.title ?? "多主机监控")"
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled {
            status.stringValue = "页面连接中断，点击刷新重连"
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
}

let app = NSApplication.shared
let delegate = MonitorApp()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
