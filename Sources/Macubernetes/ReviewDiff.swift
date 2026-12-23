import AppKit
import SwiftUI

struct DiffLine: Identifiable, Sendable {
    let id: Int
    let sign: String, text: String
    var color: Color {
        switch sign {
        case "+": return .khGreen
        case "−": return .red
        default: return .primary
        }
    }
    /// Exact ordered diff. Bound worst-case memory for very different large files.
    static func compute(_ old: String, _ new: String) -> [DiffLine] {
        func equal(_ x: String, _ y: String) -> Bool { x.utf8.elementsEqual(y.utf8) }
        let a = old.components(separatedBy: "\n")
        let b = new.components(separatedBy: "\n")
        var removed = Set<Int>()
        var added = Set<Int>()
        if a.count + b.count > 2500 {
            let start = zip(a, b).prefix { equal($0.0, $0.1) }.count
            let end = zip(a.dropFirst(start).reversed(), b.dropFirst(start).reversed()).prefix {
                equal($0.0, $0.1)
            }.count
            removed = Set(start..<(a.count - end))
            added = Set(start..<(b.count - end))
        } else {
            for change in b.difference(from: a, by: equal) {
                switch change {
                case .remove(let i, _, _): removed.insert(i)
                case .insert(let i, _, _): added.insert(i)
                }
            }
        }
        var lines = [DiffLine]()
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            if removed.contains(i) {
                lines.append(.init(id: lines.count, sign: "−", text: a[i]))
                i += 1
            } else if added.contains(j) {
                lines.append(.init(id: lines.count, sign: "+", text: b[j]))
                j += 1
            } else {
                guard i < a.count, j < b.count else { break }
                lines.append(.init(id: lines.count, sign: " ", text: a[i]))
                i += 1
                j += 1
            }
        }
        return lines
    }
}

struct ReviewDiff: View {
    let old: String, new: String
    var rendered: (() -> Void)? = nil
    @LocalState private var lines = [DiffLine]()
    @LocalState private var changesOnly = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("− 原内容").foregroundStyle(.red)
                Text("+ 新内容").foregroundStyle(Color.khGreen)
                Spacer()
                Toggle("只看变化", isOn: $changesOnly).controlSize(.small)
            }.font(.callout).padding(.horizontal, 14).frame(height: 32)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if lines.isEmpty {
                        ProgressView().controlSize(.small).padding()
                    } else if !lines.contains(where: { $0.sign != " " }) {
                        Text("当前文本相同").foregroundStyle(.secondary).padding()
                    }
                    ForEach(changesOnly ? lines.filter { $0.sign != " " } : lines) { line in
                        Text(line.sign + " " + line.text).font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(line.color).textSelection(.enabled)
                            .padding(.horizontal, 12).padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.color.opacity(line.sign == " " ? 0 : 0.085))
                    }
                }
            }.background(Color.surface)
        }.task(id: [Data(old.utf8), Data(new.utf8)]) {
            lines = []
            let diff = await Task.detached(priority: .userInitiated) { DiffLine.compute(old, new) }.value
            if !Task.isCancelled {
                lines = diff
                rendered?()
            }
        }
    }
}

struct ComparisonTarget: Identifiable {
    let id: UUID
    let session: String
    let title: String
    let body: String
}
struct CompareSheet: View {
    @ObservedObject var store: Workspace
    let sourceID: String, tabID: UUID
    @Environment(\.dismiss) private var dismiss
    @LocalState private var targetID: UUID?
    private func target(_ doc: ResourceDocument, _ s: Session) -> ComparisonTarget? {
        guard !doc.isLog, doc.loaded != nil, !doc.truncated, doc.error.isEmpty, !doc.body.isEmpty else {
            return nil
        }
        let stale = !s.isOnline || doc.fromEarlierConnection
        let title =
            [s.profile.name, doc.namespace, doc.name].filter { !$0.isEmpty }.joined(separator: " / ")
            + " · " + clockStamp(doc.loaded) + (stale ? " · 离线快照" : "")
        return ComparisonTarget(id: doc.id, session: s.id, title: title, body: doc.body)
    }
    var body: some View {
        VStack(spacing: 0) {
            if let source = store.sessions.first(where: { $0.id == sourceID }),
                let doc = source.documents.first(where: { $0.id == tabID }),
                let first = target(doc, source)
            {
                let options = store.sessions.filter { $0.id != sourceID }.flatMap { session in
                    session.documents.filter { $0.resource == doc.resource }.compactMap {
                        target($0, session)
                    }
                }
                VStack(alignment: .leading, spacing: 7) {
                    Text("跨实例对比").font(.headline)
                    Text(first.title).foregroundStyle(.secondary)
                    if !options.isEmpty {
                        Picker("对比", selection: $targetID) {
                            Text("选择另一实例已打开的 YAML").tag(Optional<UUID>.none)
                            ForEach(options) { Text($0.title).tag(Optional($0.id)) }
                        }
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                if let second = options.first(where: { $0.id == targetID }) {
                    ReviewDiff(old: first.body, new: second.body)
                } else {
                    ContentUnavailableView(
                        "选择同类资源", systemImage: "rectangle.split.2x1",
                        description: Text("请先在另一实例打开同类资源的完整 YAML，再从这里选择。"))
                }
            } else {
                Text("原快照已失效。").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Text("只对比已读取的脱敏快照，已隐藏字段无法比较。").foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(14)
        }.frame(width: 820, height: 560)
    }
}
