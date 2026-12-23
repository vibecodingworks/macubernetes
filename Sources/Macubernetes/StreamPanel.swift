import SwiftTerm
import SwiftUI

private struct ShellSurface: NSViewRepresentable {
    let stream: PodStream
    func makeNSView(context: Context) -> TerminalView { stream.terminal }
    func updateNSView(_ view: TerminalView, context: Context) {}
}

struct StreamPanel: View {
    @ObservedObject var stream: PodStream
    var body: some View {
        if stream.kind == .terminal {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if stream.phase == .initial {
                        Picker("容器", selection: $stream.container) {
                            ForEach(stream.pod.containers ?? [], id: \.self) { Text($0).tag($0) }
                        }.frame(maxWidth: 260)
                        Picker("Shell", selection: $stream.shell) {
                            Text("/bin/sh").tag("/bin/sh")
                            Text("/bin/bash").tag("/bin/bash")
                        }.frame(width: 170)
                        Spacer()
                    } else {
                        Text(stream.container).fontWeight(.medium).lineLimit(1)
                        Text(stream.shell).foregroundStyle(.secondary)
                        Spacer()
                        status
                    }
                    action
                }.frame(height: 48).padding(.horizontal, 14)
                Divider()
                if stream.phase == .initial {
                    VStack(spacing: 12) {
                        Image(systemName: "terminal").font(.system(size: 32)).foregroundStyle(.secondary)
                        Text(stream.pod.name).font(.headline).textSelection(.enabled)
                        Text(stream.profile.name + "  /  " + stream.pod.namespace).foregroundStyle(.secondary)
                        Text(stream.profile.demo ? "实验终端仅模拟少量命令。输入 help 查看。" : "输入会在此容器中执行。窗口关闭或连接中断时终端会停止。")
                            .foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.surface)
                } else {
                    ShellSurface(stream: stream).disabled(stream.phase != .running)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(10).background(Color(red: 0.095, green: 0.105, blue: 0.12))
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Label(stream.pod.name, systemImage: "arrow.left.arrow.right").font(.headline).lineLimit(1)
                if stream.phase == .initial {
                    HStack {
                        Text("127.0.0.1").monospaced()
                        TextField("自动分配", text: $stream.local).frame(width: 78)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text("Pod 端口")
                        TextField("1–65535", text: $stream.remote).frame(width: 82)
                    }
                    Text("仅监听本机 TCP 端口。关闭窗口时停止转发。").foregroundStyle(.secondary)
                } else {
                    if stream.phase == .running {
                        HStack {
                            Text(stream.endpoint).font(.body.monospaced()).textSelection(.enabled)
                            IconAction("doc.on.doc", "复制本地地址") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(stream.endpoint, forType: .string)
                            }
                            Image(systemName: "arrow.right")
                            Text("Pod · " + stream.remote)
                        }
                    }
                    status
                }
                Spacer(minLength: 0)
                HStack {
                    Text(stream.profile.name + " / " + stream.pod.namespace).lineLimit(1).foregroundStyle(
                        .secondary)
                    Spacer()
                    action
                }
            }.padding(22)
        }
    }
    private var status: some View {
        HStack(spacing: 7) {
            if stream.phase == .starting { ProgressView().controlSize(.small) }
            if stream.phase == .running { StatusDot(color: .khGreen) }
            Text(stream.message).lineLimit(2).help(stream.message).textSelection(.enabled)
        }
    }
    @ViewBuilder private var action: some View {
        switch stream.phase {
        case .initial:
            Button(stream.kind == .terminal ? "连接" : "开始转发") { stream.start() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!stream.valid)
        case .starting, .running:
            Button("停止") { stream.finish("已停止") }
        case .ended:
            Button("关闭") { stream.window?.close() }
        }
    }
}
