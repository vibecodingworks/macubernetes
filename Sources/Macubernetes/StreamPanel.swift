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
        if stream.kind.isTerminal {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if let pod = stream.pod {
                        Label(pod.name, systemImage: "terminal").fontWeight(.medium).lineLimit(1)
                            .truncationMode(.middle).help(pod.namespace + "/" + pod.name)
                        Text(pod.namespace + " / " + stream.container)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    } else {
                        Label(stream.target.name, systemImage: "server.rack").fontWeight(.medium).lineLimit(1)
                        Text("Kubernetes 节点 Shell · 临时特权调试 Pod")
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    if !stream.shell.isEmpty {
                        Text(stream.shell).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let pod = stream.pod, pod.terminalContainers.count > 1 {
                        Menu("其他容器") {
                            ForEach(pod.terminalContainers.filter { $0 != stream.container }, id: \.self) {
                                name in
                                Button(name) { stream.openContainer(name) }
                            }
                        }.fixedSize()
                    }
                    status
                    action
                }.frame(height: 48).padding(.horizontal, 14)
                Divider()
                ShellSurface(stream: stream).disabled(stream.phase != .running)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(10).background(Color(red: 0.095, green: 0.105, blue: 0.12))
            }
            .accessibilityIdentifier(stream.kind == .nodeShell ? "workspace.node-kubernetes-shell" : "workspace.pod-shell")
            .onAppear { stream.focusIfActive() }
        } else if let pod = stream.pod {
            VStack(alignment: .leading, spacing: 14) {
                Label(pod.name, systemImage: "arrow.left.arrow.right").font(.headline).lineLimit(1)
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
                    Text(stream.profile.name + " / " + pod.namespace).lineLimit(1).foregroundStyle(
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
            if stream.kind == .forward {
                Button("开始转发") { stream.start() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!stream.valid)
            }
        case .starting, .running:
            Button("停止") { stream.finish("已停止") }
        case .ended:
            Button("关闭") { stream.close() }
        }
    }
}
