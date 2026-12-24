import Foundation
import SwiftUI
import Transport

enum OpaqueAction: String {
    case create, edit, delete
    var title: String {
        switch self {
        case .create: return "新建 Opaque Secret"
        case .edit: return "编辑 Secret 键"
        case .delete: return "删除 Opaque Secret"
        }
    }
}

struct OpaqueEntry: Identifiable {
    enum Operation: String { case keep, add, update, remove }
    let id = UUID()
    var key = ""
    var operation: Operation = .add
    var value = ""
    var base64 = false
    var empty = false

    mutating func choose(_ action: Operation) {
        value = ""
        base64 = false
        empty = false
        operation = action
    }
}

struct OpaqueReply: Decodable {
    let state, stage, error, hint, token, resourceVersion: String
    let expires: Int64
    let keys, added, updated, removed: [String]
}

/// A focused editor may read one value into its draft. Values are never stored
/// in Session, sent to diagnostics, or included in the review model.
@MainActor final class OpaqueEditor: ObservableObject, Identifiable {
    enum Phase {
        case naming, loading, draft, validating, preview, sending, checking
        case committed, verified, ambiguous, manualCheck, error, invalid
    }
    let id = UUID()
    let action: OpaqueAction
    let profile: Profile
    let uid: String
    let fixedNamespace: Bool
    let focus: SecretKeyTarget?
    private let item: ExtraMetadata?
    private weak var owner: Workspace?
    private let client: EngineRPC
    private let generation, accessEpoch, connectionEpoch: UUID
    @Published private(set) var phase: Phase
    @Published private(set) var namespace: String
    @Published private(set) var name: String
    @Published private(set) var version = ""
    @Published private(set) var info = ""
    @Published private(set) var review: OpaqueReply?
    @Published var entries: [OpaqueEntry] = []
    @Published var confirmation = ""
    @Published var understood = false
    @Published private(set) var dismissRequested = false
    @Published private(set) var loadingCurrentValue = false
    @Published private(set) var inlineDetached = false
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var currentValueTask: Task<Void, Never>?
    private var dispatched = false

    init?(
        store: Workspace, action: OpaqueAction, scope: String, item: ExtraMetadata?, focus: SecretKeyTarget? = nil
    ) {
        guard let client = store.rpc, let session = store.current, session.isOnline,
            session.route == .secrets, session.currentDocument == nil,
            (action == .create) == (item == nil), focus == nil || action == .edit
        else { return nil }
        if focus != nil, session.selectedTab != nil { return nil }
        let allowed = session.profile.namespace
        let ns = item?.namespace ?? (allowed.isEmpty ? scope : allowed)
        guard allowed.isEmpty || allowed == ns, scope.isEmpty || scope == ns,
            !Self.protectedSpace(ns)
        else { return nil }
        if let item, !Self.mayManage(item) { return nil }
        self.owner = store
        self.action = action
        self.item = item
        self.focus = focus
        self.client = client
        self.generation = session.generation
        self.accessEpoch = session.accessEpoch
        self.connectionEpoch = session.connectionEpoch
        self.profile = session.profile
        self.namespace = ns
        self.fixedNamespace = !ns.isEmpty
        self.name = item?.name ?? ""
        self.uid = item?.uid ?? ""
        self.phase = item == nil ? .naming : .loading
    }

    static func mayManage(_ item: ExtraMetadata) -> Bool {
        !item.helm && !item.uid.isEmpty && validTarget(item.namespace, item.name)
    }

    static func protectedSpace(_ space: String) -> Bool {
        space.hasPrefix("kube-") || space.hasSuffix("-system") || space == "system"
            || space == "openshift" || space.hasPrefix("openshift-")
    }

    static func validTarget(_ space: String, _ name: String) -> Bool {
        let part = "[a-z0-9](?:[-a-z0-9]*[a-z0-9])?"
        return space.utf8.count <= 63 && !protectedSpace(space)
            && space.range(of: "\\A" + part + "\\z", options: .regularExpression) != nil
            && name.utf8.count <= 253
            && !["sh.helm.release.", "default-token-", "bootstrap-token-"].contains(where: name.hasPrefix)
            && name.range(of: "\\A" + part + "(?:\\." + part + ")*\\z", options: .regularExpression)
                != nil
    }

    var target: String { namespace + "/" + name }
    var savesDirectly: Bool { action == .edit }
    var busy: Bool { [.loading, .validating, .sending, .checking].contains(phase) }
    var awaitingResult: Bool { [.sending, .checking, .ambiguous, .manualCheck].contains(phase) }
    var matches: Bool {
        guard let owner, owner.rpc === client, let s = owner.current else { return false }
        return s.profile == profile && s.accessEpoch == accessEpoch && s.generation == generation
            && s.connectionEpoch == connectionEpoch
            && s.route == .secrets && s.currentDocument == nil
            && (focus == nil || s.selectedTab == nil)
    }
    var online: Bool { matches && owner?.current?.isOnline == true }
    var canSubmit: Bool {
        guard !savesDirectly, phase == .preview, online, let review, !review.token.isEmpty else { return false }
        return confirmation == target && (action != .delete || understood)
            && Date().timeIntervalSince1970 < Double(review.expires)
    }

    func setName(_ text: String) { if phase == .naming { name = text } }
    func setNamespace(_ text: String) { if phase == .naming && !fixedNamespace { namespace = text } }
    func begin() {
        guard online else {
            invalidate()
            return
        }
        if phase == .naming, Self.validTarget(namespace, name) {
            entries = [OpaqueEntry()]
            phase = .draft
        } else if phase == .loading, task == nil {
            perform("secretKeys")
        }
    }

    /// A blank field never silently replaces data. Empty data needs its own explicit choice.
    private func edits() throws -> [[String: String]] {
        if action == .delete { return [] }
        let touched = entries.filter { $0.operation != .keep }
        guard (1...64).contains(touched.count) else { throw Failure("每次请变更 1 到 64 个键。") }
        if let focus {
            guard touched.count == 1, touched[0].key == focus.key, touched[0].operation == .update
            else { throw Failure("快捷编辑只能替换选中的键。") }
        }
        guard entries.contains(where: { $0.operation != .remove }) else { throw Failure("请至少保留一个键。") }
        guard Set(entries.map(\.key)).count == entries.count else { throw Failure("键名不能重复。") }
        var size = 0
        return try touched.map { row in
            guard row.key.utf8.count <= 253, row.key != ".", !row.key.hasPrefix(".."),
                row.key.range(of: "\\A[A-Za-z0-9._-]+\\z", options: .regularExpression) != nil
            else { throw Failure("请检查键名，仅允许英文字母、数字、点、短横线和下划线。") }
            var edit = ["key": row.key, "operation": row.operation.rawValue]
            if row.operation != .remove {
                guard row.empty || !row.value.isEmpty else { throw Failure("请输入新值，或明确选择写入空值。") }
                guard row.value.utf8.count <= 699052 else { throw Failure("新值总大小不能超过 512 KiB。") }
                let data: Data
                if row.empty {
                    data = Data()
                } else if row.base64 {
                    guard let bytes = Data(base64Encoded: row.value), bytes.base64EncodedString() == row.value
                    else { throw Failure("请使用完整的标准 Base64 编码，不含换行。") }
                    data = bytes
                } else {
                    data = Data(row.value.utf8)
                }
                size += data.count
                guard size <= 512 * 1024 else { throw Failure("新值总大小不能超过 512 KiB。") }
                edit["valueBase64"] = data.base64EncodedString()
            }
            return edit
        }
    }

    func loadCurrentValue() {
        guard phase == .draft, online, !loadingCurrentValue, let focus, let item,
            entries.contains(where: {
                $0.key == focus.key && $0.operation == .update && $0.value.isEmpty && !$0.empty
            })
        else { return }
        loadingCurrentValue = true
        info = ""
        currentValueTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    currentValueTask = nil
                    loadingCurrentValue = false
                }
            }
            do {
                let result = try await ExplicitReveal.request(item, target: focus, client: client, profile: profile)
                guard !Task.isCancelled, phase == .draft, online else { return }
                guard let field = result.values?.first, result.stage.isEmpty, result.error.isEmpty else {
                    if ["auth", "rbac", "stale"].contains(result.stage) {
                        invalidate()
                        if result.stage == "auth", let owner, let index = owner.index, matches {
                            owner.sessions[index].clearSensitiveSnapshots()
                        }
                    }
                    info = result.error
                    return
                }
                guard let index = entries.firstIndex(where: { $0.key == focus.key && $0.operation == .update })
                else { return }
                entries[index].base64 = field.encoding == "Base64"
                entries[index].value = field.value
                if field.value.isEmpty { info = "当前值为空。如需写入空值，请勾选「写入空值」。" }
            } catch {
                guard !Task.isCancelled, phase == .draft, online else { return }
                info = "未能读取当前值。"
            }
        }
    }

    func cancelCurrentValueLoad() {
        currentValueTask?.cancel()
        currentValueTask = nil
        loadingCurrentValue = false
    }

    func detachInline() {
        guard focus != nil else { return }
        inlineDetached = true
        invalidate()
    }

    func clearInlineDraftOnFocusLoss() {
        guard focus != nil, [.loading, .draft, .validating, .preview].contains(phase) else { return }
        requestClose()
    }

    func prepare() { if phase == .draft && !loadingCurrentValue { perform("previewSecret") } }
    func revise() {
        guard phase == .preview else { return }
        expiry?.cancel()
        confirmation = ""
        understood = false
        review = nil
        info = ""
        phase = .draft
    }
    func submit() { if canSubmit { perform("commitSecret") } }
    func check() { if phase == .ambiguous && online { perform("checkSecret") } }

    private func clearInputs() {
        expiry?.cancel()
        cancelCurrentValueLoad()
        entries = []
        confirmation = ""
        understood = false
    }

    func requestClose() {
        guard phase != .sending, !dismissRequested else { return }
        if awaitingResult && !confirmPendingChangeClose(hasReceipt: review != nil) { return }
        if owner?.secretWriter === self { owner?.secretWriter = nil }
        invalidate()
        dismissRequested = true
    }

    func invalidate() {
        guard phase != .invalid, phase != .manualCheck else { return }
        let uncertain = awaitingResult && (phase != .sending || dispatched)
        task?.cancel()
        clearInputs()
        review = nil
        phase = uncertain ? .manualCheck : .invalid
        info = uncertain ? "已清除输入和回执。请在原实例手动核对，切勿重复提交。" : "连接或目标已变化，输入已清除。请重新打开。"
        releaseWriterIfResolved()
    }

    func validate() {
        guard ![.invalid, .manualCheck, .verified, .committed].contains(phase) else { return }
        if !online { invalidate() }
    }

    private func perform(_ command: String, validatedEdits: [[String: String]]? = nil) {
        guard online else {
            invalidate()
            return
        }
        let sending = command == "commitSecret"
        let checking = command == "checkSecret"
        let loading = command == "secretKeys"
        if sending, let pending = owner?.secretWriter, pending !== self, pending.awaitingResult {
            if validatedEdits != nil {
                review = nil
                phase = .draft
            }
            info = "请先核对 " + pending.profile.name + " 中的上一笔 Secret 变更。"
            return
        }
        var changes = [[String: String]]()
        if let validatedEdits {
            changes = validatedEdits
        } else if !loading && !checking {
            do { changes = try edits() } catch {
                info = error.localizedDescription
                return
            }
        }
        phase = sending ? .sending : checking ? .checking : loading ? .loading : .validating
        info = ""
        // An existing Secret saves on the first click. The engine still binds the
        // receipt to the exact target and the same edits that passed dry-run.
        let confirmedTarget = validatedEdits == nil ? confirmation : target
        if sending {
            owner?.secretWriter = self
            dispatched = false
            clearInputs()
        }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                var body: [String: any Sendable] = [
                    "namespace": namespace, "name": name, "uid": uid,
                ]
                if loading {
                    if let focus { body["resourceVersion"] = focus.version }
                } else {
                    body["action"] = action.rawValue
                    body["resourceVersion"] = version
                    if !checking { body["edits"] = changes }
                    if sending || checking { body["token"] = review?.token }
                    if sending { body["confirmation"] = confirmedTarget }
                }
                let input = try await profile.scopedPayload(body)
                try Task.checkCancellation()
                guard online else {
                    invalidate()
                    return
                }
                if sending { dispatched = true }
                let raw = try await client.call(command, input, timeout: 18)
                try Task.checkCancellation()
                guard online else {
                    invalidate()
                    return
                }
                let reply = try JSONDecoder().decode(OpaqueReply.self, from: Data(raw.utf8))
                accept(reply, edits: changes)
            } catch {
                guard !Task.isCancelled else { return }
                guard online else {
                    invalidate()
                    return
                }
                clearInputs()
                if (sending && dispatched) || checking {
                    phase = .ambiguous
                    info = "结果待确认。请只读核对原对象，切勿重复提交。"
                } else {
                    phase = .error
                    review = nil
                    info = "未能完成请求，请刷新后重试。"
                }
                releaseWriterIfResolved()
            }
        }
    }

    private func accept(_ result: OpaqueReply, edits: [[String: String]]) {
        // A verification GET is the only remaining use for a spent receipt.
        // Don't keep old key names when that read is denied or its binding expires.
        if phase == .checking, ["rbac", "stale"].contains(result.stage) {
            invalidate()
            info =
                result.stage == "rbac"
                ? "无权核对原对象（403）。已清除键名和回执，请勿重复提交。"
                : "核对回执已失效或原对象已变化。请勿重复提交。"
            return
        }
        info = [result.error, result.hint].filter { !$0.isEmpty }.joined(separator: "  ")
        switch (phase, result.state) {
        case (.loading, "loaded") where !result.resourceVersion.isEmpty:
            if let focus, focus.version != result.resourceVersion || !result.keys.contains(focus.key) {
                invalidate()
                return
            }
            version = result.resourceVersion
            entries = result.keys.sorted().map {
                OpaqueEntry(key: $0, operation: focus?.key == $0 ? .update : .keep)
            }
            phase = .draft
            return
        case (.validating, "preview") where !result.token.isEmpty:
            func names(_ op: OpaqueEntry.Operation) -> [String] {
                if op == .keep { return entries.filter { $0.operation == .keep }.map(\.key).sorted() }
                return edits.filter { $0["operation"] == op.rawValue }.compactMap { $0["key"] }.sorted()
            }
            guard result.added.sorted() == names(.add), result.updated.sorted() == names(.update),
                result.removed.sorted() == (action == .delete ? names(.keep) : names(.remove)),
                uid.isEmpty || result.resourceVersion == version,
                Double(result.expires) > Date().timeIntervalSince1970
            else {
                invalidate()
                return
            }
            review = result
            if savesDirectly {
                perform("commitSecret", validatedEdits: edits)
                return
            }
            phase = .preview
            let delay = min(121, Double(result.expires) - Date().timeIntervalSince1970)
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, delay))) } catch { return }
                guard let self, self.phase == .preview else { return }
                self.invalidate()
                self.info = "预览已过期，已清除输入。请重新打开。"
            }
            return
        case (.validating, "error") where result.stage == "validation":
            phase = .draft
            return
        case (.sending, "committed"): phase = .committed
        case (.checking, "verified"): phase = .verified
        case (.sending, "ambiguous"), (.checking, _):
            phase = .ambiguous
        case (.sending, "error"): phase = .error
        case (.sending, _): phase = .ambiguous
        default: phase = .error
        }
        clearInputs()
        if phase != .ambiguous { review = nil }
        releaseWriterIfResolved()
        if result.stage == "auth", let owner, let index = owner.index, matches {
            owner.sessions[index].clearSensitiveSnapshots()
        }
    }

    private func releaseWriterIfResolved() {
        if !awaitingResult, owner?.secretWriter === self { owner?.secretWriter = nil }
    }
}
