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
    static let customResourcePinsKey = "Macubernetes.customResourcePins.v1"
    @Published private(set) var customResourcePins =
        appPreferences.dictionary(forKey: Workspace.customResourcePinsKey) as? [String: [String]] ?? [:]
    {
        didSet { appPreferences.set(customResourcePins, forKey: Self.customResourcePinsKey) }
    }
    private static let pinKindsKey = "Macubernetes.customResourcePinKinds.v1"
    private var pinKinds =
        appPreferences.dictionary(forKey: Workspace.pinKindsKey) as? [String: [String: String]] ?? [:]
    {
        didSet { appPreferences.set(pinKinds, forKey: Self.pinKindsKey) }
    }
    @Published var changes = [UUID: ChangeWindow]()
    // Keep an outstanding Secret result when its row leaves the workbench.
    // The editor clears the input before submitting and releases this reference when resolved.
    @Published var secretWriter: OpaqueEditor?
    var needsQuitConfirmation: Bool {
        changes.values.contains { $0.awaitingResult || $0.hasDraft }
            || secretWriter?.awaitingResult == true
    }
    var streams = [String: PodStream]()
    var terminals = [UUID: ClusterTerminal]()
    let nodeSSH = NodeSSHSettings()
    var nodeTerminals = [UUID: NodeTerminal]()
    @Published var sessions: [Session] = [] {
        didSet {
            for session in sessions where session.state == "blocked" && !session.active {
                subscriptions.removeValue(forKey: session.id)?.cancel()
            }
            secretWriter?.validate()
            if !changes.isEmpty {
                for item in changes.values { item.validate(sessions) }
                for item in detachedInlineChanges where !item.awaitingResult { item.closeNow() }
            }
            for terminal in terminals.values { terminal.verify(sessions) }
            for terminal in nodeTerminals.values { terminal.verify(sessions) }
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
    @Published var labEnabled = benchMode || (UserDefaults.standard.object(forKey: "hideLab") as? Bool) == false
    private var monitor: Task<Void, Never>?
    private var engine: Worker?, lab: Worker?
    private var epoch = UUID(), labEpoch = UUID(), directory: URL?
    private var subscriptions: [String: Task<Void, Never>] = [:]
    private var subscriptionSequence: UInt64 = 0
    private var connectionStore: ConnectionStore? = {
        if qaMode {
            return SelfCheckPaths.sandbox.map { ConnectionStore(directory: $0.appendingPathComponent("Profiles")) }
        }
        guard !benchMode else { return nil }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ConnectionStore(directory: base.appendingPathComponent("Macubernetes"))
    }()
    private var canWrite = true
    var index: Int? { sessions.firstIndex { $0.id == selection } }
    var current: Session? { index.map { sessions[$0] } }
    var pid: pid_t? { engine?.process.processIdentifier }

    func start() {
        do {
            if let configs = try connectionStore?.load() {
                sessions = configs.map { layout.restoring(Session(profile: $0)) }
                selection = sessions.first?.id ?? "tunnel"
            }
        } catch {
            canWrite = false
            alertText = "无法读取 connections.json，已暂停保存以保护原文件。"
        }
        if !benchMode {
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
    // Keep the original instance available while a Secret write needs verification.
    private func canRemoveHost(for matches: (Profile) -> Bool) -> Bool {
        guard let writer = secretWriter, writer.awaitingResult, matches(writer.profile) else { return true }
        alertText = "Secret 变更结果待确认。请先在原实例核对并关闭提示。"
        return false
    }
    func toggleLab() {
        if labEnabled && !canRemoveHost(for: { $0.demo }) { return }
        if labEnabled && !confirmConnectionChange("关闭实验环境", affecting: { $0.demo }) { return }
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
        guard canRemoveHost(for: { $0.demo }) else { return }
        guard confirmConnectionChange("重建实验环境", affecting: { $0.demo }) else { return }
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
    func simulateForCheck(_ mode: String) throws {
        guard qaMode, let lab, lab.process.isRunning, sessions.allSatisfy({ $0.profile.demo }) else {
            throw Failure("Expected an isolated Lab")
        }
        try lab.send(mode)
    }
    func simulate(_ mode: DemoMode) {
        if mode == .blackhole || mode == .down {
            guard confirmConnectionChange("模拟断线", affecting: { $0.demo && $0.id == "tunnel" }) else { return }
        }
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
        for terminal in nodeTerminals.values { terminal.invalidate("本地引擎已断开。请重新打开节点终端。") }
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
        guard confirmConnectionChange("重启引擎", affecting: { _ in true }) else { return }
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
        // Dispatch and vault reads can finish out of order. Stamp the request
        // here on the main actor so a late retry cannot evict its successor.
        subscriptionSequence += 1
        let sequence = subscriptionSequence
        let profile = sessions[i].profile
        let baseline = sessions[i].updated == nil ? nil : sessions[i].snapshot
        let scope = sessions[i].credentialScope
        subscriptions[id] = Task.detached { [weak self] in
            var previous = baseline
            var previousScope = scope
            let payload: String
            do {
                payload = try await profile.runtimePayload(subscriptionSequence: sequence)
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
                    if let current = e.credentialScope, current != previousScope {
                        previousScope = current
                        previous = nil
                    }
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
        guard confirmConnectionChange("断开连接", affecting: { $0.id == id }) else { return }
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions.removeValue(forKey: id)?.cancel()
        sessions[i].generation = UUID()
        sessions[i].active = false
        sessions[i].state = "paused"
        sessions[i].retryDate = nil
        sessions[i].message = "已暂停连接"
        sessions[i].log("LOCAL", "手动断开")
    }
    private func prepareChange(_ profile: Profile, removing: Bool = false) async throws -> ConnectionStore.Pending?
    {
        guard canWrite else { throw Failure("请先修复 connections.json") }
        var records = sessions.map(\.profile).filter { !$0.demo }
        if removing {
            records.removeAll { $0.id == profile.id }
        } else if let i = records.firstIndex(where: { $0.id == profile.id }) {
            records[i] = profile
        } else {
            records.append(profile)
        }
        return try await connectionStore?.prepare(records)
    }

    func saveDraft(_ profile: Profile, contents: String) async throws {
        try profile.validateMetadata()
        var next = profile
        let previous = sessions.first(where: { $0.id == profile.id })?.profile
        guard !profile.demo, !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            contents.utf8.count <= Profile.kubeconfigLimit
        else {
            throw Failure("请导入或粘贴有效的 kubeconfig。")
        }
        guard let rpc else { throw Failure("引擎尚未就绪，请稍后重试。") }
        try await profile.validateDraft(contents: contents, via: rpc)
        let newID = try await ConfigVault.shared.write(contents)
        next.file = "managed://" + newID
        do {
            let pending = try await prepareChange(next)
            try Task.checkCancellation()
            // The Keychain operation may have suspended while another window changed the target.
            guard sessions.first(where: { $0.id == profile.id })?.profile == previous else {
                throw Failure("原连接已变化，请关闭并重新编辑。")
            }
            guard canRemoveHost(for: { $0.id == profile.id }),
                confirmConnectionChange("更新连接", affecting: { $0.id == profile.id })
            else {
                throw Failure("未更新连接，已保留原配置。")
            }
            if let pending { try connectionStore?.commit(pending) }
            if previous != nil { nodeSSH.remove(instance: profile.id) }
            activate(next)
        } catch {
            try? await ConfigVault.shared.remove(newID)
            throw error
        }
        if let old = previous?.managedID, old != next.managedID { purgeIfUnused(old) }
    }
    private func purgeIfUnused(_ id: String) {
        guard !sessions.contains(where: { $0.profile.managedID == id }) else { return }
        Task {
            do { try await ConfigVault.shared.remove(id) } catch { alertText = "本地连接已更新，但旧的加密副本未能移除。" }
        }
    }
    private func activate(_ profile: Profile) {
        guard !profile.demo else { return }
        var next = sessions
        if let i = next.firstIndex(where: { $0.id == profile.id }) {
            next[i] = Session(profile: profile)
        } else {
            next.append(Session(profile: profile))
        }
        sessions = next
        selection = profile.id
        editing = nil
        connect(profile.id)
    }
    func remove(_ profile: Profile) async {
        guard !profile.demo, sessions.contains(where: { $0.profile == profile }) else { return }
        do {
            let pending = try await prepareChange(profile, removing: true)
            try Task.checkCancellation()
            guard sessions.contains(where: { $0.profile == profile }),
                canRemoveHost(for: { $0.id == profile.id }),
                confirmConnectionChange("移除连接", affecting: { $0.id == profile.id })
            else { return }
            if let pending { try connectionStore?.commit(pending) }
        } catch {
            alertText = error.localizedDescription
            return
        }
        let next = sessions.filter { $0.id != profile.id }
        subscriptions.removeValue(forKey: profile.id)?.cancel()
        sessions = next
        folders.move(profile.id, to: nil)
        pinKinds[profile.id] = nil
        customResourcePins[profile.id] = nil
        nodeSSH.remove(instance: profile.id)
        if let id = profile.managedID { purgeIfUnused(id) }
        if index == nil { selection = next.first?.id ?? "" }
    }
}

extension Workspace {
    func isCustomResourcePinned(_ name: String, in instance: String) -> Bool {
        customResourcePins[instance]?.contains(name) == true
    }

    func pinTitle(_ name: String, in session: Session) -> String {
        // Display the Kind, but always resolve the shortcut by its fully qualified name.
        let kind = session.customResourceKind(name) ?? pinKinds[session.id]?[name]
        guard let kind, !kind.isEmpty else { return name }
        let duplicate = customResourcePins[session.id]?.contains {
            $0 != name && (session.customResourceKind($0) ?? pinKinds[session.id]?[$0]) == kind
        }
        return duplicate == true ? kind + " · " + name.drop(while: { $0 != "." }).dropFirst() : kind
    }

    func toggleCustomResourcePin(_ definition: CustomResourceDefinition) {
        guard let session = current,
            definition == session.currentCustomDefinition(name: definition.name, uid: definition.uid)
        else { return }
        if isCustomResourcePinned(definition.name, in: session.id) {
            removeCustomResourcePin(definition.name, from: session.id)
        } else {
            pinKinds[session.id, default: [:]][definition.name] = session.customResourceKind(definition.name)
            customResourcePins[session.id, default: []].append(definition.name)
            layout.expandedGroups = (layout.expandedGroups ?? []).union(["extensions"])
        }
    }

    func removeCustomResourcePin(_ name: String, from instance: String) {
        guard var names = customResourcePins[instance], names.contains(name) else { return }
        names.removeAll { $0 == name }
        pinKinds[instance]?[name] = nil
        customResourcePins[instance] = names.isEmpty ? nil : names
    }

    func openCustomResourcePin(_ name: String, in instance: String) {
        guard selection == instance, let i = index, isCustomResourcePinned(name, in: instance) else { return }
        var session = sessions[i]
        session.route = .customresourcedefinitions
        // A pin follows the definition name. Resolve its current UID on each open.
        session.customResources = nil
        session.customResourcePin = name
        session.catalog[.customresourcedefinitions, default: CatalogListing()].invalidate()
        sessions[i] = session
    }
}
