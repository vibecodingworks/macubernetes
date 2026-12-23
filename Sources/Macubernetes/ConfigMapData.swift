import SwiftUI

struct ConfigMapData: Decodable, Sendable {
    let immutable: Bool
    let text: [String: String]
    let protected, binary: [String]
}

struct ConfigMapDraft {
    struct Entry: Identifiable {
        let id = UUID()
        var key: String
        var value: String
    }

    let original: ConfigMapData
    var entries: [Entry]

    init(_ data: ConfigMapData) {
        original = data
        entries = data.text.keys.sorted().map { Entry(key: $0, value: data.text[$0] ?? "") }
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
    let edit: ((String) -> Void)?
    @LocalState private var expanded = Set<String>()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if data.immutable {
                    Label("不可变 ConfigMap", systemImage: "lock")
                        .foregroundStyle(.secondary).padding(.bottom, 8)
                }
                if data.text.isEmpty && data.protected.isEmpty && data.binary.isEmpty {
                    Text("此 ConfigMap 没有数据").foregroundStyle(.secondary)
                }
                ForEach(data.text.keys.sorted(), id: \.self) { key in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { expanded.contains(key) },
                                set: { if $0 { expanded.insert(key) } else { expanded.remove(key) } }
                            )
                        ) {
                            if let value = data.text[key] {
                                Group {
                                    if value.isEmpty {
                                        Text("空值").foregroundStyle(.secondary)
                                    } else {
                                        Text(verbatim: value).monospaced().textSelection(.enabled)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(9).background(
                                    .primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 5)
                                )
                                .padding(.top, 5)
                            }
                        } label: {
                            Text(verbatim: key).monospaced().lineLimit(1).truncationMode(.middle).help(key)
                        }
                        if let edit {
                            Button {
                                edit(key)
                            } label: {
                                Image(systemName: "pencil")
                            }.buttonStyle(.borderless).help("编辑 " + key).accessibilityLabel("编辑 " + key)
                        }
                    }.padding(.vertical, 9)
                    Divider()
                }
                ConfigMapProtectedRows(data: data)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityIdentifier("configmap.values")
    }
}

struct ConfigMapDraftView: View {
    @ObservedObject var model: ChangeWindow
    @LocalState private var editing: UUID?

    var body: some View {
        if let draft = model.configMapDraft {
            if draft.original.immutable {
                ConfigMapValuesView(data: draft.original, edit: nil)
            } else {
                ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("数据").fontWeight(.medium)
                            Spacer()
                            Button {
                                let entry = ConfigMapDraft.Entry(key: "", value: "")
                                model.configMapDraft?.entries.insert(entry, at: 0)
                                editing = entry.id
                                proxy.scrollTo(entry.id)
                            } label: {
                                Label("添加键", systemImage: "plus")
                            }.accessibilityIdentifier("configmap.addKey")
                        }.padding(14)
                        Divider()
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(draft.entries) { entry in
                                    let active = editing == entry.id
                                    DisclosureGroup(
                                        isExpanded: Binding(
                                            get: { editing == entry.id },
                                            set: { editing = $0 ? entry.id : nil }
                                        )
                                    ) {
                                        if active {
                                            fields(entry)
                                        }
                                    } label: {
                                        Text(verbatim: entry.key.isEmpty ? "新键" : entry.key)
                                            .monospaced().lineLimit(1).truncationMode(.middle)
                                    }.padding(.vertical, 9).id(entry.id)
                                    Divider()
                                }
                                ConfigMapProtectedRows(data: draft.original)
                            }.padding(.horizontal, 14)
                        }
                        if draft.values == nil {
                            Text("键名必须唯一，只能使用英文字母、数字、点、短横线和下划线。")
                                .font(.callout).foregroundStyle(.secondary).padding(14)
                        }
                    }
                    .onChange(of: model.configMapKey, initial: true) { _, key in
                        guard let key, let entry = draft.entries.first(where: { $0.key == key }) else { return }
                        editing = entry.id
                        proxy.scrollTo(entry.id, anchor: .top)
                    }
                }
            }
        }
    }

    private func fields(_ entry: ConfigMapDraft.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("键名", text: binding(entry, \.key)).textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled().accessibilityIdentifier("configmap.key")
                Button("移除此键", systemImage: "trash", role: .destructive) {
                    model.configMapDraft?.entries.removeAll { $0.id == entry.id }
                    editing = nil
                }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("移除 " + entry.key)
            }
            TextEditor(text: binding(entry, \.value)).font(.body.monospaced())
                .autocorrectionDisabled()
                .frame(minHeight: 105, idealHeight: 145)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.13)))
                .accessibilityLabel("值").accessibilityIdentifier("configmap.value")
        }.padding(.vertical, 8)
    }

    private func binding(
        _ entry: ConfigMapDraft.Entry, _ path: WritableKeyPath<ConfigMapDraft.Entry, String>
    ) -> Binding<String> {
        Binding {
            model.configMapDraft?.entries.first { $0.id == entry.id }?[keyPath: path] ?? entry[keyPath: path]
        } set: { value in
            guard model.phase == "draft",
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
