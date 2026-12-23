import AppKit
import SwiftUI
import Transport

enum ChangeAction: String, CaseIterable {
    case scale, restart, apply, delete
    var title: String {
        switch self {
        case .scale: return "扩缩容"
        case .restart: return "滚动重启"
        case .apply: return "编辑 YAML"
        case .delete: return "删除工作负载"
        }
    }
}

struct ChangeReply: Decodable, Sendable {
    let state, stage, error, before, after, resourceVersion, token, hint: String
    let expires: Int64
}

extension Workspace {
    @discardableResult func changeWindow(
        _ s: Session, _ doc: ResourceDocument, _ action: ChangeAction
    ) -> ChangeWindow? {
        guard let rpc, s.isOnline, !doc.isLog, !doc.fromEarlierConnection,
            action == .apply ? doc.canEditYAML : doc.supportsChanges,
            let i = sessions.firstIndex(where: { $0.id == s.id && $0.generation == s.generation }),
            sessions[i].isOnline && sessions[i].profile == s.profile
        else {
            alertText = "实例或对象已过期，请刷新后再试。"
            return nil
        }
        if let existing = changes.values.first(where: {
            $0.profile.id == s.id && $0.uid == doc.uid && !$0.terminal
        }) {
            if existing.action != action {
                alertText = "此对象已有“\(existing.action.title)”窗口。请先关闭该窗口再发起其他变更。"
                return nil
            }
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        guard changes.count < 8 else {
            alertText = "请先关闭不再使用的变更窗口。"
            return nil
        }
        let item = ChangeWindow(owner: self, rpc: rpc, s: s, doc: doc, action: action)
        changes[item.id] = item
        item.open()
        return item
    }
}

@MainActor final class ChangeWindow: NSObject, ObservableObject, NSWindowDelegate {
    let id = UUID()
    weak var owner: Workspace?
    let rpc: EngineRPC
    let accessEpoch: UUID
    let generation: UUID, profile: Profile, resource: String, namespace: String, name: String,
        uid: String
    let action: ChangeAction
    var initial: String
    var window: NSWindow?
    @Published var replicas = ""
    @Published var yaml = "" {
        didSet {
            window?.isDocumentEdited = hasDraft
            if phase == "draft" && !info.isEmpty { info = "" }
        }
    }
    private var originalYAML = ""
    var hasDraft: Bool {
        action == .apply && !originalYAML.isEmpty
            && !["committed", "verified", "invalid", "ambiguous", "unverified", "checking"].contains(phase)
            && !yaml.utf8.elementsEqual(originalYAML.utf8)
    }
    var awaitingResult: Bool { ["sending", "checking", "ambiguous", "unverified"].contains(phase) }
    @Published private(set) var editHint = ""
    @Published private(set) var outdated = false
    @Published var confirmation = ""
    @Published var previewVisible = false
    @Published var deletionAcknowledged = false
    @Published private(set) var phase = "draft"
    @Published private(set) var info = ""
    @Published private(set) var preview: ChangeReply?
    @Published private(set) var version = ""
    private var task: Task<Void, Never>?
    private var closed = false
    var target: String { namespace + "/" + name }
    var busy: Bool { ["loading", "validating", "sending", "checking"].contains(phase) }
    var terminal: Bool { ["committed", "verified", "invalid", "error"].contains(phase) }
    var canPreview: Bool {
        guard phase == "draft" else { return false }
        switch action {
        case .scale: return (0...10000).contains(Int(replicas) ?? -1)
        case .apply:
            return hasDraft && !outdated && !version.isEmpty && !yaml.isEmpty && yaml.utf8.count <= 512 * 1024
        default: return true
        }
    }
    var canSubmit: Bool {
        phase == "preview" && previewVisible && preview?.token.isEmpty == false
            && confirmation == target && (action != .delete || deletionAcknowledged)
            && Date().timeIntervalSince1970 < Double(preview?.expires ?? 0)
    }
    init(owner: Workspace, rpc: EngineRPC, s: Session, doc: ResourceDocument, action: ChangeAction) {
        self.owner = owner
        self.rpc = rpc
        self.profile = s.profile
        self.generation = s.generation
        self.accessEpoch = s.accessEpoch
        self.resource = doc.resource
        self.namespace = doc.namespace
        self.name = doc.name
        self.uid = doc.uid
        self.action = action
        self.initial = doc.body
        super.init()
    }
    func open() {
        let w = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = "\(action.title) · \(profile.name) / \(target)"
        w.delegate = self
        let host = NSHostingView(
            rootView: ChangeView(model: self).background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []
        w.contentView = host
        w.contentMinSize = .init(width: 640, height: 500)
        w.setContentSize(.init(width: 840, height: 620))
        w.center()
        window = w
        if qaMode {
            w.setFrameOrigin(.init(x: -16000, y: -16000))
            w.orderBack(nil)
        } else {
            w.makeKeyAndOrderFront(nil)
        }
        if action == .apply { run("editDocument") }
    }
    private func confirmDiscard(_ action: String) -> Bool {
        guard hasDraft else { return true }
        guard !qaMode else { return false }
        let alert = NSAlert()
        alert.messageText = "放弃对 " + target + " 的修改？"
        alert.informativeText = "草稿仅保存在这个窗口中。" + action + "后无法恢复。"
        alert.addButton(withTitle: "继续编辑").keyEquivalent = "\r"
        alert.addButton(withTitle: "放弃并" + action).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !busy || phase != "sending" else { return false }
        if awaitingResult {
            guard !qaMode else { return false }
            let alert = NSAlert()
            alert.messageText = "变更结果仍待核对"
            alert.informativeText = "关闭后将丢失本次核对回执。请先在原实例确认结果，避免重复提交。"
            alert.addButton(withTitle: "继续核对")
            alert.addButton(withTitle: "仍要关闭").hasDestructiveAction = true
            return alert.runModal() == .alertSecondButtonReturn
        }
        return confirmDiscard("关闭")
    }
    func reloadDocument() {
        guard action == .apply, phase == "draft", confirmDiscard("重新读取") else { return }
        originalYAML = ""
        yaml = ""
        outdated = false
        version = ""
        run("editDocument")
    }
    func windowWillClose(_ notification: Notification) {
        closed = true
        task?.cancel()
        task = nil
        window?.contentView = nil
        window = nil
        owner?.changes.removeValue(forKey: id)
    }
    private func matches(_ sessions: [Session]) -> Bool {
        sessions.contains {
            $0.id == profile.id && $0.profile == profile && $0.isOnline && $0.generation == generation
                && $0.accessEpoch == accessEpoch
        }
    }
    func validate(_ sessions: [Session]) {
        guard !closed, phase != "invalid" else { return }
        if !sessions.contains(where: { $0.profile == profile && $0.accessEpoch == accessEpoch }) {
            let uncertain = ["sending", "ambiguous", "checking", "unverified"].contains(phase)
            task?.cancel()
            initial = ""
            originalYAML = ""
            yaml = ""
            confirmation = ""
            preview = nil
            phase = "invalid"
            info = uncertain ? "目标或访问权限已变化。已清除变更内容。结果待确认，请在原实例核对，切勿重复提交。" : "目标或访问权限已变化。已清除变更内容，请重新读取对象。"
            return
        }
        if terminal || closed || phase == "sending"
            || ["ambiguous", "checking", "unverified"].contains(phase)
        {
            return
        }
        if !matches(sessions) {
            task?.cancel()
            preview = nil
            initial = ""
            originalYAML = ""
            yaml = ""
            phase = "invalid"
            info = "原连接已断开或身份已改变。此窗口无法提交，请重新读取对象。"
        }
    }
    func revise() {
        guard phase == "preview" else { return }
        preview = nil
        previewVisible = false
        confirmation = ""
        deletionAcknowledged = false
        info = ""
        phase = "draft"
    }
    func prepare() { if canPreview { run("previewMutation") } }
    func submit() { if canSubmit { run("commitMutation") } }
    func check() { if ["ambiguous", "unverified"].contains(phase) { run("checkMutation") } }
    private func run(_ operation: String) {
        guard !busy, let owner, !closed else { return }
        let sending = operation == "commitMutation"
        let checking = operation == "checkMutation"
        if checking {
            guard owner.rpc === rpc,
                owner.sessions.contains(where: { $0.profile == profile && $0.isOnline })
            else {
                info = "等待原实例恢复后再核对。若引擎已重启，请手动读取资源，确认实际状态。"
                return
            }
        } else {
            validate(owner.sessions)
            guard phase != "invalid", owner.rpc === rpc else { return }
        }
        phase =
            sending
            ? "sending" : checking ? "checking" : operation == "editDocument" ? "loading" : "validating"
        info = ""
        let token = preview?.token ?? ""
        let current = phase
        task = Task { [weak self] in
            guard let self else { return }
            var invoked = false
            do {
                let data = try await self.profile.runtimePayload()
                try Task.checkCancellation()
                var input: [String: Any] = [
                    "profile": try JSONSerialization.jsonObject(with: Data(data.utf8)),
                    "resource": self.resource, "namespace": self.namespace, "name": self.name,
                    "uid": self.uid,
                    "action": self.action.rawValue, "resourceVersion": self.version,
                ]
                if sending || checking {
                    input["token"] = token
                    input["confirmation"] = self.confirmation
                } else if operation == "previewMutation" {
                    if self.action == .scale { input["replicas"] = Int(self.replicas) }
                    if self.action == .apply { input["yaml"] = self.yaml }
                }
                let payload = String(
                    decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
                guard self.phase == current, self.owner?.rpc === self.rpc,
                    checking || self.matches(self.owner?.sessions ?? [])
                else { throw Failure("session") }
                invoked = true
                let raw = try await self.rpc.call(operation, payload, timeout: 18)
                try Task.checkCancellation()
                guard !self.closed, self.phase == current else { return }
                let response = try JSONDecoder().decode(ChangeReply.self, from: Data(raw.utf8))
                self.accept(response, sending: sending, checking: checking)
            } catch {
                if Task.isCancelled || self.closed || self.phase != current { return }
                if (sending && invoked) || checking {
                    self.phase = "ambiguous"
                    self.info = "结果待确认。请核对服务端状态，切勿重复提交。"
                    self.record()
                } else {
                    self.phase = self.action == .apply && !self.version.isEmpty ? "draft" : "error"
                    self.preview = nil
                    self.confirmation = ""
                    self.previewVisible = false
                    self.info = "未能校验目标或获取预览。请检查连接后重试。"
                }
            }
        }
    }
    private func accept(_ response: ChangeReply, sending: Bool, checking: Bool) {
        info = [response.error, response.hint].filter { !$0.isEmpty }.joined(separator: "  ")
        switch response.state {
        case "loaded" where phase == "loading":
            editHint = response.hint
            info = ""
            originalYAML = response.before
            yaml = response.before
            version = response.resourceVersion
            phase = "draft"
        case "preview" where phase == "validating" && !response.token.isEmpty:
            preview = response
            version = response.resourceVersion
            phase = "preview"
        case "committed" where sending: phase = "committed"
        case "verified" where checking: phase = "verified"
        case "ambiguous": phase = "ambiguous"
        case "unverified": phase = "unverified"
        case "error" where !checking && action == .apply && !version.isEmpty:
            preview = nil
            previewVisible = false
            confirmation = ""
            outdated = response.stage == "stale" || response.stage == "conflict"
            phase = "draft"
        case "error" where !checking:
            phase =
                ["config", "validation"].contains(response.stage) && !sending && phase == "validating"
                ? "draft" : "error"
        default: phase = sending || checking ? "ambiguous" : "error"
        }
        window?.isDocumentEdited = hasDraft
        if sending || checking { record() }
    }
    private func record() {
        guard let owner, let i = owner.sessions.firstIndex(where: { $0.profile == profile }) else {
            return
        }
        let note = "\(action.title) · \(resource) · \(target) · \(phase) · \(id.uuidString.prefix(8))"
        owner.sessions[i].log("CHANGE", note, phase != "committed" && phase != "verified")
        if ["committed", "verified", "ambiguous", "unverified"].contains(phase) {
            for j in owner.sessions[i].documents.indices where owner.sessions[i].documents[j].uid == uid {
                if phase == "ambiguous" || phase == "unverified" {
                    owner.sessions[i].documents[j].fromEarlierConnection = true
                } else {
                    owner.sessions[i].documents[j].request()
                }
            }
            if let route = Route.allCases.first(where: { $0.rawValue.lowercased() == resource }) {
                owner.sessions[i].catalog[route, default: CatalogListing()].invalidate()
            }
        }
    }
}
