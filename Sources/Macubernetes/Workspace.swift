import Darwin
import SwiftUI
import Transport

private final class Worker {
    let process = Process(), input = Pipe()
    let output = Pipe()
    init(_ name: String, _ args: [String]) throws {
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + name)
        process.arguments = args
        if qaMode && name == "kube-engine" {
            guard let home = SelfCheckPaths.sandbox else { throw Failure("无法创建隔离的自检目录") }
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["KUBECONFIG"] = home.appendingPathComponent(".kube/config").path
            process.environment = env
        }
        process.standardInput = input
        process.standardOutput = name == "kube-lab" ? output : FileHandle.nullDevice
        process.standardError = qaMode ? FileHandle.standardError : FileHandle.nullDevice
        try process.run()
    }
    func send(_ line: String) throws {
        try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }
    func stop() {
        try? input.fileHandleForWriting.close()
        let p = process
        if p.isRunning { kill(p.processIdentifier, SIGCONT) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published var layout = WorkspaceLayout.decode(
        benchMode ? nil : UserDefaults.standard.data(forKey: WorkspaceLayout.key))
    var orderedInstances: [String] {
        (folders.folders.map { Optional($0.id) } + [nil]).flatMap { folder in
            sessions.filter { folders.folderID(for: $0.id) == folder }.map { $0.id }
        }
    }
    let folders = InstanceFolders()
    var changes = [UUID: ChangeWindow]()
    // There is only one Secret sheet. Never retain its input or a copy of the request.
    weak var secretWriter: OpaqueEditor?
    var needsQuitConfirmation: Bool {
        changes.values.contains { $0.awaitingResult || $0.hasDraft }
            || secretWriter.map { [.sending, .checking, .ambiguous].contains($0.phase) } == true
    }
    var streams = [String: PodStream]()
    var terminals = [UUID: ClusterTerminal]()
    @Published var sessions: [Session] = [] {
        didSet {
            if !changes.isEmpty {
                for item in changes.values { item.validate(sessions) }
            }
            for terminal in terminals.values { terminal.verify(sessions) }
            if !streams.isEmpty {
                for stream in streams.values { stream.verify(sessions) }
            }
        }
    }
    @Published var selection = "tunnel"
    @Published var editing: Profile?
    var inspectObserver: ((Profile, [String]) -> Void)?
    @Published var removal: Profile?
    @Published var demo = DemoMode.normal
    @Published var alertText: String?
    @Published var status = "正在启动本地引擎"
    @Published var labStatus = ""
    @Published var rpc: EngineRPC?
    @Published var labEnabled = true
    private var monitor: Task<Void, Never>?
    private var engine: Worker?, lab: Worker?
    private var epoch = UUID(), labEpoch = UUID(), directory: URL?
    private var subscriptions: [String: Task<Void, Never>] = [:]
    private let storage = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Macubernetes")
    private var canWrite = true
    var index: Int? { sessions.firstIndex { $0.id == selection } }
    var current: Session? { index.map { sessions[$0] } }
    var pid: pid_t? { engine?.process.processIdentifier }

    func start() {
        if !benchMode {
            let file = storage.appendingPathComponent("connections.json")
            if FileManager.default.fileExists(atPath: file.path) {
                do {
                    let configs = try JSONDecoder().decode([Profile].self, from: Data(contentsOf: file))
                    guard Set(configs.map { $0.id }).count == configs.count,
                        configs.allSatisfy({ !$0.demo && UUID(uuidString: $0.id) != nil })
                    else { throw Failure("配置重复") }
                    sessions = configs.map { p in
                        var profile = p
                        profile.trustExec = false
                        profile.execDigest = ""
                        return layout.restoring(Session(profile: profile))
                    }
                    selection = sessions.first?.id ?? "tunnel"
                } catch {
                    canWrite = false
                    alertText = "无法读取 connections.json，已暂停保存以保护原文件。"
                }
            }
            labEnabled = !UserDefaults.standard.bool(forKey: "hideLab")
            if sessions.contains(where: { $0.id == layout.last })
                || (labEnabled && ["direct", "tunnel"].contains(layout.last))
            {
                selection = layout.last
            }
        }
        if labEnabled && !connectionCommand { startLab() }
        supervise()
    }
    func shutdown() {
        if !benchMode && !connectionCommand, canWrite,
            let data = try? layout.encoded(sessions, selection: selection)
        {
            UserDefaults.standard.set(data, forKey: WorkspaceLayout.key)
        }
        labEpoch = UUID()
        lab?.stop()
        lab = nil
        epoch = UUID()
        monitor?.cancel()
        endEngine()
    }
    func toggleLab() {
        labEnabled.toggle()
        if !benchMode { UserDefaults.standard.set(!labEnabled, forKey: "hideLab") }
        if labEnabled {
            startLab()
            return
        }
        labEpoch = UUID()
        for s in sessions where s.profile.demo { subscriptions.removeValue(forKey: s.id)?.cancel() }
        sessions.removeAll { $0.profile.demo }
        if index == nil { selection = sessions.first?.id ?? "" }
        lab?.stop()
        lab = nil
        labStatus = ""
        demo = .normal
    }
    func startLab() {
        let run = UUID()
        labEpoch = run
        labStatus = "正在创建本机实验集群"
        lab?.stop()
        do {
            var args = ["-stdio"]
            if qaMode, let n = ProcessInfo.processInfo.environment["KH_QA_PODS"],
                ["1000", "10000"].contains(n)
            {
                args += ["-pods", n]
            }
            let helper = try Worker("kube-lab", args)
            lab = helper
            let file = helper.output.fileHandleForReading
            Task {
                let result = await Task.detached {
                    var data = Data()
                    while data.count < 32768 {
                        let chunk = file.availableData
                        if chunk.isEmpty { break }
                        data.append(chunk)
                        if let n = data.firstIndex(of: 10) {
                            return try? JSONDecoder().decode(PreviewConfig.self, from: data.prefix(n))
                        }
                    }
                    return nil
                }.value
                guard run == labEpoch else { return }
                guard let c = result else {
                    labStatus = "本机实验环境未能启动"
                    return
                }
                labStatus = ""
                demo = .normal
                let tunnel = Profile(
                    id: "tunnel", name: "Lab Alpha", file: c.kubeconfig, context: "tunnel-lab", ssh: true,
                    sshConfig: c.sshConfig, sshKnownHosts: c.knownHosts, host: "kh-lab", demo: true)
                let direct = Profile(
                    id: "direct", name: "Lab Beta", file: c.kubeconfig, context: "direct-lab", demo: true)
                sessions.removeAll { $0.profile.demo }
                sessions.insert(
                    contentsOf: [
                        Session(profile: tunnel, active: true), Session(profile: direct, active: true),
                    ]
                    .map(layout.restoring),
                    at: 0)
                if index == nil { selection = "tunnel" }
                connect("tunnel")
                connect("direct")
                while run == labEpoch && helper.process.isRunning {
                    try? await Task.sleep(for: .seconds(1))
                }
                if run == labEpoch { labStatus = "本机实验进程已退出" }
            }
        } catch { labStatus = "无法启动本机实验环境" }
    }
    func simulate(_ mode: DemoMode) {
        do {
            guard let lab, lab.process.isRunning else { throw Failure("实验环境已关闭") }
            try lab.send(mode.rawValue)
            demo = mode
            if let i = sessions.firstIndex(where: { $0.id == "tunnel" }) {
                sessions[i].log("LAB", "切换实验条件 · " + mode.title, mode != .normal)
            }
        } catch { labStatus = "实验环境不可用" }
    }

    private func endEngine() {
        for terminal in terminals.values { terminal.finish("本地引擎已断开。请重新打开实例终端。") }
        for stream in streams.values { stream.finish("引擎已断开") }
        for sub in subscriptions.values { sub.cancel() }
        subscriptions = [:]
        rpc?.shutdown()
        rpc = nil
        engine?.stop()
        engine = nil
        if let dir = directory {
            // A stopped engine may still be cleaning its listener.
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("rpc"))
            // Only this worker's private, per-launch directory is eligible.
            // A force-killed engine may leave inactive context files behind.
            Task.detached(priority: .utility) {
                if let entries = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: nil)
                {
                    for item in entries where item.lastPathComponent.hasPrefix("context-") {
                        var st = stat()
                        if lstat(item.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == getuid() {
                            try? FileManager.default.removeItem(at: item)
                        }
                    }
                }
                _ = rmdir(dir.path)
            }
        }
        directory = nil
        for i in sessions.indices where sessions[i].active {
            sessions[i].generation = UUID()
            sessions[i].state = "engine"
            sessions[i].retryDate = nil
            sessions[i].message = "本地引擎离线，正在恢复"
            sessions[i].log("ENGINE", "本地引擎已断开，保留当前快照", true)
        }
    }
    func supervise() {
        monitor?.cancel()
        let run = UUID()
        epoch = run
        endEngine()
        monitor = Task {
            var attempts = 0
            while !Task.isCancelled && epoch == run {
                do {
                    status = "正在启动本地引擎"
                    let dir = URL(fileURLWithPath: "/tmp/kh-" + UUID().uuidString)
                    try FileManager.default.createDirectory(
                        at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    directory = dir
                    let path = dir.appendingPathComponent("rpc").path
                    let helper = try Worker("kube-engine", ["--socket", path])
                    engine = helper
                    let token = UUID().uuidString + UUID().uuidString
                    try helper.send(token)
                    for _ in 0..<150 {
                        if FileManager.default.fileExists(atPath: path) || !helper.process.isRunning { break }
                        try await Task.sleep(for: .milliseconds(30))
                    }
                    guard helper.process.isRunning else { throw Failure("引擎启动失败") }
                    let client = try EngineRPC(path: path, token: token)
                    guard try await client.call("ping", "", timeout: 3) == "pong" else {
                        throw Failure("握手失败")
                    }
                    guard run == epoch else {
                        client.shutdown()
                        return
                    }
                    rpc = client
                    status = ""
                    for id in sessions.filter({ $0.active }).map(\.id) { connect(id) }
                    while helper.process.isRunning {
                        try await Task.sleep(for: .seconds(2))
                        if !helper.process.isRunning { break }
                        _ = try await client.call("ping", "", timeout: 2)
                        attempts = 0
                    }
                } catch {
                    if qaMode { print("Engine supervisor", error) }
                }
                guard !Task.isCancelled && run == epoch else { return }
                endEngine()
                attempts += 1
                status = "引擎已停止，正在重启"
                if attempts >= 5 {
                    status = "引擎多次启动失败，请手动重启"
                    return
                }
                try? await Task.sleep(for: .milliseconds(400 * attempts))
            }
        }
    }

    func connect(_ id: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions.removeValue(forKey: id)?.cancel()
        let generation = UUID()
        sessions[i].generation = generation
        sessions[i].active = true
        sessions[i].retryDate = nil
        sessions[i].state = rpc == nil ? "engine" : "connecting"
        sessions[i].message = "正在建立连接"
        guard let client = rpc else { return }
        let profile = sessions[i].profile
        let baseline = sessions[i].updated == nil ? nil : sessions[i].snapshot
        subscriptions[id] = Task.detached { [weak self] in
            var previous = baseline
            let payload: String
            do {
                payload = try await profile.runtimePayload()
                try Task.checkCancellation()
            } catch {
                if !Task.isCancelled {
                    let failure = Event(
                        state: "blocked", stage: "config", message: error.localizedDescription, retry: 0,
                        pods: nil,
                        server: "", version: "")
                    await self?.accept(id, generation, failure)
                }
                return
            }
            do {
                for try await line in client.subscribe(payload) {
                    try Task.checkCancellation()
                    let e = try JSONDecoder().decode(Event.self, from: Data(line.utf8))
                    let next = e.pods.map { PodSnapshot($0, previous: previous) }
                    try Task.checkCancellation()
                    await self?.accept(id, generation, e, prepared: next)
                    if let next { previous = next }
                    if e.state == "blocked" { return }
                }
            } catch { if qaMode && !Task.isCancelled { print("Subscription", id, error) } }
            if !Task.isCancelled { await self?.lost(id, generation) }
        }
    }
    private func accept(_ id: String, _ generation: UUID, _ e: Event, prepared: PodSnapshot? = nil) {
        guard let i = sessions.firstIndex(where: { $0.id == id && $0.generation == generation }) else {
            return
        }
        if qaMode && sessions[i].state != e.state { print(id, e.state, e.stage, e.message) }
        sessions[i].apply(e, prepared: prepared)
        if e.state == "blocked" { sessions[i].active = false }
    }
    private func lost(_ id: String, _ generation: UUID) {
        guard let i = sessions.firstIndex(where: { $0.id == id && $0.generation == generation }) else {
            return
        }
        sessions[i].state = "retrying"
        sessions[i].message = "订阅中断，正在重新连接"
        sessions[i].log("RPC", sessions[i].message, true)
        Task {
            try? await Task.sleep(for: .seconds(2))
            if sessions.contains(where: { $0.id == id && $0.generation == generation && $0.active }) {
                connect(id)
            }
        }
    }
    func pause(_ id: String) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions.removeValue(forKey: id)?.cancel()
        sessions[i].generation = UUID()
        sessions[i].active = false
        sessions[i].state = "paused"
        sessions[i].retryDate = nil
        sessions[i].message = "已暂停连接"
        sessions[i].log("LOCAL", "手动断开")
    }
    private func persist(_ proposed: [Session]) throws {
        guard canWrite else { throw Failure("请先修复 connections.json") }
        guard !benchMode else { return }
        let fs = FileManager.default
        try fs.createDirectory(
            at: storage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Recheck every record here, even when saving via a non-UI caller or
        // rewriting the remaining records after removing another connection.
        let records = try proposed.filter { !$0.profile.demo }.map { s in
            var p = s.profile
            p.trustExec = false
            p.execDigest = ""
            try p.validateMetadata()
            return p
        }
        let path = storage.appendingPathComponent("connections.json")
        try Self.replaceMetadata(JSONEncoder().encode(records), at: path)
    }

    // Do not report failure after committing the new vault reference. The caller
    // rolls back the new encrypted file on any thrown error.
    static func replaceMetadata(_ data: Data, at path: URL) throws {
        let tmp = path.deletingLastPathComponent().appendingPathComponent(".connections-" + UUID().uuidString)
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("无法创建本地连接记录。") }
        defer { _ = unlink(tmp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(tmp.path, path.path) == 0 else { throw Failure("无法更新本地连接记录。") }
    }
    func saveDraft(_ profile: Profile, contents: String) async throws {
        try profile.validateMetadata()
        var next = profile
        let old = sessions.first(where: { $0.id == profile.id })?.profile.managedID
        guard !profile.demo, !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            contents.utf8.count <= Profile.kubeconfigLimit
        else {
            throw Failure("请导入或粘贴有效的 kubeconfig。")
        }
        let newID = try await ConfigVault.shared.write(contents)
        next.file = "managed://" + newID
        do {
            try Task.checkCancellation()
            try save(next)
        } catch {
            try? await ConfigVault.shared.remove(newID)
            throw error
        }
        if let old, old != next.managedID { purgeIfUnused(old) }
    }
    private func purgeIfUnused(_ id: String) {
        guard !sessions.contains(where: { $0.profile.managedID == id }) else { return }
        Task {
            do { try await ConfigVault.shared.remove(id) } catch { alertText = "本地连接已更新，但旧的加密副本未能移除。" }
        }
    }
    private func save(_ profile: Profile) throws {
        guard !profile.demo else { return }
        var next = sessions
        if let i = next.firstIndex(where: { $0.id == profile.id }) {
            next[i] = Session(profile: profile)
        } else {
            next.append(Session(profile: profile))
        }
        try persist(next)
        sessions = next
        selection = profile.id
        editing = nil
        connect(profile.id)
    }
    func remove(_ profile: Profile) {
        guard !profile.demo else { return }
        let next = sessions.filter { $0.id != profile.id }
        do { try persist(next) } catch {
            alertText = error.localizedDescription
            return
        }
        subscriptions.removeValue(forKey: profile.id)?.cancel()
        sessions = next
        folders.move(profile.id, to: nil)
        if let id = profile.managedID { purgeIfUnused(id) }
        if index == nil { selection = next.first?.id ?? "" }
    }
}
