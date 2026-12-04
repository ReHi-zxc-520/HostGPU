import AppKit
import UniformTypeIdentifiers

@MainActor final class TasksWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let store: TaskStore
    private var archive = TaskArchive()
    private var storageError: String?
    private var editingID: String?
    private var selectedScript: URL?
    private var timer: Timer?
    private var polling = false
    private var connectionBusy = false
    private var transports = Set<String>()
    private var stopRequests = [String: Task<Bool, Never>]()
    private var stoppingForQuit = false
    private let profiles = NSPopUpButton()
    private let templates = NSPopUpButton()
    private let nameField = NSTextField(string: "")
    private let hostField = NSTextField(string: "")
    private let userField = NSTextField(string: "")
    private let portField = NSTextField(string: "22")
    private let keyField = NSTextField(string: "")
    private let directoryField = NSTextField(string: "")
    private let scriptLabel = NSTextField(labelWithString: "未附加脚本")
    private let message = NSTextField(wrappingLabelWithString: "选择主机，验证 SSH 指纹并检测连接，再运行任务。")
    private let command = NSTextView()
    private let logs = NSTextView()
    private let table = NSTableView()
    private var runButton: NSButton!
    private var stopButton: NSButton!
    private var saveButton: NSButton!
    private var refreshButton: NSButton!
    private var checkButton: NSButton!
    private var verifyButton: NSButton!
    private var client: TaskSSHClient { TaskSSHClient(store: store) }
    var hasActiveJobs: Bool { !transports.isEmpty || !stopRequests.isEmpty }

    init(root: URL) {
        store = TaskStore(root: root)
        super.init(window: NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false))
        do {
            archive = try store.load()
            for i in archive.jobs.indices where archive.jobs[i].isActive { archive.jobs[i].state = "unknown" }
        } catch { storageError = "任务配置读取失败，未覆盖原文件：\(error.localizedDescription)" }
        window?.title = "HostGPU · 远程任务"
        window?.minSize = NSSize(width: 900, height: 740)
        window?.isReleasedWhenClosed = false
        window?.delegate = self
        buildUI()
        rebuildProfiles()
        if let first = archive.profiles.first { loadProfile(first) }
        table.reloadData()
        if let storageError { setMessage(storageError, error: true) }
        updateButtons()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func present(appearance: NSAppearance?) {
        window?.appearance = appearance
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshSelected(automatic: true) }
        }
        if table.selectedRow < 0 && !archive.jobs.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
    }
    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil }

    private func buildUI() {
        let body = NSStackView()
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 9
        body.translatesAutoresizingMaskIntoConstraints = false
        window!.contentView!.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: window!.contentView!.topAnchor, constant: 16),
            body.bottomAnchor.constraint(equalTo: window!.contentView!.bottomAnchor, constant: -16),
            body.leadingAnchor.constraint(equalTo: window!.contentView!.leadingAnchor, constant: 18),
            body.trailingAnchor.constraint(equalTo: window!.contentView!.trailingAnchor, constant: -18)
        ])
        func add(_ view: NSView) { body.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        let heading = label("Windows 远程任务", size: 20, weight: .semibold)
        add(heading)
        add(label("在目标主机执行命令或 Python 脚本 · 日志每 3 秒刷新 · 监控暂停状态独立保留", size: 12))
        profiles.target = self; profiles.action = #selector(profileChanged)
        profiles.setAccessibilityLabel("任务主机")
        profiles.widthAnchor.constraint(equalToConstant: 220).isActive = true
        saveButton = button("保存主机", #selector(saveProfile))
        add(row([label("主机"), profiles, button("新增主机", #selector(newProfile)), saveButton, spacer()]))
        for (field, title) in [(nameField,"主机名称"),(hostField,"SSH 地址"),(userField,"SSH 用户名"),(portField,"SSH 端口"),(keyField,"SSH 私钥路径"),(directoryField,"远端工作目录")] {
            field.setAccessibilityLabel(title)
            field.font = .systemFont(ofSize: 12)
        }
        nameField.placeholderString = "名称"; hostField.placeholderString = "IP / 域名 / VPN 地址"
        nameField.widthAnchor.constraint(equalToConstant: 170).isActive = true
        hostField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        portField.widthAnchor.constraint(equalToConstant: 55).isActive = true
        userField.widthAnchor.constraint(equalToConstant: 110).isActive = true
        add(row([label("名称"), nameField, label("地址"), hostField, label("端口"), portField, label("用户"), userField]))
        keyField.isEditable = false; keyField.placeholderString = "未选择：使用系统默认密钥 / ssh-agent"
        add(row([label("私钥"), keyField, button("选择私钥…", #selector(chooseKey)), button("使用默认", #selector(defaultKey))]))
        directoryField.placeholderString = #"例如 D:\projects\demo；留空使用远端用户目录"#
        add(row([label("远端工作目录"), directoryField]))
        templates.addItems(withTitles: ["自定义命令", "查看 GPU 信息", "CUDA 快速验证（仅需驱动）", "CUDA 示例（10 秒，需 PyTorch）"])
        templates.target = self; templates.action = #selector(templateChanged)
        templates.setAccessibilityLabel("任务模板")
        scriptLabel.font = .systemFont(ofSize: 11); scriptLabel.lineBreakMode = .byTruncatingMiddle
        add(row([templates, button("附加本地 .py…", #selector(chooseScript)), button("移除脚本", #selector(clearScript)), scriptLabel, spacer()]))
        command.string = "nvidia-smi"
        command.setAccessibilityLabel("运行命令")
        let editor = textArea(command, editable: true)
        editor.heightAnchor.constraint(equalToConstant: 82).isActive = true
        add(editor)
        runButton = button("运行任务", #selector(runTask)); runButton.bezelColor = NSColor(calibratedRed: 0.2, green: 0.48, blue: 0.4, alpha: 1)
        stopButton = button("停止所选任务", #selector(stopTask))
        refreshButton = button("刷新任务状态", #selector(refreshTask))
        verifyButton = button("验证主机指纹…", #selector(verifyHost))
        checkButton = button("检测 SSH / GPU", #selector(checkConnection))
        add(row([runButton, stopButton, refreshButton, spacer(), verifyButton, checkButton]))
        message.font = .systemFont(ofSize: 12); message.isSelectable = true
        message.heightAnchor.constraint(equalToConstant: 42).isActive = true
        add(message)
        for (id,title,width) in [("time","提交时间",140.0),("host","主机",180.0),("state","状态",150.0),("command","命令 / 脚本",440.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width
            table.addTableColumn(column)
        }
        table.delegate = self; table.dataSource = self; table.rowHeight = 25
        table.allowsMultipleSelection = false; table.setAccessibilityLabel("任务历史")
        let history = NSScrollView(); history.documentView = table; history.hasVerticalScroller = true; history.borderType = .bezelBorder
        history.heightAnchor.constraint(equalToConstant: 128).isActive = true
        add(history)
        add(label("任务日志（末尾 150 行 / 每路最多 32K 字符，完整日志保存在 Windows 任务目录）", size: 11))
        logs.setAccessibilityLabel("任务日志")
        let output = textArea(logs, editable: false)
        output.heightAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        output.setContentHuggingPriority(.defaultLow, for: .vertical)
        add(output)
        add(label("附加脚本在命令中用 $env:HOSTGPU_SCRIPT 引用。运行期间请保持 App 与 SSH 连接；关闭此窗口不会停止任务。", size: 11))
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .horizontal; stack.spacing = 8; stack.alignment = .centerY
        return stack
    }
    private func spacer() -> NSView { let view = NSView(); view.setContentHuggingPriority(.defaultLow, for: .horizontal); return view }
    private func label(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(labelWithString: text); field.font = .systemFont(ofSize: size, weight: weight); return field
    }
    private func button(_ title: String, _ action: Selector) -> NSButton {
        let result = NSButton(title: title, target: self, action: action); result.bezelStyle = .rounded; return result
    }
    private func textArea(_ text: NSTextView, editable: Bool) -> NSScrollView {
        text.isEditable = editable; text.isRichText = false; text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false; text.isAutomaticSpellingCorrectionEnabled = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.textContainerInset = NSSize(width: 8, height: 7)
        text.autoresizingMask = [.width]; text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.textColor = .textColor; text.backgroundColor = .textBackgroundColor
        let scroll = NSScrollView(); scroll.documentView = text; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        return scroll
    }
    private func setMessage(_ text: String, error: Bool = false) { message.stringValue = text; message.textColor = error ? .systemOrange : .secondaryLabelColor }
    private func persist() -> Bool {
        guard storageError == nil else { return false }
        do { try store.save(archive); return true }
        catch { setMessage("保存失败：\(error.localizedDescription)", error: true); return false }
    }
    private func currentProfile() throws -> SSHProfile {
        guard let port = Int(portField.stringValue) else { throw MonitorError.message("SSH 端口必须是数字。") }
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        var value = SSHProfile(name: nameField.stringValue, host: normalized,
            user: userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), port: port, keyPath: keyField.stringValue)
        if value.name.isEmpty { value.name = value.host }
        if let editingID { value.id = editingID }
        try value.validate(); return value
    }
    private func rebuildProfiles() {
        profiles.removeAllItems()
        if archive.profiles.isEmpty { profiles.addItem(withTitle: "尚未保存主机") }
        else { profiles.addItems(withTitles: archive.profiles.map(\.name)) }
        if let index = archive.profiles.firstIndex(where: { $0.id == editingID }) { profiles.selectItem(at: index) }
    }
    private func loadProfile(_ value: SSHProfile) {
        editingID = value.id; nameField.stringValue = value.name; hostField.stringValue = value.host
        userField.stringValue = value.user; portField.stringValue = String(value.port); keyField.stringValue = value.keyPath
    }
    @objc private func profileChanged() {
        guard archive.profiles.indices.contains(profiles.indexOfSelectedItem) else { return }
        loadProfile(archive.profiles[profiles.indexOfSelectedItem])
    }
    @objc private func newProfile() {
        editingID = nil; nameField.stringValue = ""; hostField.stringValue = ""; userField.stringValue = ""; portField.stringValue = "22"; keyField.stringValue = ""
        window?.makeFirstResponder(hostField)
    }
    @objc private func saveProfile() {
        do {
            let value = try currentProfile()
            if let index = archive.profiles.firstIndex(where: { $0.id == value.id }) { archive.profiles[index] = value }
            else { archive.profiles.append(value) }
            editingID = value.id
            if persist() { rebuildProfiles(); setMessage("主机配置已保存。私钥内容不会写入任务历史或安装包。") }
        } catch { setMessage(error.localizedDescription, error: true) }
    }
    @objc private func chooseKey() {
        let picker = NSOpenPanel(); picker.canChooseDirectories = false; picker.allowsMultipleSelection = false
        picker.message = "选择 SSH 私钥。App 将复制到本机私有目录（仅当前用户可读）。"
        picker.beginSheetModal(for: window!) { [weak self] response in
            guard response == .OK, let source = picker.url, let self else { return }
            do { self.keyField.stringValue = try self.store.importKey(source); self.setMessage("私钥已导入，点击“保存主机”保留配置。") }
            catch { self.setMessage(error.localizedDescription, error: true) }
        }
    }
    @objc private func defaultKey() { keyField.stringValue = ""; setMessage("使用系统默认 SSH 密钥或 ssh-agent；不使用空密码登录。") }
    @objc private func chooseScript() {
        let picker = NSOpenPanel(); picker.allowedContentTypes = [UTType(filenameExtension: "py") ?? .plainText]
        picker.beginSheetModal(for: window!) { [weak self] response in
            guard response == .OK, let url = picker.url, let self else { return }
            self.selectedScript = url; self.scriptLabel.stringValue = url.lastPathComponent
            self.templates.selectItem(at: 0); self.command.string = "python -u \"$env:HOSTGPU_SCRIPT\""
        }
    }
    @objc private func clearScript() { selectedScript = nil; scriptLabel.stringValue = "未附加脚本" }
    @objc private func templateChanged() {
        clearScript()
        if templates.indexOfSelectedItem == 1 { command.string = "nvidia-smi" }
        if templates.indexOfSelectedItem == 2 {
            do {
                guard let url = Bundle.main.url(forResource: "CUDAQuickCheck", withExtension: "ps1") else {
                    throw MonitorError.message("安装包缺少 CUDA 快速验证示例。")
                }
                command.string = try String(contentsOf: url, encoding: .utf8)
                setMessage("此示例通过 NVIDIA 驱动计算 0 到 15 的平方，并核对结果。点击运行才会执行。")
            } catch { command.string = ""; setMessage(error.localizedDescription, error: true) }
        }
        if templates.indexOfSelectedItem == 3 {
            selectedScript = Bundle.main.url(forResource: "GPUExample", withExtension: "py")
            scriptLabel.stringValue = "CUDA 矩阵计算示例 · 10 秒"
            command.string = "python -u \"$env:HOSTGPU_SCRIPT\""
            setMessage("此示例会使用远端 CUDA GPU 计算 10 秒，需要所选 Python 已安装 CUDA 版 PyTorch。点击运行才会执行。")
        }
    }
    @objc private func verifyHost() {
        guard !connectionBusy else { return }
        do {
            let profile = try currentProfile(); connectionBusy = true; updateButtons(); setMessage("正在读取 \(profile.host):\(profile.port) 的 SSH 指纹…")
            Task { @MainActor in
                defer { self.connectionBusy = false; self.updateButtons() }
                do {
                    let key = try await self.client.hostKey(profile)
                    let alert = NSAlert(); alert.messageText = "确认 SSH 主机身份"
                    alert.informativeText = "\(profile.host):\(profile.port)\nED25519 \(key.fingerprint)\n\n请与目标 Windows 的主机公钥指纹核对。保存后，每次连接都会校验此指纹。"
                    alert.addButton(withTitle: "信任此指纹"); alert.addButton(withTitle: "取消")
                    alert.beginSheetModal(for: self.window!) { response in
                        if response == .alertFirstButtonReturn {
                            do { try self.client.trust(key, for: profile); self.setMessage("主机指纹已保存，可以检测连接。") }
                            catch { self.setMessage(error.localizedDescription, error: true) }
                        }
                    }
                } catch { self.setMessage(error.localizedDescription, error: true) }
            }
        } catch { setMessage(error.localizedDescription, error: true) }
    }
    @objc private func checkConnection() {
        guard !connectionBusy else { return }
        do {
            let profile = try currentProfile()
            guard client.isTrusted(profile) else { setMessage("请先验证并保存该主机的 SSH 指纹。", error: true); return }
            connectionBusy = true; updateButtons(); setMessage("正在检测 Windows SSH 与 NVIDIA 环境…")
            Task { @MainActor in
                defer { self.connectionBusy = false; self.updateButtons() }
                do {
                    let result = try await self.client.call(profile, action: "check", id: UUID().uuidString)
                    self.setMessage(result.message ?? "SSH 连接成功。")
                    self.logs.string = result.stdout ?? ""
                } catch { self.setMessage(error.localizedDescription, error: true) }
            }
        } catch { setMessage(error.localizedDescription, error: true) }
    }
    @objc private func runTask() {
        guard storageError == nil, !stoppingForQuit else { return }
        do {
            let profile = try currentProfile()
            guard client.isTrusted(profile) else { setMessage("请先验证该主机的 SSH 指纹，再运行任务。", error: true); return }
            let data = try selectedScript.map { url -> Data in
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 5 * 1024 * 1024 else { throw MonitorError.message("Python 脚本超过 5 MB。") }
                return try Data(contentsOf: url)
            }
            let submission = TaskSubmission(command: command.string, workingDirectory: directoryField.stringValue, scriptData: data, scriptName: selectedScript?.lastPathComponent)
            try submission.validate()
            let job = TaskRecord(profile: profile, submission: submission)
            archive.jobs.insert(job, at: 0)
            guard persist() else { archive.jobs.removeFirst(); return }
            transports.insert(job.id)
            table.reloadData(); table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            setMessage("正在提交任务；命令在 \(profile.name) 上执行。请保持 App 运行。")
            updateButtons()
            Task { @MainActor in
                defer { self.transports.remove(job.id); self.updateButtons() }
                do { self.apply(try await self.client.call(profile, action: "run", id: job.id, submission: submission), to: job.id) }
                catch { self.markUnknown(job.id, error.localizedDescription) }
            }
        } catch { setMessage(error.localizedDescription, error: true) }
    }
    private var selectedJob: TaskRecord? { archive.jobs.indices.contains(table.selectedRow) ? archive.jobs[table.selectedRow] : nil }
    @objc private func refreshTask() { Task { await refreshSelected(automatic: false) } }
    private func refreshSelected(automatic: Bool) async {
        guard !polling, let job = selectedJob, stopRequests[job.id] == nil, !automatic || job.isActive else { return }
        polling = true; defer { polling = false }
        do { apply(try await client.call(job.profile, action: "status", id: job.id), to: job.id) }
        catch { markUnknown(job.id, error.localizedDescription) }
    }
    @objc private func stopTask() {
        guard let job = selectedJob, job.isActive else { return }
        setMessage("正在停止 \(job.profile.name) 上的所选任务进程树…")
        _ = requestStop(job)
    }
    private func requestStop(_ job: TaskRecord) -> Task<Bool, Never> {
        if let pending = stopRequests[job.id] { return pending }
        let request = Task {
            defer { stopRequests.removeValue(forKey: job.id); updateButtons() }
            return await confirmStop(job)
        }
        stopRequests[job.id] = request
        updateButtons()
        return request
    }
    private func hasFinished(_ id: String) -> Bool {
        guard let job = archive.jobs.first(where: { $0.id == id }) else { return false }
        return ["completed", "failed", "stopped", "interrupted"].contains(job.state)
    }
    private func confirmStop(_ job: TaskRecord) async -> Bool {
        // Each SSH call already has a bounded timeout. Limit the window for issuing retries too.
        let lastRequestStart = ProcessInfo.processInfo.systemUptime + 20
        var action = "stop"
        var detail = ""
        repeat {
            if hasFinished(job.id) { return true }
            do {
                let response = try await client.call(job.profile, action: action, id: job.id)
                apply(response, to: job.id)
                if hasFinished(job.id) { return true }
                if response.state == "missing" && !transports.contains(job.id) {
                    detail = "远端未找到任务记录。"
                    break
                }
                // The worker may still be creating the job directory on the first stop.
                action = response.state == "stopping" ? "status" : "stop"
            } catch {
                detail = error.localizedDescription
                action = "status"
            }
            if hasFinished(job.id) { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } while ProcessInfo.processInfo.systemUptime < lastRequestStart
        if hasFinished(job.id) { return true }
        markUnknown(job.id, "尚未确认停止，请刷新远端状态。 " + detail)
        return false
    }
    func stopAll() async -> Bool {
        stoppingForQuit = true
        updateButtons()
        defer { stoppingForQuit = false; updateButtons() }
        let jobs = archive.jobs.filter { transports.contains($0.id) || stopRequests[$0.id] != nil }
        let requests = jobs.map { ($0.id, requestStop($0)) }
        var firstFailure: String?
        for (id, request) in requests {
            let confirmed = await request.value
            if !confirmed, firstFailure == nil { firstFailure = id }
        }
        if let firstFailure, let index = archive.jobs.firstIndex(where: { $0.id == firstFailure }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            renderSelected()
        }
        return firstFailure == nil
    }
    func prepareDisconnect() {
        for i in archive.jobs.indices where archive.jobs[i].isActive {
            let id = archive.jobs[i].id
            if transports.contains(id) || stopRequests[id] != nil {
                archive.jobs[i].state = "unknown"
                archive.jobs[i].note = "App 已断开连接，请刷新远端状态确认。"
            }
        }
        _ = persist()
    }
    private func apply(_ response: TaskRemoteResponse, to id: String) {
        guard let i = archive.jobs.firstIndex(where: { $0.id == id }) else { return }
        // Status and stop can finish after the original SSH run already delivered its final result.
        if hasFinished(id), response.state != archive.jobs[i].state { return }
        if response.state == "missing", transports.contains(id) { return }
        archive.jobs[i].state = response.state; archive.jobs[i].exitCode = response.exitCode
        archive.jobs[i].log = (response.stdout ?? "") + ((response.stderr?.isEmpty == false) ? "\n\n[stderr]\n" + response.stderr! : "")
        archive.jobs[i].note = response.message ?? ""
        archive.jobs[i].submission.scriptData = nil
        _ = persist()
        refreshJobRow(i)
    }
    private func markUnknown(_ id: String, _ note: String) {
        // Ignore both the stale state and its transport error after a confirmed result.
        guard !hasFinished(id), let i = archive.jobs.firstIndex(where: { $0.id == id }) else { return }
        if archive.jobs[i].isActive { archive.jobs[i].state = "unknown" }
        archive.jobs[i].note = note
        _ = persist()
        refreshJobRow(i)
    }
    private func refreshJobRow(_ index: Int) {
        let selected = table.selectedRow
        table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        if selected >= 0 && table.selectedRow != selected {
            table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        }
        if selected == index { renderSelected() }
        updateButtons()
    }
    private func renderSelected() {
        guard let job = selectedJob else { return }
        let oldLength = logs.string.utf16.count
        logs.string = job.log
        if logs.string.utf16.count != oldLength { logs.scrollToEndOfDocument(nil) }
        let exit = job.exitCode.map { " · 退出码 \($0)" } ?? ""
        setMessage("\(job.profile.name) · \(job.statusLabel)\(exit)\n\(job.note)", error: ["failed","unknown","interrupted"].contains(job.state))
    }
    private func updateButtons() {
        runButton.isEnabled = storageError == nil && !connectionBusy && !stoppingForQuit
        saveButton.isEnabled = storageError == nil
        let stopping = selectedJob.map { stopRequests[$0.id] != nil } ?? false
        stopButton.isEnabled = selectedJob?.isActive == true && !stopping
        refreshButton.isEnabled = selectedJob != nil && !stopping
        checkButton.isEnabled = !connectionBusy
        verifyButton.isEnabled = !connectionBusy
    }
    func numberOfRows(in tableView: NSTableView) -> Int { archive.jobs.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard archive.jobs.indices.contains(row) else { return nil }
        let job = archive.jobs[row]
        let text: String
        switch tableColumn?.identifier.rawValue {
        case "time": text = job.created.formatted(date: .abbreviated, time: .shortened)
        case "host": text = job.profile.name
        case "state": text = job.statusLabel
        default: text = job.submission.scriptName ?? job.submission.command.replacingOccurrences(of: "\n", with: " ")
        }
        let field = label(text, size: 11); field.lineBreakMode = .byTruncatingTail; field.toolTip = text
        return field
    }
    func tableViewSelectionDidChange(_ notification: Notification) { renderSelected(); updateButtons() }
}
