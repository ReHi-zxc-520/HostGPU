import Foundation

struct MonitorPaths {
    let root: URL
    var data: URL { root.appendingPathComponent("data", isDirectory: true) }
    var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    static var standard: MonitorPaths {
        MonitorPaths(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HostGPU", isDirectory: true))
    }
}

enum MonitorNavigation {
    static let home = URL(string: "http://127.0.0.1:8090/")!
    static func isInternal(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && url.port == 8090 && url.user == nil && url.password == nil
    }
}

enum MonitorError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let message) = self { return message }
        return nil
    }
}

enum MonitorSession {
    static func bootstrapScript(from data: Data) throws -> String {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = response["token"] as? String, !token.isEmpty,
              let record = response["record"] as? [String: Any] else {
            throw MonitorError.message("本地自动登录返回了无效会话。")
        }
        let payload = try JSONSerialization.data(withJSONObject: ["token": token, "record": record], options: [.sortedKeys])
        let literal = String(decoding: payload, as: UTF8.self)
        return "if (location.origin === 'http://127.0.0.1:8090') { localStorage.setItem('pocketbase_auth', JSON.stringify(\(literal))); }"
    }
}

final class MonitorBackend {
    let paths: MonitorPaths
    private var process: Process?
    private var output: FileHandle?
    private var shuttingDown = false
    var onUnexpectedExit: (() -> Void)?

    init(paths: MonitorPaths = .standard) { self.paths = paths }

    private func isReady() async -> Bool {
        var request = URLRequest(url: MonitorNavigation.home.appendingPathComponent("api/beszel/first-run"))
        request.timeoutInterval = 1
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["firstRun"] is Bool else { return false }
        return true
    }

    func automaticLoginScript() async throws -> String? {
        var request = URLRequest(url: MonitorNavigation.home.appendingPathComponent("api/collections/users/auth-refresh"))
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        let (data, response) = try await URLSession.shared.data(for: request)
        // An existing database awaiting setup can still use the initial setup page.
        if (response as? HTTPURLResponse)?.statusCode == 401 { return nil }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw MonitorError.message("无法完成本地自动登录，请点击刷新重试。")
        }
        return try MonitorSession.bootstrapScript(from: data)
    }

    @MainActor func start() async throws {
        if await isReady() { return }
        let fm = FileManager.default
        for directory in [paths.root, paths.data, paths.logs] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        guard let executable = Bundle.main.url(forResource: "beszel", withExtension: nil),
              fm.isExecutableFile(atPath: executable.path) else {
            throw MonitorError.message("App 中缺少监控服务程序，请重新安装完整的 App。")
        }
        if let process, process.isRunning {
            throw MonitorError.message("监控服务还在启动，请稍后再试。")
        }
        let log = paths.logs.appendingPathComponent("hub.log")
        if !fm.fileExists(atPath: log.path) {
            fm.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        output = try FileHandle(forWritingTo: log)
        try output?.seekToEnd()
        let child = Process()
        child.executableURL = executable
        child.arguments = ["serve", "--http=127.0.0.1:8090", "--dir=\(paths.data.path)"]
        child.currentDirectoryURL = paths.root
        var environment = ProcessInfo.processInfo.environment
        for key in ["USER_EMAIL", "USER_PASSWORD", "AUTO_LOGIN", "TRUSTED_AUTH_HEADER", "APP_URL", "CHECK_UPDATES"] {
            environment.removeValue(forKey: key)
            environment.removeValue(forKey: "BESZEL_HUB_" + key)
        }
        environment["APP_URL"] = MonitorNavigation.home.absoluteString
        environment["CHECK_UPDATES"] = "false"
        let localAccount = "admin@gpu-monitor.local"
        environment["AUTO_LOGIN"] = localAccount
        if !fm.fileExists(atPath: paths.data.appendingPathComponent("data.db").path) {
            environment["USER_EMAIL"] = localAccount
            environment["USER_PASSWORD"] = UUID().uuidString
        }
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = output
        child.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.shuttingDown else { return }
                self.onUnexpectedExit?()
            }
        }
        shuttingDown = false
        process = child
        try child.run()
        for _ in 0..<40 {
            if await isReady() { return }
            if !child.isRunning { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw MonitorError.message("本地监控服务未能启动。可能是 8090 端口被占用；可从帮助菜单打开日志目录查看原因。")
    }

    func stop() {
        shuttingDown = true
        if let process, process.isRunning { process.terminate() }
    }
}
