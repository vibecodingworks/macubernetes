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
    let readDenied: Bool?
    let configMap: ConfigMapData?
}

@MainActor func confirmPendingChangeClose(hasReceipt: Bool) -> Bool {
    guard !qaMode else { return false }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "变更结果仍待核对"
    alert.informativeText =
        hasReceipt
        ? "关闭后将丢失本次核对回执。请先在原实例确认结果，避免重复提交。"
        : "本次回执已不可用。请记下目标并在原实例手动核对结果，避免重复提交。"
    alert.addButton(withTitle: hasReceipt ? "继续核对" : "保留提示").keyEquivalent = "\r"
    alert.addButton(withTitle: "仍要关闭").hasDestructiveAction = true
    return alert.runModal() == .alertSecondButtonReturn
}

extension Workspace {
    // Check only deliberate operations, before cancelling any subscription or
    // replacing its saved configuration. Network and auth failures must never wait for UI.
    func connectionWarning(_ action: String, affecting includes: (Profile) -> Bool) -> NSAlert? {
        let windows = changes.values.filter { includes($0.profile) }
        let secret = secretWriter.flatMap { includes($0.profile) ? $0 : nil }
        let sending = windows.contains(where: \.saving) || secret?.phase == .sending
        let drafts = windows.filter(\.hasDraft)
        let receipts = windows.filter { $0.awaitingResult && $0.preview != nil }
        let secretReceipt = secret?.awaitingResult == true && secret?.review != nil
        guard sending || !drafts.isEmpty || !receipts.isEmpty || secretReceipt else { return nil }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if sending {
            alert.messageText = "正在提交变更"
            alert.informativeText = "请等待提交完成后再" + action + "，以免丢失结果。"
            alert.addButton(withTitle: "知道了")
            return alert
        }
        var names = Set((drafts + receipts).map { $0.profile.name })
        if secretReceipt, let secret { names.insert(secret.profile.name) }
        var details = [String]()
        if !drafts.isEmpty { details.append("未保存的编辑草稿将被清除。") }
        if !receipts.isEmpty || secretReceipt {
            details.append("待核对的变更回执将失效。请先核对结果，避免重复提交。")
        }
        alert.messageText = "仍要" + action + "吗？"
        alert.informativeText = names.sorted().joined(separator: "、") + "\n" + details.joined()
        alert.addButton(withTitle: "保留连接").keyEquivalent = "\r"
        alert.addButton(withTitle: "仍要" + action).hasDestructiveAction = true
        return alert
    }

    func confirmConnectionChange(_ action: String, affecting includes: (Profile) -> Bool) -> Bool {
        guard let alert = connectionWarning(action, affecting: includes) else { return true }
        return !qaMode && alert.runModal() == .alertSecondButtonReturn
    }

    func requestConnection(_ id: String) {
        guard confirmConnectionChange("重新连接", affecting: { $0.id == id }) else { return }
        connect(id)
    }

    func inlineChange(sessionID: String, documentID: UUID) -> ChangeWindow? {
        changes.values.first { $0.profile.id == sessionID && $0.inlineDocumentID == documentID }
    }

    func canStageDocument(_ session: Session, _ doc: ResourceDocument) -> Bool {
        let current = inlineChange(sessionID: session.id, documentID: doc.id)
        return (current != nil || changes.count < 8)
            && !changes.values.contains {
                $0.profile.id == session.id && $0.uid == doc.uid && $0 !== current
                    && (!$0.terminal || $0.awaitingResult)
            }
    }

    var detachedInlineChanges: [ChangeWindow] {
        changes.values.filter { change in
            guard let id = change.inlineDocumentID else { return false }
            return !sessions.contains { $0.id == change.profile.id && $0.documents.contains { $0.id == id } }
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func closeDocumentTabs(sessionID: String, ids: Set<UUID>) -> Bool {
        guard sessions.contains(where: { $0.id == sessionID }) else { return false }
        let editors = ids.compactMap { inlineChange(sessionID: sessionID, documentID: $0) }
        // Confirm every editor before discarding anything. Closing the other tabs
        // is atomic from the user's perspective if they choose to keep a draft.
        guard editors.allSatisfy({ $0.mayClose() }), editors.allSatisfy({ !$0.saving }),
            let i = sessions.firstIndex(where: { $0.id == sessionID })
        else { return false }
        for editor in editors { editor.closeNow() }
        var session = sessions[i]
        for id in ids { session.closeTab(id) }
        sessions[i] = session
        return true
    }

    func requestDocumentRefresh(sessionID: String, documentID: UUID) {
        guard selection == sessionID, let session = current, session.isOnline,
            session.documents.contains(where: { $0.id == documentID })
        else { return }
        let model = inlineChange(sessionID: sessionID, documentID: documentID)
        guard model?.mayRefresh() != false, selection == sessionID, let i = index,
            sessions[i].isOnline, sessions[i].connectionEpoch == session.connectionEpoch,
            let j = sessions[i].documents.firstIndex(where: { $0.id == documentID }),
            inlineChange(sessionID: sessionID, documentID: documentID) === model,
            model?.busy != true, model?.awaitingResult != true
        else { return }
        model?.closeNow()
        sessions[i].documents[j].request()
    }

    @discardableResult func changeWindow(
        _ s: Session, _ doc: ResourceDocument, _ action: ChangeAction,
        configMapData: Bool = false, configMapKey: String? = nil
    ) -> ChangeWindow? {
        // A SwiftUI action may retain the previous document after its Session binding changes.
        // Require the originating tab in the current connection and use its current contents.
        guard let rpc, s.isOnline, !doc.isLog, !doc.fromEarlierConnection,
            let i = sessions.firstIndex(where: { $0.id == s.id && $0.generation == s.generation }),
            sessions[i].isOnline && sessions[i].profile == s.profile,
            sessions[i].accessEpoch == s.accessEpoch, sessions[i].connectionEpoch == s.connectionEpoch,
            sessions[i].documentAccessEpoch(resource: doc.resource, namespace: doc.namespace)
                == s.documentAccessEpoch(resource: doc.resource, namespace: doc.namespace),
            let source = sessions[i].documents.first(where: {
                $0.id == doc.id && $0.uid == doc.uid && $0.resource == doc.resource
                    && $0.namespace == doc.namespace && $0.name == doc.name
            }),
            source.hasMutationSource, action == .apply || source.supportsChanges,
            action != .apply || configMapData || source.canEditYAML,
            !configMapData || (source.isConfigMap && action == .apply && source.configMap?.immutable == false)
        else {
            alertText = "实例或对象已过期，请刷新后再试。"
            return nil
        }
        if let existing = inlineChange(sessionID: s.id, documentID: doc.id),
            existing.canDiscardCleanDraft
                && (action != .apply || existing.phase != "draft" || existing.editsConfigMapData != configMapData)
        {
            existing.closeNow()
        }
        if let existing = changes.values.first(where: {
            $0.profile.id == s.id && $0.uid == doc.uid && (!$0.terminal || $0.awaitingResult)
        }) {
            if existing.action != action || existing.editsConfigMapData != configMapData {
                alertText = "此对象已有“\(existing.title)”操作。请先结束该操作再发起其他变更。"
                return nil
            }
            if let configMapKey { existing.configMapKey = configMapKey }
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        guard changes.count < 8 else {
            alertText = "请先关闭不再使用的变更编辑器。"
            return nil
        }
        let item = ChangeWindow(
            owner: self, rpc: rpc, s: sessions[i], doc: source, action: action,
            configMapData: configMapData, configMapKey: configMapKey)
        changes[item.id] = item
        item.present()
        return item
    }
}

@MainActor final class ChangeWindow: NSObject, ObservableObject, NSWindowDelegate {
    let id = UUID()
    weak var owner: Workspace?
    let rpc: EngineRPC
    let accessEpoch: UUID
    private let connectionEpoch: UUID
    private let documentEpoch: UUID?
    let generation: UUID, profile: Profile, resource: String, namespace: String, name: String,
        uid: String
    let action: ChangeAction
    let inlineDocumentID: UUID?
    let editsConfigMapData: Bool
    var title: String { editsConfigMapData ? "编辑 ConfigMap 数据" : action.title }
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
    @Published var configMapDraft: ConfigMapDraft? {
        didSet {
            window?.isDocumentEdited = hasDraft
            if phase == "draft" && !info.isEmpty { info = "" }
        }
    }
    @Published var configMapKey: String?
    var hasDraft: Bool {
        guard action == .apply,
            !["committed", "verified", "invalid", "ambiguous", "unverified", "checking"].contains(phase)
        else { return false }
        if editsConfigMapData { return configMapDraft?.changed == true }
        return !originalYAML.isEmpty && !yaml.utf8.elementsEqual(originalYAML.utf8)
    }
    // Losing the connection invalidates a receipt, but cannot undo a dispatched write.
    private var needsManualCheck = false
    private var dispatched = false
    var awaitingResult: Bool {
        needsManualCheck || ["sending", "checking", "ambiguous", "unverified"].contains(phase)
    }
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
    var saving: Bool { phase == "sending" || (action == .apply && phase == "validating") }
    var terminal: Bool { ["committed", "verified", "invalid", "error"].contains(phase) }
    var isSaved: Bool { phase == "committed" || phase == "verified" }
    var canDiscardCleanDraft: Bool { (phase == "draft" || isSaved) && !hasDraft && !awaitingResult }
    var canPreview: Bool {
        guard phase == "draft" else { return false }
        switch action {
        case .scale: return (0...10000).contains(Int(replicas) ?? -1)
        case .apply:
            if editsConfigMapData {
                return hasDraft && !outdated && !version.isEmpty && configMapDraft?.values != nil
            }
            return hasDraft && !outdated && !version.isEmpty && !yaml.isEmpty && yaml.utf8.count <= 512 * 1024
        default: return true
        }
    }
    var canSubmit: Bool {
        action != .apply && phase == "preview" && previewVisible && preview?.token.isEmpty == false
            && confirmation == target && (action != .delete || deletionAcknowledged)
            && Date().timeIntervalSince1970 < Double(preview?.expires ?? 0)
    }
    init(
        owner: Workspace, rpc: EngineRPC, s: Session, doc: ResourceDocument, action: ChangeAction,
        configMapData: Bool = false, configMapKey: String? = nil
    ) {
        self.owner = owner
        self.rpc = rpc
        self.profile = s.profile
        self.generation = s.generation
        self.accessEpoch = s.accessEpoch
        self.connectionEpoch = s.connectionEpoch
        self.documentEpoch = s.documentAccessEpoch(resource: doc.resource, namespace: doc.namespace)
        self.resource = doc.resource
        self.namespace = doc.namespace
        self.name = doc.name
        self.uid = doc.uid
        self.action = action
        self.inlineDocumentID = action == .apply ? doc.id : nil
        self.editsConfigMapData = configMapData
        self.configMapKey = configMapKey
        self.initial = action == .apply ? "" : doc.body
        super.init()
        if action == .apply {
            version = doc.editVersion ?? ""
            editHint = doc.editHint ?? ""
            if configMapData, let data = doc.configMap {
                configMapDraft = ConfigMapDraft(data)
            } else {
                originalYAML = doc.body
                yaml = doc.body
            }
        }
    }
    func present() {
        guard inlineDocumentID == nil else { return }
        let w = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = "\(title) · \(profile.name) / \(target)"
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
    }
    private func confirmDiscard(_ action: String) -> Bool {
        guard hasDraft else { return true }
        guard !qaMode else { return false }
        let alert = NSAlert()
        alert.messageText = "放弃对 " + target + " 的修改？"
        alert.informativeText = "草稿仅保存在当前资源标签中。" + action + "后无法恢复。"
        alert.addButton(withTitle: "继续编辑").keyEquivalent = "\r"
        alert.addButton(withTitle: "放弃并" + action).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
    func mayClose() -> Bool {
        // A one-click YAML save performs dry-run and commit in one transaction.
        // Do not allow a close event to enter an AppKit alert while that transaction
        // is moving from validation to the write request.
        guard !saving else { return false }
        if awaitingResult { return confirmPendingChangeClose(hasReceipt: preview != nil) }
        return confirmDiscard("关闭")
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { mayClose() }
    func requestClose() {
        if let window {
            window.performClose(nil)
        } else if mayClose() {
            closeNow()
        }
    }
    func mayRefresh() -> Bool {
        !busy && !awaitingResult && ["draft", "error", "invalid", "committed", "verified"].contains(phase)
            && confirmDiscard("重新读取")
    }
    func reloadDocument() {
        guard let owner, let inlineDocumentID else { return }
        owner.requestDocumentRefresh(sessionID: profile.id, documentID: inlineDocumentID)
    }
    func windowWillClose(_ notification: Notification) { closeNow() }
    func closeNow() {
        guard !closed else { return }
        closed = true
        task?.cancel()
        task = nil
        window?.contentView = nil
        window = nil
        owner?.changes.removeValue(forKey: id)
    }
    private func matches(_ session: Session) -> Bool {
        session.id == profile.id && session.profile == profile && session.isOnline
            && session.generation == generation && session.connectionEpoch == connectionEpoch
            && session.accessEpoch == accessEpoch
            && session.documentAccessEpoch(resource: resource, namespace: namespace) == documentEpoch
            && (inlineDocumentID == nil
                || session.documents.contains {
                    $0.id == inlineDocumentID && $0.uid == uid && $0.resource == resource
                        && $0.namespace == namespace && $0.name == name
                })
    }
    private var sessionIndex: Int? {
        guard let owner, owner.rpc === rpc else { return nil }
        return owner.sessions.firstIndex(where: matches)
    }
    func validate(_ sessions: [Session]) {
        guard !closed, phase != "invalid", !finishedAndCleared else { return }
        guard owner?.rpc !== rpc || !sessions.contains(where: matches) else { return }
        invalidate("连接、目标或权限已变化。")
    }
    private var finishedAndCleared = false
    private func invalidate(_ reason: String) {
        needsManualCheck = awaitingResult && (phase != "sending" || dispatched)
        task?.cancel()
        preview = nil
        previewVisible = false
        initial = ""
        originalYAML = ""
        yaml = ""
        configMapDraft = nil
        confirmation = ""
        deletionAcknowledged = false
        if phase == "committed" || phase == "verified" {
            finishedAndCleared = true
            info = reason + "已清除变更内容。请重新读取对象以查看最新状态。"
            return
        }
        phase = "invalid"
        info = reason + "已清除变更内容。" + (needsManualCheck ? "结果待确认，请在原实例手动核对，切勿重复提交。" : "请重新读取对象。")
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
        validate(owner.sessions)
        guard phase != "invalid" else { return }
        // Capture the exact values accepted by this click before another UI event can run.
        var request: [String: any Sendable] = [
            "resource": resource, "namespace": namespace, "name": name, "uid": uid,
            "action": action.rawValue, "resourceVersion": version,
        ]
        if action == .apply && !editsConfigMapData { request["fullDocument"] = true }
        if sending || checking {
            request["token"] = preview?.token ?? ""
            request["confirmation"] = confirmation
        } else if operation == "previewMutation" {
            if action == .scale { request["replicas"] = Int(replicas) }
            if editsConfigMapData {
                guard let values = configMapDraft?.values else { return }
                request["configMapData"] = values
            } else if action == .apply {
                request["yaml"] = yaml
            }
        }
        let input = request
        if sending { dispatched = false }
        phase =
            sending ? "sending" : checking ? "checking" : "validating"
        info = ""
        let startingPhase = phase
        task = Task { [weak self] in
            guard let self else { return }
            var current = startingPhase
            var committing = sending
            do {
                let payload = try await self.profile.scopedPayload(input)
                try Task.checkCancellation()
                guard self.phase == current, self.sessionIndex != nil else { throw Failure("session") }
                if sending { self.dispatched = true }
                let raw = try await self.rpc.call(operation, payload, timeout: 18)
                try Task.checkCancellation()
                guard !self.closed, self.phase == current else { return }
                guard self.sessionIndex != nil else { throw Failure("session") }
                let response = try JSONDecoder().decode(ChangeReply.self, from: Data(raw.utf8))
                if operation == "previewMutation", self.action == .apply, response.state == "preview" {
                    // One deliberate Save authorizes exactly one commit of the server-validated
                    // draft. Keep the opaque receipt for verification if the response is lost.
                    guard !response.token.isEmpty, response.resourceVersion == self.version,
                        Date().timeIntervalSince1970 < Double(response.expires)
                    else { throw Failure("invalid save receipt") }
                    self.preview = response
                    self.dispatched = false
                    self.phase = "sending"
                    current = "sending"
                    committing = true
                    let commitPayload = try await self.profile.scopedPayload([
                        "resource": self.resource, "namespace": self.namespace, "name": self.name,
                        "uid": self.uid, "action": self.action.rawValue, "resourceVersion": self.version,
                        "fullDocument": !self.editsConfigMapData,
                        "token": response.token, "confirmation": self.target,
                    ])
                    try Task.checkCancellation()
                    guard !self.closed, self.phase == current, self.sessionIndex != nil else {
                        throw Failure("session")
                    }
                    guard Date().timeIntervalSince1970 < Double(response.expires) else {
                        throw Failure("expired save receipt")
                    }
                    self.dispatched = true
                    let saved = try await self.rpc.call("commitMutation", commitPayload, timeout: 18)
                    try Task.checkCancellation()
                    guard !self.closed, self.phase == current else { return }
                    guard self.sessionIndex != nil else { throw Failure("session") }
                    let result = try JSONDecoder().decode(ChangeReply.self, from: Data(saved.utf8))
                    self.accept(result, sending: true, checking: false)
                } else {
                    self.accept(response, sending: sending, checking: checking)
                }
            } catch {
                if Task.isCancelled || self.closed || self.phase != current { return }
                self.validate(self.owner?.sessions ?? [])
                if self.phase == "invalid" { return }
                if (committing && self.dispatched) || checking {
                    self.phase = "ambiguous"
                    self.info = "结果待确认。请核对服务端状态，切勿重复提交。"
                    self.record()
                } else {
                    self.phase = self.action == .apply && !self.version.isEmpty ? "draft" : "error"
                    self.preview = nil
                    self.confirmation = ""
                    self.previewVisible = false
                    self.info =
                        self.action == .apply
                        ? "保存未完成。请检查连接后重试。"
                        : "未能校验目标或获取预览。请检查连接后重试。"
                }
            }
        }
    }
    private func accept(_ response: ChangeReply, sending: Bool, checking: Bool) {
        info = [response.error, response.hint].filter { !$0.isEmpty }.joined(separator: "  ")
        switch response.state {
        case "preview" where action != .apply && phase == "validating" && !response.token.isEmpty:
            preview = response
            version = response.resourceVersion
            phase = "preview"
        case "committed" where sending:
            phase = "committed"
            if action == .apply { preview = nil }
        case "verified" where checking:
            phase = "verified"
            if action == .apply { preview = nil }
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
        if let owner, let index = sessionIndex {
            if response.stage == "auth" {
                owner.sessions[index].clearSensitiveSnapshots()
                return
            }
            if response.readDenied == true {
                owner.sessions[index].revokeDocumentAccess(
                    resource: resource, namespace: namespace, message: response.error)
                return
            }
        }
        if sending || checking { record() }
        // A spent receipt cannot follow a replacement UID or a new connection.
        // Keep retryable network failures in the read-only verification flow.
        if checking && ["stale", "session"].contains(response.stage) {
            invalidate("核对回执已失效或原目标已变化。")
        }
    }
    private func record() {
        guard let owner, let i = sessionIndex else {
            return
        }
        let note = "\(title) · \(resource) · \(target) · \(phase) · \(id.uuidString.prefix(8))"
        owner.sessions[i].log("CHANGE", note, phase != "committed" && phase != "verified")
        if ["committed", "verified", "ambiguous", "unverified"].contains(phase) {
            for j in owner.sessions[i].documents.indices {
                var doc = owner.sessions[i].documents[j]
                guard !doc.isLog, doc.uid == uid, doc.resource == resource,
                    doc.namespace == namespace, doc.name == name
                else { continue }
                if phase == "ambiguous" || phase == "unverified" {
                    // Retire any pre-write GET without issuing a new one until explicit refresh.
                    doc.revision = UUID()
                    doc.requestPending = false
                    doc.fromEarlierConnection = true
                } else {
                    doc.request()
                }
                owner.sessions[i].documents[j] = doc
            }
            if let route = Route.allCases.first(where: { $0.rawValue.lowercased() == resource }) {
                owner.sessions[i].catalog[route, default: CatalogListing()].invalidate()
            }
        }
    }
}
