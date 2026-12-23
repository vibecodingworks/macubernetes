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

/// Only newly entered values exist in this sheet. No Secret values are fetched,
/// saved to Session, sent to diagnostics, or included in the review model.
@MainActor final class OpaqueEditor: ObservableObject, Identifiable {
    enum Phase {
        case naming, loading, draft, validating, preview, sending, checking
        case committed, verified, ambiguous, error, invalid
    }
    let id = UUID()
    let action: OpaqueAction
    let profile: Profile
    let uid: String
    let fixedNamespace: Bool
    private weak var owner: Workspace?
    private let client: EngineRPC
    private let generation, accessEpoch: UUID
    @Published private(set) var phase: Phase
    @Published private(set) var namespace: String
    @Published private(set) var name: String
    @Published private(set) var version = ""
    @Published private(set) var info = ""
    @Published private(set) var review: OpaqueReply?
    @Published var entries: [OpaqueEntry] = []
    @Published var confirmation = ""
    @Published var understood = false
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    init?(store: Workspace, action: OpaqueAction, scope: String, item: ExtraMetadata?) {
        guard let client = store.rpc, let session = store.current, session.isOnline,
            session.route == .secrets, session.currentDocument == nil,
            (action == .create) == (item == nil)
        else { return nil }
        let allowed = session.profile.namespace
        let ns = item?.namespace ?? (allowed.isEmpty ? scope : allowed)
        guard allowed.isEmpty || allowed == ns, scope.isEmpty || scope == ns,
            !Self.protectedSpace(ns)
        else { return nil }
        if let item, !Self.mayManage(item) { return nil }
        self.owner = store
        self.action = action
        self.client = client
        self.generation = session.generation
        self.accessEpoch = session.accessEpoch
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
    var busy: Bool { [.loading, .validating, .sending, .checking].contains(phase) }
    var matches: Bool {
        guard let owner, owner.rpc === client, let s = owner.current else { return false }
        return s.profile == profile && s.accessEpoch == accessEpoch && s.generation == generation
            && s.route == .secrets && s.currentDocument == nil
    }
    var online: Bool { matches && owner?.current?.isOnline == true }
    var canSubmit: Bool {
        guard phase == .preview, online, let review, !review.token.isEmpty else { return false }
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

    func prepare() { if phase == .draft { perform("previewSecret") } }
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
        entries = []
        confirmation = ""
        understood = false
    }

    func invalidate() {
        let uncertain = [.sending, .ambiguous, .checking].contains(phase)
        task?.cancel()
        clearInputs()
        review = nil
        phase = .invalid
        info = uncertain ? "目标已变化，结果待确认。请在原实例核对，切勿重复提交。" : "连接或目标已变化，输入已清除。请重新打开。"
    }

    func validate() {
        guard phase != .invalid else { return }
        guard matches else {
            invalidate()
            return
        }
        if !online && ![.sending, .ambiguous, .checking, .verified, .committed].contains(phase) {
            invalidate()
        }
    }

    private func perform(_ command: String) {
        guard online else {
            invalidate()
            return
        }
        let sending = command == "commitSecret"
        let checking = command == "checkSecret"
        let loading = command == "secretKeys"
        var changes = [[String: String]]()
        if !loading && !checking {
            do { changes = try edits() } catch {
                info = error.localizedDescription
                return
            }
        }
        phase = sending ? .sending : checking ? .checking : loading ? .loading : .validating
        info = ""
        let typed = confirmation
        if sending {
            owner?.secretWriter = self
            clearInputs()
        }
        task = Task { [weak self] in
            guard let self else { return }
            var invoked = false
            do {
                let runtime = try await profile.runtimePayload()
                try Task.checkCancellation()
                guard online else {
                    invalidate()
                    return
                }
                var body: [String: Any] = [
                    "profile": try JSONSerialization.jsonObject(with: Data(runtime.utf8)),
                    "namespace": namespace, "name": name, "uid": uid,
                ]
                if !loading {
                    body["action"] = action.rawValue
                    body["resourceVersion"] = version
                    if !checking { body["edits"] = changes }
                    if sending || checking { body["token"] = review?.token }
                    if sending { body["confirmation"] = typed }
                }
                let input = String(
                    decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
                invoked = true
                let raw = try await client.call(command, input, timeout: 18)
                try Task.checkCancellation()
                guard matches && (online || sending || checking) else {
                    invalidate()
                    return
                }
                let reply = try JSONDecoder().decode(OpaqueReply.self, from: Data(raw.utf8))
                accept(reply)
            } catch {
                guard !Task.isCancelled else { return }
                clearInputs()
                if (sending && invoked) || checking {
                    phase = .ambiguous
                    info = "结果待确认。请只读核对原对象，切勿重复提交。"
                } else {
                    phase = .error
                    review = nil
                    info = "未能完成请求，请刷新后重试。"
                }
            }
        }
    }

    private func accept(_ result: OpaqueReply) {
        info = [result.error, result.hint].filter { !$0.isEmpty }.joined(separator: "  ")
        switch (phase, result.state) {
        case (.loading, "loaded") where !result.resourceVersion.isEmpty:
            version = result.resourceVersion
            entries = result.keys.sorted().map { OpaqueEntry(key: $0, operation: .keep) }
            phase = .draft
            return
        case (.validating, "preview") where !result.token.isEmpty:
            func names(_ op: OpaqueEntry.Operation) -> [String] {
                entries.filter { $0.operation == op }.map(\.key).sorted()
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
        if result.stage == "auth", let owner, let index = owner.index, matches {
            owner.sessions[index].clearSensitiveSnapshots()
        }
    }
}
