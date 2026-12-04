import Foundation
import Network
import CryptoKit
import Darwin

struct SSHProfile: Codable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var host: String
    var user: String
    var port: Int
    var keyPath: String

    func validate() throws {
        let validIP = IPv4Address(host) != nil || IPv6Address(host) != nil
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let numeric = host.allSatisfy { $0.isNumber || $0 == "." }
        let validDNS = !host.isEmpty && host.count <= 253 && !numeric && labels.allSatisfy {
            $0.range(of: #"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$"#, options: .regularExpression) != nil
        }
        guard validIP || validDNS, (1...65535).contains(port),
              user.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.@\\-]{0,127}$"#, options: .regularExpression) != nil else {
            throw MonitorError.message("请填写有效的 IP/域名、SSH 用户名及 1–65535 的端口；端口单独填写。")
        }
    }

    var knownHostToken: String { port == 22 ? host : "[\(host)]:\(port)" }

    func arguments(knownHosts: URL) throws -> [String] {
        try validate()
        let quoted = "\"" + knownHosts.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        var args = ["-F", "/dev/null", "-T", "-p", String(port), "-l", user,
                    "-o", "BatchMode=yes", "-o", "PasswordAuthentication=no",
                    "-o", "KbdInteractiveAuthentication=no", "-o", "StrictHostKeyChecking=yes",
                    "-o", "UserKnownHostsFile=\(quoted)", "-o", "ConnectTimeout=8",
                    "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2"]
        if !keyPath.isEmpty { args += ["-i", keyPath, "-o", "IdentitiesOnly=yes"] }
        args.append(host)
        return args
    }
}

struct TaskSubmission: Codable {
    var command: String
    var workingDirectory: String
    var scriptData: Data?
    var scriptName: String?

    func validate() throws {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, command.count <= 6000,
              (scriptData?.count ?? 0) <= 5 * 1024 * 1024 else {
            throw MonitorError.message("请填写运行命令（最多 6000 字符）；单个 Python 脚本最多 5 MB。")
        }
    }
}

struct TaskRecord: Codable, Identifiable {
    var id = UUID().uuidString
    var profile: SSHProfile
    var submission: TaskSubmission
    var created = Date()
    var state = "starting"
    var exitCode: Int?
    var log = ""
    var note = ""
    var isActive: Bool { ["starting", "running", "stopping", "unknown"].contains(state) }
    var statusLabel: String {
        ["starting":"正在启动", "running":"运行中", "stopping":"正在停止", "stopped":"已停止",
         "completed":"已完成", "failed":"失败", "unknown":"连接中断 / 状态待确认", "interrupted":"远端进程已中断", "missing":"远端未找到任务"][state] ?? state
    }
}

struct TaskArchive: Codable {
    var profiles: [SSHProfile] = []
    var jobs: [TaskRecord] = []
}

struct TaskStore {
    let root: URL
    var file: URL { root.appendingPathComponent("remote-tasks.json") }
    var knownHosts: URL { root.appendingPathComponent("ssh/known_hosts") }

    func prepare() throws {
        let fm = FileManager.default
        for dir in [root, root.appendingPathComponent("ssh"), root.appendingPathComponent("ssh/keys")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if !fm.fileExists(atPath: knownHosts.path) { fm.createFile(atPath: knownHosts.path, contents: Data(), attributes: [.posixPermissions: 0o600]) }
    }

    func load() throws -> TaskArchive {
        guard FileManager.default.fileExists(atPath: file.path) else { return TaskArchive() }
        return try JSONDecoder().decode(TaskArchive.self, from: Data(contentsOf: file))
    }

    func save(_ archive: TaskArchive) throws {
        try prepare()
        var metadata = archive
        // Keep script bytes only for the upload, never in persistent history.
        for i in metadata.jobs.indices { metadata.jobs[i].submission.scriptData = nil }
        try JSONEncoder().encode(metadata).write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func importKey(_ source: URL) throws -> String {
        try prepare()
        let attrs = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attrs.isRegularFile == true, let size = attrs.fileSize, size > 0, size < 128 * 1024 else {
            throw MonitorError.message("请选择有效的 SSH 私钥文件。")
        }
        let target = root.appendingPathComponent("ssh/keys/" + UUID().uuidString)
        try Data(contentsOf: source).write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return target.path
    }
}

struct TaskProcessOutput { let code: Int32; let text: String }

enum TaskProcess {
    private static let lock = NSLock()
    private static var running: [UUID: Process] = [:]
    static func disconnectAll() {
        lock.lock(); let processes = Array(running.values); lock.unlock()
        for process in processes where process.isRunning { process.terminate() }
    }
    static func run(executable: URL, arguments: [String], input: Data? = nil, timeout: TimeInterval? = 20) async throws -> TaskProcessOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let fm = FileManager.default
                    let folder = fm.temporaryDirectory.appendingPathComponent("hostgpu-ssh-" + UUID().uuidString)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    defer { try? fm.removeItem(at: folder) }
                    let out = folder.appendingPathComponent("output")
                    fm.createFile(atPath: out.path, contents: Data(), attributes: [.posixPermissions: 0o600])
                    let writer = try FileHandle(forWritingTo: out)
                    defer { try? writer.close() }
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments
                    process.standardOutput = writer
                    process.standardError = writer
                    var reader: FileHandle?
                    if let input {
                        let path = folder.appendingPathComponent("input")
                        try input.write(to: path, options: .atomic)
                        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                        reader = try FileHandle(forReadingFrom: path)
                        process.standardInput = reader
                    } else { process.standardInput = FileHandle.nullDevice }
                    defer { try? reader?.close() }
                    let ended = DispatchSemaphore(value: 0)
                    process.terminationHandler = { _ in ended.signal() }
                    try process.run()
                    let processID = UUID()
                    lock.lock(); running[processID] = process; lock.unlock()
                    defer { lock.lock(); running.removeValue(forKey: processID); lock.unlock() }
                    let deadline: DispatchTime = timeout.map { .now() + $0 } ?? .distantFuture
                    if ended.wait(timeout: deadline) == .timedOut {
                        process.terminate()
                        if ended.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                            _ = ended.wait(timeout: .now() + 2)
                        }
                        throw MonitorError.message("SSH 请求超时。请检查网络、端口和远端 SSH 服务；任务是否已启动需刷新状态确认。")
                    }
                    let output = try FileHandle(forReadingFrom: out)
                    defer { try? output.close() }
                    let bytes = try output.read(upToCount: 1024 * 1024) ?? Data()
                    continuation.resume(returning: TaskProcessOutput(code: process.terminationStatus, text: String(decoding: bytes, as: UTF8.self)))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

struct TaskRemoteResponse: Decodable {
    var state: String
    var exitCode: Int?
    var stdout: String?
    var stderr: String?
    var message: String?
}

enum TaskWire {
    static let bootstrapCommand: String = {
        let script = """
        $ErrorActionPreference='Stop'
        $ProgressPreference='SilentlyContinue'
        [Console]::InputEncoding=New-Object System.Text.UTF8Encoding($false)
        [Console]::OutputEncoding=New-Object System.Text.UTF8Encoding($false)
        try {
          $request=[Console]::In.ReadLine() | ConvertFrom-Json
          $source=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($request.protocol))
          & ([scriptblock]::Create($source)) -Payload $request.payload
        } catch {
          $json=@{state='error';message=$_.Exception.Message} | ConvertTo-Json -Compress
          [Console]::WriteLine('HOSTGPU_JSON:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)))
          exit 1
        }
        """
        let encoded = script.data(using: .utf16LittleEndian)!.base64EncodedString()
        return "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand " + encoded
    }()

    static func request(action: String, id: String, submission: TaskSubmission? = nil, protocolScript: String) throws -> Data {
        guard ["run", "status", "stop", "check"].contains(action), UUID(uuidString: id) != nil else {
            throw MonitorError.message("无效的任务请求。")
        }
        var payload: [String: Any] = ["action": action, "id": id]
        if let submission {
            try submission.validate()
            payload["command"] = submission.command
            payload["workingDirectory"] = submission.workingDirectory
            if let data = submission.scriptData { payload["scriptBase64"] = data.base64EncodedString() }
        }
        // Win32 OpenSSH can delay stdin EOF indefinitely. Complete each one-line JSON request with LF.
        var input = try JSONSerialization.data(withJSONObject: ["protocol": Data(protocolScript.utf8).base64EncodedString(), "payload": payload])
        input.append(0x0A)
        return input
    }

    static func decode(_ data: Data) throws -> TaskRemoteResponse {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
        guard let line = lines.last(where: { $0.hasPrefix("HOSTGPU_JSON:") }),
              let json = Data(base64Encoded: String(line.dropFirst("HOSTGPU_JSON:".count))) else {
            throw MonitorError.message("没有收到任务响应。请检测 SSH 连接；Windows 需要 PowerShell 5.1 或以上。")
        }
        let result = try JSONDecoder().decode(TaskRemoteResponse.self, from: json)
        if result.state == "error" { throw MonitorError.message(result.message ?? "远端任务请求失败。") }
        return result
    }
}

struct TaskHostKey {
    let line: String
    let fingerprint: String
}

struct TaskSSHClient {
    let store: TaskStore

    func isTrusted(_ profile: SSHProfile) -> Bool {
        guard let text = try? String(contentsOf: store.knownHosts, encoding: .utf8) else { return false }
        return text.components(separatedBy: .newlines).contains { $0.split(separator: " ").first.map(String.init) == profile.knownHostToken }
    }

    func hostKey(_ profile: SSHProfile) async throws -> TaskHostKey {
        try profile.validate()
        let result = try await TaskProcess.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-keyscan"),
            arguments: ["-T", "5", "-t", "ed25519", "-p", String(profile.port), profile.host], timeout: 8)
        for line in result.text.components(separatedBy: .newlines) where !line.hasPrefix("#") {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            if fields.count == 3, fields[1] == "ssh-ed25519", let wire = Data(base64Encoded: String(fields[2])), wire.count == 51 {
                let hash = Data(SHA256.hash(data: wire)).base64EncodedString().replacingOccurrences(of: "=", with: "")
                return TaskHostKey(line: "\(profile.knownHostToken) ssh-ed25519 \(fields[2])", fingerprint: "SHA256:" + hash)
            }
        }
        throw MonitorError.message("无法读取该主机的 SSH 指纹。请确认 IP、SSH 端口和网络可达。")
    }

    func trust(_ key: TaskHostKey, for profile: SSHProfile) throws {
        try store.prepare()
        let existing = try String(contentsOf: store.knownHosts, encoding: .utf8)
        let sameHost = existing.components(separatedBy: .newlines).filter { $0.split(separator: " ").first.map(String.init) == profile.knownHostToken }
        if !sameHost.isEmpty && !sameHost.contains(key.line) {
            throw MonitorError.message("该主机的 SSH 指纹与已保存记录不同。请先在 Windows 上确认主机密钥；App 不会自动替换。")
        }
        if sameHost.isEmpty {
            try (existing + (existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n") + key.line + "\n").write(to: store.knownHosts, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.knownHosts.path)
        }
    }

    func call(_ profile: SSHProfile, action: String, id: String, submission: TaskSubmission? = nil) async throws -> TaskRemoteResponse {
        try store.prepare()
        if !profile.keyPath.isEmpty && !FileManager.default.isReadableFile(atPath: profile.keyPath) {
            throw MonitorError.message("SSH 私钥文件不可读，请重新选择私钥。")
        }
        guard let resource = Bundle.main.url(forResource: "TaskProtocol", withExtension: "ps1") else {
            throw MonitorError.message("安装包缺少远程任务脚本。")
        }
        let input = try TaskWire.request(action: action, id: id, submission: submission, protocolScript: String(contentsOf: resource, encoding: .utf8))
        var args = try profile.arguments(knownHosts: store.knownHosts)
        args.append(TaskWire.bootstrapCommand)
        let result = try await TaskProcess.run(executable: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: args, input: input, timeout: action == "run" ? nil : 20)
        if result.code == 255 {
            let detail: String
            if result.text.contains("Host key verification failed") || result.text.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
                detail = "SSH 主机尚未验证或指纹发生变化，请先点击“验证主机指纹”。"
            } else if result.text.contains("Permission denied") {
                detail = "SSH 密钥认证失败。请核对 \(profile.user) 账号和私钥；加密私钥需先用 ssh-add 加入系统密钥代理。"
            } else { detail = String(result.text.suffix(2000)) }
            throw MonitorError.message(detail)
        }
        return try TaskWire.decode(Data(result.text.utf8))
    }
}
