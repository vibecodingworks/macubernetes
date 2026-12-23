import SwiftUI

/// Replaces one key in the panel that already shows the key name. The editor
/// never uses the read-only reveal's plaintext as initial state.
struct SecretInlineEditor: View {
    @ObservedObject var model: OpaqueEditor
    let close: (_ reloadKeys: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            switch model.phase {
            case .loading: busy("正在检查键名和版本…")
            case .draft:
                if let row = model.entries.first(where: { $0.key == model.focus?.key }) { draft(row) }
            case .validating: busy("正在请求服务端预览…")
            case .preview: preview
            case .sending: busy("正在提交，请勿重复操作…")
            case .checking: busy("正在只读核对结果…")
            case .ambiguous:
                status("结果待确认，请勿重新提交", "questionmark.circle")
            case .manualCheck:
                status("请在原实例手动核对结果", "exclamationmark.triangle")
            case .committed: status("已保存", "checkmark.circle")
            case .verified: status("已核对服务端状态", "checkmark.circle")
            case .invalid: status("此操作已失效", "lock")
            case .error: status("未能完成操作", "exclamationmark.triangle")
            case .naming: EmptyView()
            }
            if !model.info.isEmpty {
                Text(model.info).font(.caption).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
            }
            actions
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 5))
        .font(.callout)
        .controlSize(.small)
        .privacySensitive()
    }

    @ViewBuilder private func draft(_ row: OpaqueEntry) -> some View {
        let id = row.id
        HStack(spacing: 8) {
            Button("载入当前值", systemImage: "arrow.down.circle") { model.loadCurrentValue() }
                .disabled(row.empty || !row.value.isEmpty || model.loadingCurrentValue)
                .help("明确载入当前键的值。草稿会在失焦、取消或离开时清除")
                .accessibilityIdentifier("secret.key.loadCurrent")
            if model.loadingCurrentValue { ProgressView().controlSize(.mini) }
            Spacer(minLength: 4)
            if !row.empty {
                Picker(
                    "编码",
                    selection: Binding(
                        get: { entry(id)?.base64 ?? false },
                        set: { next in
                            update(id) {
                                $0.value = ""
                                $0.base64 = next
                            }
                        }
                    )
                ) {
                    Text("UTF-8").tag(false)
                    Text("Base64").tag(true)
                }
                .labelsHidden()
                .frame(width: 92)
                .disabled(model.loadingCurrentValue)
            }
            Toggle(
                "写入空值",
                isOn: Binding(
                    get: { entry(id)?.empty ?? false },
                    set: { next in
                        update(id) {
                            $0.value = ""
                            $0.empty = next
                        }
                    }
                )
            )
            .disabled(model.loadingCurrentValue)
        }
        if row.empty {
            Text("将写入 0 字节").font(.caption).foregroundStyle(.secondary)
        } else {
            ZStack(alignment: .topLeading) {
                TextEditor(
                    text: Binding(
                        get: { entry(id)?.value ?? "" },
                        set: { next in update(id) { $0.value = next } }
                    )
                )
                .scrollContentBackground(.hidden)
                .autocorrectionDisabled()
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 74, idealHeight: 92, maxHeight: 132)
                .disabled(model.loadingCurrentValue)
                .accessibilityLabel("新值")
                .accessibilityIdentifier("secret.key.newValue")
                if row.value.isEmpty {
                    Text("输入新值，可使用多行文本").font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 7).padding(.top, 6).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        }
    }

    private func entry(_ id: UUID) -> OpaqueEntry? {
        model.entries.first { $0.id == id }
    }

    private func update(_ id: UUID, _ edit: (inout OpaqueEntry) -> Void) {
        guard model.phase == .draft, model.online, !model.loadingCurrentValue,
            let index = model.entries.firstIndex(where: { $0.id == id })
        else { return }
        edit(&model.entries[index])
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("服务端预览 · 仅显示键名", systemImage: "checkmark.shield").fontWeight(.medium)
            if let key = model.review?.updated.first {
                HStack(spacing: 8) {
                    Text("替换").foregroundStyle(Color.accentColor)
                    Text(verbatim: key).monospaced().lineLimit(1).truncationMode(.middle)
                }
            }
            Text(verbatim: model.profile.name + " · " + model.profile.context + " · " + model.target)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            TextField("输入 " + model.target + " 确认", text: $model.confirmation)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityIdentifier("secret.key.confirmation")
        }
        .accessibilityIdentifier("secret.key.preview")
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            switch model.phase {
            case .loading, .validating:
                Button("取消") { finish() }
            case .draft:
                Button("取消") { finish() }.accessibilityIdentifier("secret.key.cancel")
                Button("保存…") { model.prepare() }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        !model.online || model.loadingCurrentValue
                            || !model.entries.contains {
                                $0.key == model.focus?.key && ($0.empty || !$0.value.isEmpty)
                            }
                    )
                    .help("检查服务端预览，确认后再提交")
                    .accessibilityIdentifier("secret.key.save")
            case .preview:
                Button("返回编辑") { model.revise() }
                Button("取消") { finish() }.accessibilityIdentifier("secret.key.cancel")
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = max(0, (model.review?.expires ?? 0) - Int64(context.date.timeIntervalSince1970))
                    HStack(spacing: 8) {
                        Text("剩余 \(left) 秒").monospacedDigit().foregroundStyle(.secondary)
                        Button("确认保存") { model.submit() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canSubmit || left == 0)
                            .accessibilityIdentifier("secret.key.commit")
                    }
                }
            case .ambiguous:
                Button("关闭") { finish() }
                Button("只读核对结果") { model.check() }.disabled(!model.online)
            case .manualCheck, .committed, .verified, .invalid, .error:
                Button("关闭") { finish() }
            default: EmptyView()
            }
        }
    }

    private func finish() {
        let reload = [.committed, .verified, .invalid].contains(model.phase)
        model.requestClose()
        if model.dismissRequested { close(reload) }
    }

    private func busy(_ label: String) -> some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini)
            Text(label).foregroundStyle(.secondary)
        }
    }

    private func status(_ label: String, _ symbol: String) -> some View {
        Label(label, systemImage: symbol).fontWeight(.medium)
    }
}

struct DetachedSecretNotice: View {
    @ObservedObject var model: OpaqueEditor

    var body: some View {
        if model.inlineDetached && model.awaitingResult {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label(
                        "Secret 结果待确认 · " + model.profile.name + " / " + model.target,
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(Color.khOrange)
                    .lineLimit(1)
                    Spacer()
                    Button("关闭提示") { model.requestClose() }
                }
                Text(model.info).foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }
}
