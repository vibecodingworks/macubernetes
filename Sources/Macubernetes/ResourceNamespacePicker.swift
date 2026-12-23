import SwiftUI

struct ResourceNamespacePicker: View {
    let options: [String]
    @Binding var selection: Set<String>
    let loadOptions: () async -> Void
    let accessibilityID: String
    let allowsManualEntry: Bool
    @LocalState private var showing = false
    @LocalState private var query = ""
    @LocalState private var namespaceInput = ""

    private var title: String {
        switch selection.count {
        case 0: return "全部命名空间"
        case 1: return selection.first ?? ""
        default: return "\(selection.count) 个命名空间"
        }
    }

    private var matching: [String] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? options : options.filter { $0.localizedCaseInsensitiveContains(term) }
    }

    private var inputName: String {
        namespaceInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func addNamespace() {
        let name = inputName
        guard KubernetesNamespace.isValid(name) else { return }
        selection.insert(name)
        namespaceInput = ""
        query = ""
    }

    var body: some View {
        Button {
            query = ""
            namespaceInput = ""
            showing.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .frame(maxWidth: 185, alignment: .leading)
        .accessibilityLabel("命名空间")
        .accessibilityValue(title)
        .accessibilityIdentifier(accessibilityID)
        .help(selection.isEmpty ? title : selection.sorted().joined(separator: ", "))
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("命名空间").font(.callout.weight(.semibold))
                    Spacer()
                    Button("完成") { showing = false }.controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier(accessibilityID + ".done")
                }
                if options.count >= 8 || !query.isEmpty {
                    TextField("筛选命名空间", text: $query).textFieldStyle(.roundedBorder)
                }
                Button {
                    selection = []
                } label: {
                    Label("全部命名空间", systemImage: selection.isEmpty ? "checkmark.square.fill" : "square")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(selection.isEmpty ? "已选中" : "未选中")
                .accessibilityIdentifier(accessibilityID + ".all")
                Divider()
                let names = matching
                if names.isEmpty {
                    Text(query.isEmpty ? "暂无可筛选的命名空间" : "没有匹配的命名空间")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(names, id: \.self) { name in
                                Toggle(
                                    isOn: Binding(
                                        get: { selection.contains(name) },
                                        set: { checked in
                                            if checked { selection.insert(name) } else { selection.remove(name) }
                                        })
                                ) {
                                    Text(name).lineLimit(1).truncationMode(.middle).help(name)
                                }
                                .toggleStyle(.checkbox)
                                .frame(height: 25)
                                .accessibilityIdentifier(accessibilityID + "." + name)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: CGFloat(min(10, names.count) * 25))
                }
                if allowsManualEntry {
                    Divider()
                    HStack {
                        TextField("输入命名空间名称", text: $namespaceInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier(accessibilityID + ".input")
                            .onSubmit(addNamespace)
                        Button("添加", action: addNamespace)
                            .disabled(!KubernetesNamespace.isValid(inputName))
                            .accessibilityIdentifier(accessibilityID + ".add")
                    }
                    .controlSize(.small)
                    .help("没有列出命名空间的权限时，可以输入已知的命名空间名称。")
                }
            }
            .padding(12)
            .frame(width: 267)
            .task { await loadOptions() }
        }
    }
}
