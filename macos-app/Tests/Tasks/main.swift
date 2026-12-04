import Foundation

func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    if !value() { fatalError(message) }
}
func rejected(_ profile: SSHProfile) {
    do { try profile.validate(); fatalError("Unsafe SSH profile accepted") } catch {}
}
let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostgpu-task-test-" + UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let profile = SSHProfile(name: "测试主机", host: "192.0.2.10", user: "gpuuser", port: 22, keyPath: "")
try profile.validate()
for host in ["-oProxyCommand=bad", "server; whoami", "http://server", "user@server", "server:22", "999.1.1.1"] {
    var bad = profile; bad.host = host; rejected(bad)
}
var badUser = profile; badUser.user = "gpuuser; whoami"; rejected(badUser)
var badPort = profile; badPort.port = 0; rejected(badPort)
var ipv6 = profile; ipv6.host = "fd7a:115c:a1e0::1"; try ipv6.validate()
let args = try profile.arguments(knownHosts: root.appendingPathComponent("known hosts"))
expect(args.contains("StrictHostKeyChecking=yes"), "Never bypass host verification")
expect(args.contains("BatchMode=yes") && args.contains("gpuuser"), "Use noninteractive key authentication")
expect(args.last == "192.0.2.10", "Host must be one separate process argument")
let spec = TaskSubmission(command: "Write-Output '中文'; python -u train.py", workingDirectory: #"C:\项目\模型"#, scriptData: Data("print('中文')".utf8))
let request = try TaskWire.request(action: "run", id: UUID().uuidString, submission: spec, protocolScript: "param($Payload)\n'hello'")
let decoded = try JSONSerialization.jsonObject(with: request) as! [String: Any]
let payload = decoded["payload"] as! [String: Any]
expect(payload["command"] as? String == spec.command, "Commands must be JSON data, not shell quoting")
expect(Data(base64Encoded: payload["scriptBase64"] as! String) == spec.scriptData, "Unicode Python files must round-trip")
let encoded = TaskWire.bootstrapCommand.split(separator: " ").last!
let bootstrap = String(data: Data(base64Encoded: String(encoded))!, encoding: .utf16LittleEndian)!
expect(bootstrap.contains("ReadLine()") && request.last == 10 && !request.dropLast().contains(10), "Windows must receive one complete stdin record without waiting for SSH EOF")
let replyJSON = Data("{\"state\":\"failed\",\"exitCode\":7,\"stdout\":\"训练失败\",\"stderr\":\"error\"}".utf8)
let response = try TaskWire.decode(Data(("noise\nHOSTGPU_JSON:" + replyJSON.base64EncodedString() + "\n").utf8))
expect(response.state == "failed" && response.exitCode == 7, "Keep actual remote exit status")
expect(response.stdout == "训练失败", "ASCII-framed UTF-8 replies must survive Windows default-shell code pages")
do { _ = try TaskWire.decode(Data("not a response".utf8)); fatalError("Malformed response accepted") } catch {}
let store = TaskStore(root: root)
var archive = TaskArchive()
archive.profiles = [profile]
archive.jobs = [TaskRecord(profile: profile, submission: spec)]
try store.save(archive)
let loaded = try store.load()
expect(loaded.jobs.first?.profile.host == profile.host, "Task history must retain its original connection, independent of profile edits")
expect(loaded.jobs.first?.submission.scriptData == nil, "Uploaded script contents must not accumulate in local history")
let mode = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as! NSNumber
expect(mode.intValue & 0o777 == 0o600, "Task metadata must stay private")
print("PASS SSH validation, strict host checks, Unicode transport and durable history")

Task {
    do {
        let output = try await TaskProcess.run(executable: URL(fileURLWithPath: "/usr/bin/printf"), arguments: ["hello"], timeout: 2)
        expect(output.text == "hello" && output.code == 0, "Read real child process output")
        do {
            _ = try await TaskProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.15)
            fatalError("A hung SSH command must time out")
        } catch {}
        print("PASS real process output and timeout")
        exit(0)
    } catch { fatalError("Process test failed: \(error)") }
}
dispatchMain()
