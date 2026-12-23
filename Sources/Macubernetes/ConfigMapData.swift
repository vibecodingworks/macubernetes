import SwiftUI

struct ConfigMapData: Decodable, Sendable {
    let immutable: Bool
    let text: [String: String]
    let protected, binary: [String]
}

struct ConfigMapDraft {
    struct Entry: Identifiable {
        let id: String
        var key: String
        var value: String

        init(id: String = "new:" + UUID().uuidString, key: String, value: String) {
            self.id = id
            self.key = key
            self.value = value
        }
    }

    let original: ConfigMapData
    var entries: [Entry]

    init(_ data: ConfigMapData) {
        original = data
        entries = data.text.keys.sorted().map { Entry(id: "key:" + $0, key: $0, value: data.text[$0] ?? "") }
    }

    var changed: Bool {
        entries.count != original.text.count
            || entries.contains { entry in
                guard let before = original.text[entry.key] else { return true }
                return !before.utf8.elementsEqual(entry.value.utf8)
            } || Set(entries.map(\.key)).count != entries.count
    }

    var values: [String: String]? {
        guard !original.immutable else { return nil }
        let reserved = Set(original.protected + original.binary)
        var values: [String: String] = [:]
        for entry in entries {
            let key = entry.key
            guard key.utf8.count <= 253, key != ".", !key.hasPrefix(".."),
                key.range(of: "\\A[A-Za-z0-9._-]+\\z", options: .regularExpression) != nil,
                !reserved.contains(key), values.updateValue(entry.value, forKey: key) == nil
            else { return nil }
        }
        return values
    }
}

struct ConfigMapValuesView: View {
    let data: ConfigMapData
    var model: ChangeWindow?
    var edit: ((String?) -> ChangeWindow?)?
    @LocalState private var expanded = Set<String>()
    @LocalState private var editing: String?
    @LocalState private var beforeEdit: ConfigMapDraft.Entry?

    var body: some View {
        let draft = model?.configMapDraft
        let entries = draft?.entries ?? ConfigMapDraft(data).entries
        VStack(alignment: .leading, spacing: 0) {
            if edit != nil || data.immutable {
                HStack {
                    if data.immutable {
                        Label("不可变 ConfigMap", systemImage: "lock").foregroundStyle(.secondary)
                    } else {
                        Text("键值").fontWeight(.medium)
                        Spacer(minLength: 0)
                        Button {
                            guard let target = edit?(nil) else { return }
                            let entry = ConfigMapDraft.Entry(key: "", value: "")
                            target.configMapDraft?.entries.insert(entry, at: 0)
                            select(entry, preserveOriginal: false)
                        } label: {
                            Label("添加键", systemImage: "plus")
                        }.buttonStyle(.borderless).accessibilityIdentifier("configmap.addKey")
                    }
                }.padding(.horizontal, 14).frame(height: 32)
                Divider()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if entries.isEmpty && data.protected.isEmpty && data.binary.isEmpty {
                        Text("此 ConfigMap 没有数据").foregroundStyle(.secondary).padding(.vertical, 12)
                    }
                    ForEach(entries) { entry in
                        row(entry)
                        Divider()
                    }
                    ConfigMapProtectedRows(data: data)
                }
                .padding(.horizontal, 14).frame(maxWidth: .infinity, alignment: .leading)
            }
            if draft != nil && draft?.values == nil {
                Text("键名必须唯一，只能使用英文字母、数字、点、短横线和下划线。")
                    .font(.callout).foregroundStyle(.secondary).padding(10)
            }
        }
        .onChange(of: model?.configMapKey, initial: true) { _, key in
            guard let key, let entry = entries.first(where: { $0.key == key }), editing != entry.id else {
                return
            }
            select(entry)
        }
        .onChange(of: model?.id) { _, id in
            if id == nil {
                editing = nil
                beforeEdit = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("ConfigMap 键值")
        .accessibilityIdentifier("configmap.values")
    }

    private func select(_ entry: ConfigMapDraft.Entry, preserveOriginal: Bool = true) {
        editing = entry.id
        expanded.insert(entry.id)
        beforeEdit = preserveOriginal ? entry : nil
    }

    private func row(_ entry: ConfigMapDraft.Entry) -> some View {
        let active = editing == entry.id && model != nil
        let showing = active || expanded.contains(entry.id)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Button {
                    if active { editing = nil; beforeEdit = nil }
                    if showing { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: showing ? "chevron.down" : "chevron.right").font(.caption2)
                            .foregroundStyle(.secondary).frame(width: 11)
                        Text(verbatim: entry.key.isEmpty ? "新键" : entry.key)
                            .monospaced().lineLimit(1).truncationMode(.middle)
                    }
                }
                .buttonStyle(.plain)
                .help(showing ? "收起 " + entry.key : "查看 " + entry.key)
                .accessibilityIdentifier("configmap.viewKey." + entry.id)
                if !showing, let line = entry.value.split(separator: "\n", omittingEmptySubsequences: false).first {
                    Text(verbatim: String(line.prefix(160))).monospaced().foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
                if edit != nil && !active {
                    Button {
                        guard edit?(entry.key) != nil else { return }
                        select(entry)
                    } label: {
                        Image(systemName: "pencil")
                    }.buttonStyle(.borderless)
                        .help("编辑 " + entry.key).accessibilityLabel("编辑 " + entry.key)
                        .accessibilityIdentifier("configmap.editKey." + entry.id)
                }
            }
            if active, let model {
                fields(entry, model).disabled(edit == nil)
            } else if showing {
                Group {
                    if entry.value.isEmpty {
                        Text("空值").foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: entry.value).monospaced().textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 5))
            }
        }.padding(.vertical, 7)
    }

    private func fields(_ entry: ConfigMapDraft.Entry, _ model: ChangeWindow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("键名", text: binding(model, entry, \.key)).textFieldStyle(.roundedBorder)
                .autocorrectionDisabled().accessibilityIdentifier("configmap.key")
            TextEditor(text: binding(model, entry, \.value)).font(.body.monospaced())
                .autocorrectionDisabled().frame(minHeight: 105, idealHeight: 145)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.13)))
                .accessibilityLabel("值").accessibilityIdentifier("configmap.value")
            HStack {
                Button("移除此键", systemImage: "trash", role: .destructive) {
                    model.configMapDraft?.entries.removeAll { $0.id == entry.id }
                    finish()
                }.labelStyle(.iconOnly).buttonStyle(.borderless).help("移除 " + entry.key)
                Spacer()
                Button("取消") {
                    if let beforeEdit, let i = model.configMapDraft?.entries.firstIndex(where: { $0.id == entry.id }) {
                        model.configMapDraft?.entries[i] = beforeEdit
                    } else {
                        model.configMapDraft?.entries.removeAll { $0.id == entry.id }
                    }
                    finish()
                }.buttonStyle(.borderless)
                Button("收起编辑") { finish() }.buttonStyle(.borderless)
            }
        }.padding(.vertical, 5)
    }

    private func finish() {
        editing = nil
        beforeEdit = nil
    }

    private func binding(
        _ model: ChangeWindow, _ entry: ConfigMapDraft.Entry, _ path: WritableKeyPath<ConfigMapDraft.Entry, String>
    ) -> Binding<String> {
        Binding {
            model.configMapDraft?.entries.first { $0.id == entry.id }?[keyPath: path] ?? entry[keyPath: path]
        } set: { value in
            guard model.phase == "draft", !model.outdated,
                let i = model.configMapDraft?.entries.firstIndex(where: { $0.id == entry.id })
            else { return }
            model.configMapDraft?.entries[i][keyPath: path] = value
        }
    }
}

private struct ConfigMapProtectedRows: View {
    let data: ConfigMapData

    var body: some View {
        rows(data.protected, "受保护")
        rows(data.binary, "二进制 · 受保护")
    }

    private func rows(_ keys: [String], _ label: String) -> some View {
        ForEach(keys, id: \.self) { key in
            HStack {
                Text(verbatim: key).monospaced().lineLimit(1).truncationMode(.middle).help(key)
                Spacer()
                Label(label, systemImage: "lock").foregroundStyle(.secondary)
            }.padding(.vertical, 9)
            Divider()
        }
    }
}
