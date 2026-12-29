import AppKit
import SwiftUI

private struct ConsoleSource: Equatable {
    let session: String
    let access, document, revision: UUID
    let container: String
    let previous: Bool

    init(_ cluster: Session, _ doc: ResourceDocument) {
        session = cluster.id
        access = cluster.accessEpoch
        document = doc.id
        revision = doc.revision
        container = doc.container
        previous = doc.previous
    }
}

private struct ConsoleRequest: Equatable {
    let source: ConsoleSource
    let generation: UUID
    let format: LogFormat
    let pinned: Bool
    let snapshot: UUID?

    func acceptsFrames(from other: Self) -> Bool {
        source == other.source && generation == other.generation && format == other.format && pinned == other.pinned
    }
}

private struct ConsoleSnapshot {
    let generation: UUID
    let stamp: UUID
    let text: String
    let loaded: Date?
    let truncated: Bool

    init?(_ doc: ResourceDocument, generation: UUID) {
        guard let id = doc.displayed, !doc.body.isEmpty,
            !["auth", "rbac", "stale"].contains(doc.stage)
        else { return nil }
        self.generation = generation
        stamp = id
        text = doc.body
        loaded = doc.loaded
        truncated = doc.truncated
    }
}

private struct ConsolePresentation {
    let source: ConsoleSource
    let snapshot: ConsoleSnapshot
    let frame: ConsoleFrame
    let edit: ConsoleEdit?
}

// Complete one frame even when snapshots arrive faster than they can be drawn.
// Keep only the newest pending request. An idle console schedules no work.
@MainActor private final class ConsoleRenderQueue {
    private var task: Task<Void, Never>?
    private var current: ConsoleRequest?
    private var next: (@MainActor () async -> Void)?

    func submit(_ request: ConsoleRequest, draw: @escaping @MainActor () async -> Void) {
        if let current, !request.acceptsFrames(from: current) { task?.cancel() }
        current = request
        next = draw
        start()
    }

    func stop() {
        next = nil
        current = nil
        task?.cancel()
    }

    private func start() {
        guard task == nil, let draw = next else { return }
        next = nil
        task = Task { [weak self] in
            if !Task.isCancelled { await draw() }
            self?.task = nil
            self?.start()
        }
    }
}

struct LogConsole: View {
    @Environment(\.workspaceTheme) private var workspaceTheme
    @Binding var session: Session
    let doc: ResourceDocument
    let loading, streaming: Bool
    let reload: () -> Void
    var docked = false

    @Environment(\.colorScheme) private var scheme
    @AppStorage("console.theme", store: appPreferences) private var theme = "system"
    @AppStorage("console.font", store: appPreferences) private var size = 13
    @AppStorage("console.wrap", store: appPreferences) private var wrap = true
    @AppStorage("console.time", store: appPreferences) private var timestamps = true
    @AppStorage("console.color", store: appPreferences) private var colors = true
    @LocalState private var pin = true
    @LocalState private var queue = ConsoleRenderQueue()
    @LocalState private var presented: ConsolePresentation?
    @FocusState private var searching: Bool

    private var latest: ConsoleSnapshot? {
        ConsoleSnapshot(doc, generation: session.connectionEpoch)
    }
    private var visible: ConsolePresentation? {
        // A selection holds the actual displayed text while the model advances.
        // Only that already-rendered frame may survive a transport change.
        guard let presented, presented.source == ConsoleSource(session, doc),
            latest != nil, !pin || presented.snapshot.generation == session.connectionEpoch
        else { return nil }
        return presented
    }
    private var frame: ConsoleFrame? {
        guard let value = visible?.frame, value.format.query == doc.logQuery,
            value.format.level == doc.logLevel
        else { return nil }
        return value
    }

    private var dark: Bool {
        return theme == "dark" || (theme == "system" && scheme == .dark)
    }
    private var format: LogFormat {
        LogFormat(
            dark: dark, timestamps: timestamps, colors: colors,
            size: max(10, min(22, size)), query: doc.logQuery,
            level: doc.logLevel, theme: workspaceTheme)
    }
    private var bar: Color { Color(nsColor: format.color(0x20232a, 0xf1f2f5)) }
    private var subdued: Color { Color(nsColor: format.color(0xacb4c2, 0x525865)) }
    private var live: Bool { pin && session.isOnline && streaming && doc.follows && doc.error.isEmpty }
    private var message: String {
        if !doc.error.isEmpty {
            return doc.follows && session.isOnline ? "正在重连 · " + doc.error : doc.error
        }
        if !session.isOnline { return "连接中断 · 已保留上次输出" }
        if doc.fromEarlierConnection || (visible.map { $0.snapshot.generation != session.connectionEpoch } ?? false)
        {
            return "上一次连接的日志"
        }
        if doc.previous { return "上一实例" }
        if !pin && doc.follows { return "回看中" }
        if live { return "实时" }
        if loading || doc.follows { return "正在连接" }
        return "已暂停"
    }

    private func update(_ action: (inout ResourceDocument) -> Void) {
        guard (docked ? session.dockedLog?.id : session.selectedTab) == doc.id,
            let i = session.documents.firstIndex(where: { $0.id == doc.id })
        else { return }
        action(&session.documents[i])
    }
    private func binding<T>(_ path: WritableKeyPath<ResourceDocument, T>, reload: Bool = false) -> Binding<T> {
        Binding(
            get: { doc[keyPath: path] },
            set: { value in
                if reload { pin = true }
                update { valueDoc in
                    valueDoc[keyPath: path] = value
                    if reload { valueDoc.request(clear: true) }
                }
            })
    }
    private func playPause() {
        update { item in
            item.automatic.toggle()
            if item.automatic {
                pin = true
                item.request()
            } else {
                item.requestPending = false
            }
        }
    }

    var body: some View {
        // Styling and filtering an unpinned view must use the text the user was reading.
        let sample = (pin ? nil : visible?.snapshot) ?? latest
        let request = ConsoleRequest(
            source: ConsoleSource(session, doc), generation: session.connectionEpoch,
            format: format, pinned: pin, snapshot: sample?.stamp)
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack {
                Color(nsColor: format.background)
                if let frame, let visible, !frame.offsets.isEmpty {
                    ConsoleText(
                        frame: frame, stamp: visible.snapshot.stamp, edit: visible.edit,
                        wrap: wrap, pinned: $pin)
                } else {
                    VStack(spacing: 8) {
                        if loading || (sample != nil && frame == nil) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: doc.error.isEmpty ? "terminal" : "exclamationmark.triangle").font(
                                .title2)
                            Text(emptyText).textSelection(.enabled).multilineTextAlignment(.center)
                            if !doc.error.isEmpty && session.isOnline {
                                Button("重新读取", action: reload).controlSize(.small)
                            } else if doc.logLevel != nil || !doc.logQuery.isEmpty {
                                Button("清除筛选") { clearFilters() }.controlSize(.small)
                            }
                        }
                    }.foregroundStyle(subdued).padding(20)
                }
            }
            Divider()
            statusBar
        }
        .font(.system(size: 12))
        .background(bar)
        .environment(\.colorScheme, dark ? .dark : .light)
        .onReceive(NotificationCenter.default.publisher(for: .documentFind)) { _ in searching = true }
        .onChange(of: doc.revision) { _, _ in pin = true }
        .onChange(of: request, initial: true) { _, value in
            guard let sample else {
                queue.stop()
                presented = nil
                pin = true
                return
            }
            if visible?.snapshot.stamp == sample.stamp, frame?.format == value.format {
                queue.stop()
                return
            }
            queue.submit(value) { await render(value, sample) }
        }
        .onDisappear {
            queue.stop()
            presented = nil
        }
    }
    private var emptyText: String {
        if !doc.error.isEmpty { return doc.error }
        if doc.body.isEmpty {
            guard session.isOnline else { return "离线，没有可用的日志" }
            return doc.follows ? "等待容器输出" : "暂无日志"
        }
        return "没有匹配的日志"
    }
    private func clearFilters() {
        update {
            $0.logQuery = ""
            $0.logLevel = nil
        }
    }
    @MainActor private func render(_ request: ConsoleRequest, _ sample: ConsoleSnapshot) async {
        guard !Task.isCancelled, pin == request.pinned else { return }
        if !pin, let held = visible?.snapshot.stamp, held != sample.stamp { return }
        let prior = visible.map { ($0.snapshot.stamp, $0.frame) }
        let renderTask = Task.detached(priority: .userInitiated) {
            let next = try ConsoleFrame.make(sample.text, format: request.format)
            try Task.checkCancellation()
            let edit = prior.flatMap { ConsoleEdit(base: $0.0, old: $0.1, new: next) }
            return (next, edit)
        }
        do {
            let (ready, edit) = try await withTaskCancellationHandler(
                operation: { try await renderTask.value }, onCancel: { renderTask.cancel() })
            try Task.checkCancellation()
            guard let active = docked ? session.dockedLog : session.currentDocument,
                request.generation == session.connectionEpoch, request.source == ConsoleSource(session, active),
                ConsoleSnapshot(active, generation: request.generation) != nil,
                active.logQuery == request.format.query, active.logLevel == request.format.level,
                pin == request.pinned
            else { return }
            // An older frame is valid only inside this same stream or for a frozen view.
            guard
                active.displayed == sample.stamp || !pin
                    || (active.follows && session.isOnline && active.error.isEmpty && !active.fromEarlierConnection)
            else { return }
            presented = ConsolePresentation(source: request.source, snapshot: sample, frame: ready, edit: edit)
        } catch {}
    }

    private var separator: some View { Divider().frame(height: 16).padding(.horizontal, 3) }
    private var toolbar: some View {
        HStack(spacing: 5) {
            Menu {
                Picker("容器", selection: binding(\.container, reload: true)) {
                    ForEach(doc.containers, id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.inline)
                Divider()
                Picker("实例", selection: binding(\.previous, reload: true)) {
                    Text("当前实例").tag(false)
                    Text("上一实例").tag(true)
                }.pickerStyle(.inline)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "shippingbox").foregroundStyle(subdued)
                    Text(doc.container.isEmpty ? doc.name : doc.container).fontWeight(.medium).lineLimit(1)
                        .truncationMode(.middle).frame(maxWidth: 180, alignment: .leading).fixedSize(
                            horizontal: true, vertical: false)
                    if doc.previous { Text("上一实例").foregroundStyle(.orange) }
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(
                        subdued)
                }.padding(.horizontal, 4).frame(height: 26)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(!session.isOnline)
                .help("切换容器或查看上一实例的输出")
            separator
            if !doc.previous {
                Button(action: playPause) {
                    Label(
                        doc.follows ? "暂停" : "实时跟随",
                        systemImage: doc.follows ? "pause.fill" : "play.fill"
                    )
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 6).frame(height: 26).contentShape(Rectangle())
                }
                .buttonStyle(HoverAction()).fixedSize().disabled(!session.isOnline)
                .help(doc.follows ? "暂停接收新日志" : "继续接收当前容器的实时日志")
                .accessibilityIdentifier("pod.logs.follow")
            }
            tool("arrow.clockwise", "重新读取  ⌘R", action: reload).disabled(!session.isOnline || loading)
            separator
            levelMenu
            ViewThatFits(in: .horizontal) {
                Menu {
                    Picker("最近行数", selection: binding(\.tail, reload: true)) {
                        ForEach([100, 200, 500, 1000, 2000], id: \.self) { Text("最近 \($0) 行").tag($0) }
                    }.pickerStyle(.inline)
                } label: {
                    Text("最近 \(doc.tail) 行").fontWeight(.regular).monospacedDigit()
                }.menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize().disabled(!session.isOnline)
                Color.clear.frame(width: 0)
            }.padding(.leading, 5)
            Spacer(minLength: 2)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium))
                TextField("筛选日志", text: binding(\.logQuery)).textFieldStyle(.plain).focused($searching)
                    .onExitCommand {
                        if !doc.logQuery.isEmpty { binding(\.logQuery).wrappedValue = "" }
                        searching = false
                    }.foregroundStyle(.primary)
                if !doc.logQuery.isEmpty {
                    Button {
                        binding(\.logQuery).wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }.buttonStyle(.plain)
                } else if !searching {
                    Text("⌘F").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 9).frame(minWidth: 112, idealWidth: 206, maxWidth: 234).frame(height: 26)
                .background(Color.primary.opacity(dark ? 0.07 : 0.055), in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7).stroke(
                        searching ? Color.accentColor : Color.primary.opacity(0.09),
                        lineWidth: searching ? 1.5 : 0.5)
                )
                .padding(.trailing, 3).help("筛选包含指定文字的日志  ⌘F")
            tool("clock", timestamps ? "隐藏本地时间" : "显示本地时间", on: timestamps) { timestamps.toggle() }
            tool("arrow.turn.down.left", wrap ? "关闭自动换行" : "自动换行", on: wrap) { wrap.toggle() }
            settings
            if docked {
                separator
                tool("arrow.up.left.and.arrow.down.right", "在独立标签中展开") { session.selectedTab = doc.id }
                tool("xmark", "收起日志  ⌘J") { session.podLogDock = nil }
            }
        }.foregroundStyle(subdued).padding(.horizontal, 11).frame(height: 43).background(bar)
    }

    private func tool(_ symbol: String, _ title: String, on: Bool = false, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .foregroundStyle(on ? Color(nsColor: format.color(0x81baff, 0x0666c6)) : subdued)
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }.buttonStyle(HoverAction()).help(title).accessibilityLabel(title)
    }

    private var levelMenu: some View {
        Menu {
            Button("全部级别") { binding(\.logLevel).wrappedValue = nil }
            Divider()
            ForEach(LogLevel.allCases, id: \.self) { level in
                Button {
                    binding(\.logLevel).wrappedValue = level
                } label: {
                    if doc.logLevel == level {
                        Label(level.rawValue.uppercased(), systemImage: "checkmark")
                    } else {
                        Text(level.rawValue.uppercased() + "    " + String(frame?.counts[level] ?? 0))
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease")
                Text(doc.logLevel?.rawValue.uppercased() ?? "全部级别")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }.padding(.horizontal, 5).frame(height: 26)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("按日志级别筛选")
    }

    private var settings: some View {
        Menu {
            Picker("最近行数", selection: binding(\.tail, reload: true)) {
                ForEach([100, 200, 500, 1000, 2000], id: \.self) { Text("最近 \($0) 行").tag($0) }
            }.disabled(!session.isOnline)
            Toggle("上一实例", isOn: binding(\.previous, reload: true)).disabled(!session.isOnline)
            Divider()
            Toggle("显示日志颜色", isOn: $colors)
            Toggle("显示时间", isOn: $timestamps)
            Toggle("自动换行", isOn: $wrap)
            Picker("外观", selection: $theme) {
                Text("跟随应用").tag("system")
                Text("深色").tag("dark")
                Text("浅色").tag("light")
            }
            Picker("字号", selection: $size) {
                ForEach([11, 12, 13, 14, 15, 16, 18, 20], id: \.self) { Text("\($0) pt").tag($0) }
            }
            Divider()
            Button("复制当前显示的日志") {
                guard let text = frame?.content.string, !text.isEmpty, doc.displayed != nil else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }.disabled(frame == nil || doc.displayed == nil)
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 15)).frame(width: 26, height: 26)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("日志行数、颜色、外观与复制")
    }

    private var statusBar: some View {
        HStack(spacing: 9) {
            Circle().fill(
                live
                    ? Color(nsColor: format.color(0x67d8a0, 0x09784b))
                    : !doc.error.isEmpty ? Color.orange : Color.secondary
            )
            .frame(width: 7, height: 7)
            Text(message).lineLimit(1).help(message)
            if let frame, doc.displayed != nil {
                Text(
                    doc.logLevel == nil && doc.logQuery.isEmpty
                        ? "\(frame.offsets.count) 行" : "\(frame.offsets.count) / \(frame.total) 行"
                )
                .monospacedDigit().foregroundStyle(subdued).fixedSize()
            }
            if visible?.snapshot.truncated ?? doc.truncated { Text("保留最近输出").help("已达到日志行数或大小上限") }
            if let time = visible?.snapshot.loaded ?? doc.loaded, !live || !pin {
                Text(clockStamp(time)).monospacedDigit().fixedSize()
            }
            Spacer(minLength: 8)
            Text(doc.namespace + " / " + doc.name).lineLimit(1).truncationMode(.middle).help(
                doc.description + "\n" + doc.uid
            )
            .foregroundStyle(subdued)
            separator
            Button {
                pin.toggle()
            } label: {
                Label(pin ? "自动滚动" : "回到最新", systemImage: pin ? "arrow.down.to.line" : "arrow.down.circle.fill")
                    .fixedSize().foregroundStyle(pin ? subdued : Color.accentColor)
                    .frame(height: 22).padding(.horizontal, 4)
            }.buttonStyle(HoverAction()).help(pin ? "暂停滚动，继续接收输出" : "跳到最新日志并继续滚动")
        }.font(.system(size: 11)).foregroundStyle(subdued).padding(.horizontal, 14).frame(height: 29).background(
            bar)
    }
}
