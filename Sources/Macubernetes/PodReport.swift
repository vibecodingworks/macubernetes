import SwiftUI

extension PodHealth {
    fileprivate var reportTitle: String {
        switch self {
        case .healthy: return "已就绪"
        case .starting: return "启动中"
        case .unready: return "未就绪"
        case .failed: return "故障"
        case .complete: return "已完成"
        case .terminating: return "终止中"
        case .unknown: return "未知"
        }
    }
}

struct PodReport: View {
    @Binding var s: Session
    @Environment(\.workspaceTheme) private var theme
    private typealias Counts = [PodHealth: Int]

    var body: some View {
        let pods = s.snapshot
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(Route.summary.rawValue).font(.title2.bold())
                    Text(s.profile.namespace.isEmpty ? "全部命名空间" : s.profile.namespace)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if s.stale { Label("离线快照", systemImage: "clock").foregroundStyle(.secondary) }
                }
                if pods.rows.isEmpty {
                    ContentUnavailableView(
                        s.updated == nil ? "尚无 Pod 快照" : "当前连接范围内没有 Pod", systemImage: "tray"
                    )
                    .padding(.vertical, 60)
                } else {
                    HStack(spacing: 16) {
                        metric("Pods", pods.rows.count)
                        metric("Running", pods.runningCount)
                            .help("Kubernetes 阶段为 Running，包含运行中但未就绪的 Pod")
                        metric("已就绪", pods.healthCounts[.healthy, default: 0], color: ink(.healthy))
                        metric("所在节点", pods.byNode.count)
                        metric("命名空间", pods.namespaces.count).help("当前可见 Pod 所属的命名空间数")
                    }.padding(.vertical, 20)
                    distribution(pods.healthCounts)
                    HStack(spacing: 16) {
                        Text("命名空间")
                        Spacer()
                        Text("Pods").frame(width: 62, alignment: .trailing)
                        Text("Running").frame(width: 70, alignment: .trailing)
                        Text("已就绪").frame(width: 62, alignment: .trailing)
                        Text("健康分布").frame(width: 135)
                        Text("需关注").frame(width: 92, alignment: .trailing)
                    }
                    .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.top, 24).padding(.bottom, 9)
                    Divider()
                    ForEach(pods.namespaces, id: \.self) { key in
                        namespaceRow(key, pods)
                    }
                }
            }.padding(22)
        }
    }

    private func ink(_ health: PodHealth) -> Color { Color(nsColor: health.ink(in: theme)) }

    private func metric(_ name: String, _ count: Int, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).foregroundStyle(.secondary)
            Text("\(count)").font(.system(size: 26, weight: .medium, design: .rounded)).foregroundStyle(color)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func distribution(_ counts: Counts) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Pod 健康分布").font(.headline)
                Spacer()
                attention(counts)
            }
            bar(counts).frame(height: 12)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), alignment: .leading)], spacing: 8) {
                ForEach(PodHealth.allCases, id: \.self) { health in
                    if let count = counts[health], count > 0 {
                        HStack(spacing: 5) {
                            Image(systemName: health.symbol).foregroundStyle(ink(health)).accessibilityHidden(true)
                            Text(health.reportTitle).foregroundStyle(.secondary)
                            Text("\(count)").fontWeight(.semibold).monospacedDigit()
                        }.font(.callout).lineLimit(1).minimumScaleFactor(0.9)
                    }
                }
            }
        }
        .padding(16).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private func bar(_ counts: Counts) -> some View {
        let states = PodHealth.allCases.filter { counts[$0, default: 0] > 0 }
        let total = max(1, counts.values.reduce(0, +))
        let summary = states.map { "\($0.reportTitle) \(counts[$0, default: 0])" }.joined(separator: " · ")
        return GeometryReader { geometry in
            HStack(spacing: 1) {
                let width = max(0, geometry.size.width - CGFloat(states.count - 1))
                ForEach(states, id: \.self) { health in
                    Rectangle().fill(ink(health))
                        .frame(width: width * CGFloat(counts[health, default: 0]) / CGFloat(total))
                }
            }.clipShape(Capsule())
        }.accessibilityElement(children: .ignore).accessibilityLabel(summary).help(summary)
    }

    private func namespaceRow(_ key: String, _ pods: PodSnapshot) -> some View {
        let counts = pods.healthByNamespace[key, default: [:]]
        return VStack(spacing: 0) {
            HStack(spacing: 16) {
                Button {
                    openPods(namespace: key)
                } label: {
                    HStack(spacing: 16) {
                        HStack(spacing: 7) {
                            Image(systemName: "square.stack.3d.up").foregroundStyle(.tint)
                            Text(verbatim: key).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).help("查看 \(key) 中的所有 Pod")
                        Text("\(pods.byNamespace[key, default: 0])").frame(width: 62, alignment: .trailing)
                        Text("\(pods.runningByNamespace[key, default: 0])").frame(width: 70, alignment: .trailing)
                        Text("\(counts[.healthy, default: 0])").frame(width: 62, alignment: .trailing)
                        bar(counts).frame(width: 135, height: 7)
                    }.frame(height: 35).contentShape(Rectangle())
                }.buttonStyle(HoverAction())
                attention(counts, namespace: key).frame(width: 92, alignment: .trailing)
            }.monospacedDigit().padding(.horizontal, 8).frame(height: 44)
            Divider()
        }
    }

    @ViewBuilder private func attention(_ counts: Counts, namespace: String? = nil) -> some View {
        let count = counts.reduce(0) { $0 + ($1.key.needsAttention ? $1.value : 0) }
        let title = namespace == nil ? "需关注 \(count)" : "\(count)"
        if count > 0 {
            let amber = ink(.unready)
            let hint = "查看\(namespace.map { " \($0) " } ?? "")需关注的 \(count) 个 Pod"
            Button {
                openPods(namespace: namespace, attentionOnly: true)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(title).monospacedDigit()
                    Image(systemName: "chevron.right").font(.system(size: 9))
                }.font(.callout.weight(.medium)).foregroundStyle(amber)
                    .padding(.horizontal, 9).frame(height: 24).background(amber.opacity(0.1), in: Capsule())
                    .contentShape(Rectangle())
            }.buttonStyle(HoverAction()).help(hint).accessibilityLabel(hint)
        } else {
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func openPods(namespace: String?, attentionOnly: Bool = false) {
        var next = s
        next.node = ""
        next.search = ""
        next.attentionOnly = attentionOnly
        next.setResourceNamespaces(namespace.map { [$0] } ?? [])
        next.route = .pods
        s = next
    }
}
