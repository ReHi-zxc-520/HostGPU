import Foundation
setbuf(stdout, nil)

func require(_ condition: @autoclosure () -> Bool, _ text: String) {
    if !condition() { fatalError(text) }
}

Task {
    do {
        let store = TaskStore(root: MonitorPaths.standard.root)
        let archive = try store.load()
        guard CommandLine.arguments.count == 2,
              let profile = archive.profiles.first(where: { $0.id == CommandLine.arguments[1] }) else {
            throw MonitorError.message("Pass the ID of a saved Windows SSH profile for this live test.")
        }
        let client = TaskSSHClient(store: store)
        guard client.isTrusted(profile) else { throw MonitorError.message("Verify the host key in HostGPU before running the live test.") }
        let check = try await client.call(profile, action: "check", id: UUID().uuidString)
        require(check.state == "checked", "Windows SSH/environment check")
        print("PASS real Windows SSH/GPU environment: \(check.stdout ?? "")")

        let id = UUID().uuidString
        let script = Data("print('中文脚本传输成功')".utf8)
        let spec = TaskSubmission(command: "1..3 | ForEach-Object { [Console]::WriteLine(\"中文日志 $_\"); Start-Sleep -Seconds 1 }; [Console]::WriteLine([IO.File]::ReadAllText($env:HOSTGPU_SCRIPT))", workingDirectory: "", scriptData: script)
        async let started = client.call(profile, action: "run", id: id, submission: spec)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let during = try await client.call(profile, action: "status", id: id)
        require(["starting","running","completed"].contains(during.state), "Poll a real task")
        let completed = try await started
        require(completed.state == "completed" && completed.exitCode == 0, "Real task must finish successfully with exit code zero")
        require(completed.stdout?.contains("中文日志 3") == true && completed.stdout?.contains("中文脚本传输成功") == true, "Chinese logs and uploaded bytes must survive SSH")
        print("PASS real Windows task lifecycle, Unicode log polling and script upload")

        let failed = try await client.call(profile, action: "run", id: UUID().uuidString,
            submission: TaskSubmission(command: "[Console]::Error.WriteLine('expected failure'); exit 7", workingDirectory: "", scriptData: nil))
        require(failed.state == "failed" && failed.exitCode == 7 && failed.stderr?.contains("expected failure") == true, "Preserve remote nonzero exit code and stderr")
        print("PASS real Windows error exit code and stderr")

        let stopID = UUID().uuidString
        async let longTask = client.call(profile, action: "run", id: stopID,
            submission: TaskSubmission(command: "1..45 | ForEach-Object { [Console]::WriteLine(\"stop-test $_\"); Start-Sleep -Seconds 1 }", workingDirectory: "", scriptData: nil))
        var liveOutput = false
        for _ in 0..<4 {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let observed = try await client.call(profile, action: "status", id: stopID)
            if observed.state == "running", observed.stdout?.contains("stop-test ") == true {
                liveOutput = true
                break
            }
        }
        let stop = try await client.call(profile, action: "stop", id: stopID)
        require(["stopping","stopped"].contains(stop.state), "Stop must target this task")
        let stopped = try await longTask
        require(stopped.state == "stopped", "Worker must record stopped, rather than successful or unknown")
        require(liveOutput, "Read partial logs while the task is still running")
        print("PASS real Windows live log polling and cancellation")
        exit(0)
    } catch {
        print("FAIL integration: \(error.localizedDescription)")
        exit(1)
    }
}
dispatchMain()
