import AppKit
import SwiftUI

struct OpaqueSheet: View {
    @ObservedObject var model: OpaqueEditor
    @ObservedObject var store: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(model.action.title, systemImage: "lock").font(.headline)
                    Spacer()
                    Text(model.profile.name + " · " + model.profile.context)
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                if model.phase != .naming {
                    Text(model.target).font(.callout.monospaced()).lineLimit(2).textSelection(.enabled)
                    if !model.uid.isEmpty {
                        Text("UID " + model.uid + (model.version.isEmpty ? "" : "  ·  版本 " + model.version))
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }.padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                if !model.info.isEmpty {
                    Text(model.info).font(.callout).foregroundStyle(.secondary).lineLimit(4).help(model.info)
                }
                if model.phase == .preview {
                    if model.action == .delete {
                        Toggle("确认删除整个 Secret，使用它的工作负载可能无法启动。", isOn: $model.understood)
                    }
                    TextField("输入 " + model.target + " 确认", text: $model.confirmation)
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                }
                HStack(spacing: 10) {
                    Button(
                        [.naming, .loading, .draft, .validating, .preview].contains(model.phase) ? "取消" : "关闭"
                    ) {
                        model.requestClose()
                    }.keyboardShortcut(.cancelAction).disabled(model.phase == .sending)
                    Spacer()
                    actions
                }
            }.padding(16)
        }
        .frame(width: 688, height: model.phase == .naming ? 278 : 498)
        .interactiveDismissDisabled(model.awaitingResult)
        .onChange(of: model.dismissRequested) { _, requested in
            if requested { dismiss() }
        }
        .onAppear { if model.phase == .loading { model.begin() } }
        .onDisappear { model.invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            model.cancelCurrentValueLoad()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            model.cancelCurrentValueLoad()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
        ) { _ in model.invalidate() }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.sessionDidResignActiveNotification)
        ) { _ in model.invalidate() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .naming:
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                    GridRow {
                        Text("命名空间")
                        if model.fixedNamespace {
                            Text(model.namespace).monospaced()
                        } else {
                            TextField(
                                "例如 default", text: Binding(get: { model.namespace }, set: model.setNamespace))
                        }
                    }
                    GridRow {
                        Text("名称")
                        TextField("例如 api-settings", text: Binding(get: { model.name }, set: model.setName))
                    }
                }.textFieldStyle(.roundedBorder).autocorrectionDisabled()
                Text("仅新建普通 Opaque Secret，不覆盖同名对象。系统命名空间和保留名称不可用。")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(18)
        case .draft:
            if model.action == .delete {
                VStack(alignment: .leading, spacing: 10) {
                    Label("即将删除整个 Secret，无法撤销。请确认已有备份。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    keyList("包含的键", model.entries.map(\.key))
                }.padding(16)
            } else {
                entries
            }
        case .preview:
            if let review = model.review {
                VStack(alignment: .leading, spacing: 9) {
                    Label("服务端预览 · 仅显示键名", systemImage: "checkmark.shield").fontWeight(.medium)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            if model.action == .delete {
                                Text("删除整个 Secret").foregroundStyle(.red)
                            }
                            keyRows("新增", review.added, .khGreen)
                            keyRows("替换", review.updated, .accentColor)
                            keyRows("移除", review.removed, .red)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(16)
            }
        case .loading: pending("正在检查类型、权限和键名…")
        case .validating: pending("正在请求服务端预览…")
        case .sending: pending("正在提交，请勿重复操作…")
        case .checking: pending("正在只读核对结果…")
        case .ambiguous: status("结果待确认，请勿重新提交", "questionmark.circle")
        case .manualCheck: status("结果待确认，请手动核对原实例", "exclamationmark.triangle")
        case .committed: status("服务端已接受变更", "checkmark.circle")
        case .verified: status("已核对服务端状态", "checkmark.circle")
        case .invalid: status("此操作已失效", "lock")
        case .error: status("未能完成操作", "exclamationmark.triangle")
        }
    }

    private func pending(_ text: String) -> some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(text)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func status(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.headline)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func keyList(_ title: String, _ keys: [String]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading) {
                Text(title + " · " + String(keys.count)).foregroundStyle(.secondary)
                ForEach(keys, id: \.self) { Text(verbatim: $0).monospaced() }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func keyRows(_ title: String, _ keys: [String], _ color: Color) -> some View {
        ForEach(keys, id: \.self) { key in
            HStack(alignment: .top, spacing: 12) {
                Text(title).foregroundStyle(color)
                Text(verbatim: key).font(.callout.monospaced())
            }
        }
    }

    private var entries: some View {
        let fields = model.entries.filter { model.focus == nil || model.focus?.key == $0.key }
        return VStack(alignment: .leading, spacing: 10) {
            if model.focus == nil {
                HStack {
                    Text("未修改的键保留原值。").foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        model.entries.insert(OpaqueEntry(), at: 0)
                    } label: {
                        Label("添加键", systemImage: "plus")
                    }
                    .disabled(model.entries.filter { $0.operation != .keep }.count >= 64)
                }
            }
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(fields) { field in
                        entryRow(field)
                        Divider()
                    }
                }
            }
            Text("UTF-8 支持多行文本。二进制数据使用标准 Base64。每次最多变更 64 个键、512 KiB。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16)
    }

    private func entryRow(_ field: OpaqueEntry) -> OpaqueRow {
        let binding = Binding<OpaqueEntry>(
            get: { model.entries.first(where: { $0.id == field.id }) ?? OpaqueEntry() },
            set: { next in
                guard model.phase == .draft, let i = model.entries.firstIndex(where: { $0.id == field.id })
                else { return }
                model.entries[i] = next
            })
        let loadCurrent: (() -> Void)? = model.focus == nil ? nil : { model.loadCurrentValue() }
        return OpaqueRow(
            row: binding, discard: { model.entries.removeAll { $0.id == field.id } },
            loadCurrent: loadCurrent, loadingCurrent: model.loadingCurrentValue)
    }

    @ViewBuilder private var actions: some View {
        switch model.phase {
        case .naming:
            Button("填写键值") { model.begin() }.buttonStyle(.borderedProminent)
                .disabled(!OpaqueEditor.validTarget(model.namespace, model.name))
        case .draft:
            Button("服务端预览") { model.prepare() }.buttonStyle(.borderedProminent)
                .disabled(
                    !model.online || model.loadingCurrentValue
                        || (model.action != .delete && !model.entries.contains { $0.operation != .keep }))
        case .preview:
            Button("返回编辑") { model.revise() }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, (model.review?.expires ?? 0) - Int64(context.date.timeIntervalSince1970))
                HStack {
                    Text("剩余 \(left) 秒").monospacedDigit().foregroundStyle(.secondary)
                    Button(
                        model.action == .delete ? "删除 Secret" : "提交变更",
                        role: model.action == .delete ? .destructive : nil
                    ) {
                        model.submit()
                    }.buttonStyle(.borderedProminent).disabled(!model.canSubmit || left == 0)
                }
            }
        case .ambiguous:
            if !model.online { Text("等待原连接恢复").foregroundStyle(.secondary) }
            Button("只读核对结果") { model.check() }.disabled(!model.online)
        default: EmptyView()
        }
    }
}

private struct OpaqueRow: View {
    @Binding var row: OpaqueEntry
    let discard: () -> Void
    let loadCurrent: (() -> Void)?
    let loadingCurrent: Bool
    @LocalState private var showsValue = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if row.operation == .add {
                    TextField("键名", text: $row.key).autocorrectionDisabled()
                    Button("移除新键", systemImage: "minus.circle", action: discard)
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                } else {
                    Text(verbatim: row.key).font(.callout.monospaced()).strikethrough(
                        row.operation == .remove
                    )
                    .lineLimit(2).help(row.key)
                    Spacer()
                    Picker("操作", selection: Binding(get: { row.operation }, set: { row.choose($0) })) {
                        Text("保留").tag(OpaqueEntry.Operation.keep)
                        Text("替换").tag(OpaqueEntry.Operation.update)
                        Text("移除").tag(OpaqueEntry.Operation.remove)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 175)
                }
            }
            if row.operation == .add || row.operation == .update {
                HStack(spacing: 8) {
                    if let loadCurrent, !row.empty {
                        Button("载入当前值", systemImage: "arrow.down.circle") {
                            showsValue = true
                            loadCurrent()
                        }.disabled(!row.value.isEmpty || loadingCurrent)
                    }
                    if loadingCurrent { ProgressView().controlSize(.mini) }
                    Spacer()
                    if !row.empty {
                        Button(showsValue ? "隐藏值" : "展开编辑", systemImage: showsValue ? "eye.slash" : "eye") {
                            showsValue.toggle()
                        }
                        .disabled(loadingCurrent)
                        Picker(
                            "编码",
                            selection: Binding(
                                get: { row.base64 },
                                set: {
                                    row.value = ""
                                    row.base64 = $0
                                })
                        ) {
                            Text("UTF-8").tag(false)
                            Text("Base64").tag(true)
                        }.labelsHidden().frame(width: 100).disabled(loadingCurrent)
                    }
                    Toggle(
                        "写入空值",
                        isOn: Binding(
                            get: { row.empty },
                            set: {
                                row.value = ""
                                row.empty = $0
                            })
                    ).disabled(loadingCurrent)
                }
                if row.empty {
                    Text("将写入 0 字节").foregroundStyle(.secondary)
                } else if showsValue {
                    TextEditor(text: $row.value)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 96, maxHeight: 160)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                        .privacySensitive().autocorrectionDisabled().disabled(loadingCurrent)
                        .accessibilityLabel("新值")
                } else if row.value.contains(where: \.isNewline) {
                    Text("多行值已隐藏").foregroundStyle(.secondary)
                } else {
                    SecureField("新值", text: $row.value)
                        .privacySensitive().autocorrectionDisabled().disabled(loadingCurrent)
                }
            }
        }.textFieldStyle(.roundedBorder).controlSize(.small)
            .disabled(loadingCurrent)
            .onChange(of: row.operation) { _, _ in showsValue = false }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                showsValue = false
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                showsValue = false
            }
    }
}
