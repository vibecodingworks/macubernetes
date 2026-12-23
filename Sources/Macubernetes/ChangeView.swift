import AppKit
import SwiftUI

struct ChangeView: View {
    @ObservedObject var model: ChangeWindow
    private var title: String {
        switch model.phase {
        case "sending": return "正在提交…"
        case "loading": return "正在读取可编辑的 YAML…"
        case "validating": return "正在请求服务端预览…"
        case "checking": return "正在核对服务端状态…"
        case "preview": return "确认变更"
        case "ambiguous", "unverified": return "结果待确认"
        case "verified": return "已核对服务端状态"
        case "committed": return "服务端已接受变更"
        case "invalid": return "连接已过期"
        case "error": return "操作未完成"
        default: return model.action.title
        }
    }
    private var instruction: String {
        switch model.action {
        case .scale: return "设置期望副本数。缩至 0 会停止全部副本。"
        case .restart: return "将更新 Pod 模板中的重启时间。实际进度取决于工作负载的更新策略。"
        case .apply: return "仅修改 spec 或标签。服务端会检查当前版本。"
        case .delete: return "删除此对象会影响它管理的 Pod。请先检查依赖和恢复方案。"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title).font(.headline)
                    if model.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Text(model.profile.name + " · " + model.profile.context).lineLimit(1).truncationMode(
                        .middle
                    )
                    .textSelection(.enabled)
                }
                HStack {
                    Text(model.resource + " / " + model.target).font(.callout.monospaced()).textSelection(
                        .enabled)
                    Spacer()
                    if !model.version.isEmpty { Text("版本 " + model.version).font(.callout.monospacedDigit()) }
                }
                Text("UID " + model.uid).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }.padding(14)
            Divider()
            if model.phase == "draft" {
                HStack {
                    Text(instruction).font(.callout)
                    Spacer()
                    if model.action == .scale {
                        TextField("副本数", text: $model.replicas).frame(width: 100)
                    }
                }.padding(14)
                Divider()
                if model.action == .apply {
                    YAMLWorkbench(text: $model.yaml, editable: true, rpc: model.rpc)
                } else {
                    YAMLWorkbench(text: .constant(model.initial), editable: false, rpc: nil)
                }
            } else if let reply = model.preview {
                ReviewDiff(old: reply.before, new: reply.after) { model.previewVisible = true }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: model.busy ? "hourglass" : "exclamationmark.triangle").font(.largeTitle)
                    Text(title)
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if !model.info.isEmpty {
                    Text(model.info).font(.callout).textSelection(.enabled).lineLimit(4).help(model.info)
                }
                if model.phase == "preview" {
                    if model.action == .delete {
                        Toggle("我已核对目标及恢复方案，确认删除此工作负载", isOn: $model.deletionAcknowledged)
                    }
                    TextField("输入 \(model.target) 确认", text: $model.confirmation).textFieldStyle(
                        .roundedBorder)
                }
                HStack(spacing: 10) {
                    Button(
                        model.terminal || model.phase == "ambiguous" || model.phase == "unverified"
                            ? "关闭" : "取消"
                    ) { model.window?.performClose(nil) }
                    .disabled(model.phase == "sending").keyboardShortcut(.cancelAction)
                    Spacer()
                    switch model.phase {
                    case "draft":
                        Button("服务端预览") { model.prepare() }.buttonStyle(.borderedProminent).disabled(
                            !model.canPreview)
                    case "preview":
                        Button("返回编辑") { model.revise() }
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let remaining =
                                (model.preview?.expires ?? 0) - Int64(context.date.timeIntervalSince1970)
                            HStack(spacing: 12) {
                                Text(remaining > 0 ? "预览剩余 \(remaining) 秒" : "预览已过期").monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Button(
                                    model.action == .delete ? "删除" : "提交变更",
                                    role: model.action == .delete ? .destructive : nil
                                ) {
                                    model.submit()
                                }.buttonStyle(.borderedProminent).disabled(!model.canSubmit || remaining <= 0)
                            }
                        }
                    case "ambiguous", "unverified":
                        Text("不会自动重试").foregroundStyle(.secondary)
                        Button("只读核对结果") { model.check() }
                    default: EmptyView()
                    }
                }
            }.padding(14)
        }
    }
}
