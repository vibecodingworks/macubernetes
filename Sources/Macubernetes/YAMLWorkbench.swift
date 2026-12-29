import AppKit
import SwiftUI
import Transport

struct YAMLDiagnostic: Decodable, Equatable {
    let line, column: Int
    let message: String
    static func check(_ text: String, via rpc: EngineRPC) async throws -> YAMLDiagnostic {
        let data = try JSONEncoder().encode(["yaml": text])
        try Task.checkCancellation()
        let response = try await rpc.call("lintYAML", String(decoding: data, as: UTF8.self), timeout: 3)
        return try JSONDecoder().decode(Self.self, from: Data(response.utf8))
    }
}

@MainActor final class YAMLNavigation: ObservableObject {
    weak var editor: YAMLTextView?
    @Published var line = 1
    @Published var column = 1
    @Published var path = [String]()
    @Published var issue: YAMLDiagnostic? { didSet { editor?.issue = issue } }
    func position(line: Int, column: Int, path: [String]) {
        if self.line != line { self.line = line }
        if self.column != column { self.column = column }
        if self.path != path { self.path = path }
    }
}

struct YAMLWorkbench: View {
    @Binding var text: String
    let editable: Bool
    let rpc: EngineRPC?
    var editHint: String?
    var hasDraft = false
    @StateObject private var navigation = YAMLNavigation()
    @LocalState private var destination = ""
    @LocalState private var jumping = false
    @LocalState private var validating = false
    @LocalState private var lintUnavailable = false
    @AppStorage("editor.indent", store: appPreferences) private var indent = 2
    @AppStorage("editor.wrap", store: appPreferences) private var wrap = false
    @AppStorage("editor.size", store: appPreferences) private var size = 13

    var body: some View {
        VStack(spacing: 0) {
            YAMLNative(
                text: $text, editable: editable, nav: navigation, wrap: wrap, size: max(10, min(size, 22)),
                indent: indent
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let problem = navigation.issue {
                Divider()
                Button {
                    navigation.editor?.jump(problem.line, column: problem.column)
                } label: {
                    Label("第 \(problem.line) 行  " + problem.message, systemImage: "exclamationmark.octagon.fill")
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).frame(height: 27).contentShape(Rectangle())
                }.buttonStyle(.plain).font(.callout).foregroundStyle(.red).help("跳到问题附近")
            }
            Divider()
            HStack(spacing: 10) {
                if editable {
                    if !hasDraft {
                        Label("可编辑", systemImage: "square.and.pencil")
                            .help(editHint ?? "直接修改 YAML，按 ⌘S 保存。")
                    } else if validating {
                        ProgressView().controlSize(.mini)
                    } else if navigation.issue == nil {
                        Label(
                            lintUnavailable ? "无法检查" : "语法检查通过",
                            systemImage: lintUnavailable ? "questionmark.circle" : "checkmark.circle")
                    }
                } else {
                    Label("只读", systemImage: "lock").help("当前内容不可写入。")
                }
                Divider().frame(height: 12)
                Text(navigation.path.joined(separator: "  ›  ")).lineLimit(1).truncationMode(.head)
                    .font(.system(size: 11.5, design: .monospaced))
                Spacer(minLength: 0)
                Button("行 \(navigation.line)  列 \(navigation.column)") {
                    destination = ""
                    jumping = true
                }
                .buttonStyle(.plain).monospacedDigit().fixedSize().help("跳转到行  ⌘L")
                .popover(isPresented: $jumping) {
                    HStack {
                        TextField("行号", text: $destination).frame(width: 88).onSubmit(jump)
                        Button("跳转", action: jump).disabled(Int(destination) == nil)
                    }.padding(12)
                }
                Divider().frame(height: 12)
                Button {
                    navigation.editor?.showSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.plain).help("查找  ⌘F").accessibilityLabel("查找")
                Menu {
                    Button("跳转到行…") {
                        destination = ""
                        jumping = true
                    }
                    Button("查找…") { navigation.editor?.showSearch() }
                    if editable {
                        Button("查找与替换…") { navigation.editor?.showSearch(replace: true) }
                        Button("增加缩进") { navigation.editor?.shift(false) }
                        Button("减少缩进") { navigation.editor?.shift(true) }
                    }
                    Button("展开全部") { navigation.editor?.expand() }
                    Divider()
                    Toggle("自动换行", isOn: $wrap)
                    Picker("字号", selection: $size) {
                        ForEach([11, 12, 13, 14, 15, 16, 18, 20], id: \.self) { Text("\($0) pt").tag($0) }
                    }
                    Divider()
                    Button("复制完整 YAML") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 14))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("编辑器选项")
            }.controlSize(.small).font(.system(size: 11.5)).foregroundStyle(.secondary)
                .padding(.horizontal, 13).frame(height: 28)
        }
        .task(id: editable && hasDraft ? text : "") { await lint() }
        .onReceive(NotificationCenter.default.publisher(for: .yamlJump)) { signal in
            guard let item = signal.object as? YAMLTextView, navigation.editor === item else { return }
            destination = ""
            jumping = true
        }
    }
    private func jump() {
        guard let n = Int(destination), n > 0 else { return }
        jumping = false
        navigation.editor?.jump(n)
    }
    @MainActor private func lint() async {
        guard editable, hasDraft, let rpc else {
            navigation.issue = nil
            validating = false
            return
        }
        let raw = text
        navigation.issue = nil
        validating = true
        lintUnavailable = false
        do {
            try await Task.sleep(for: .milliseconds(320))
            let issue: YAMLDiagnostic
            if raw.utf8.count > 512 * 1024 {
                issue = YAMLDiagnostic(line: 1, column: 1, message: "YAML 不能超过 512 KiB")
            } else {
                issue = try await YAMLDiagnostic.check(raw, via: rpc)
            }
            try Task.checkCancellation()
            guard raw.utf8.elementsEqual(text.utf8) else { return }
            navigation.issue = issue.message.isEmpty ? nil : issue
        } catch {
            if Task.isCancelled { return }
            lintUnavailable = true
        }
        validating = false
    }
}

extension Notification.Name { static let yamlJump = Notification.Name("MacubernetesJumpToLine") }

struct YAMLThemePicker: View {
    @ObservedObject private var themes = ThemeStore.shared
    @StateObject private var preview = YAMLNavigation()
    @AppStorage("editor.theme", store: appPreferences) private var selected = "follow"
    @AppStorage("editor.appearance", store: appPreferences) private var appearance = "system"
    @AppStorage("editor.size", store: appPreferences) private var size = 13
    @AppStorage("editor.indent", store: appPreferences) private var indent = 2

    var body: some View {
        let spaces = String(repeating: " ", count: indent == 4 ? 4 : 2)
        let example = "metadata:  # Deployment\n\(spaces)name: api-gateway\n\(spaces)generation: 3"
        Section {
            Picker("编辑器主题", selection: $selected) {
                Text("跟随应用").tag("follow")
                Divider()
                ForEach(themes.all) { theme in Text(theme.name).tag(theme.id) }
            }
            Picker("外观", selection: $appearance) {
                Text("跟随应用").tag("system")
                Text("浅色").tag("light")
                Text("深色").tag("dark")
            }.pickerStyle(.segmented)
            YAMLNative(
                text: .constant(example), editable: false, nav: preview, wrap: true,
                size: max(10, min(size, 20)), indent: indent
            )
            .frame(height: 104)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
        } footer: {
            Text("缩进设置用于输入新行和按 Tab 键，不会重排已有 YAML。")
        }
    }
}

private struct YAMLNative: NSViewRepresentable {
    @ObservedObject private var themes = ThemeStore.shared
    @AppStorage("editor.theme", store: appPreferences) private var selected = "follow"
    @AppStorage("editor.appearance", store: appPreferences) private var appearance = "system"
    @Binding var text: String
    let editable: Bool
    let nav: YAMLNavigation
    let wrap: Bool
    let size: Int
    let indent: Int

    @MainActor final class Coordinator: NSObject {
        weak var editor: YAMLTextView?
        @objc func selection() { editor?.selectionChanged() }
        @objc func scrolled() { editor?.refresh() }
        deinit { NotificationCenter.default.removeObserver(self) }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(containerSize: NSSize(width: 1000, height: CGFloat.greatestFiniteMagnitude))
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        container.lineFragmentPadding = 0
        let editor = YAMLTextView(frame: scroll.contentView.bounds, textContainer: container)
        editor.clipsToBounds = true
        editor.isEditable = editable
        editor.isSelectable = true
        editor.isRichText = false
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isVerticallyResizable = true
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainerInset = NSSize(width: 10, height: 10)
        editor.setAccessibilityLabel(editable ? "YAML 编辑器" : "只读 YAML")
        editor.navigation = nav
        nav.editor = editor
        context.coordinator.editor = editor
        scroll.documentView = editor
        if editable {
            DispatchQueue.main.async { [weak editor] in
                guard let editor, let window = editor.window else { return }
                window.makeFirstResponder(editor)
            }
        }
        let gutter = YAMLGutter(scrollView: scroll, orientation: .verticalRuler)
        gutter.clipsToBounds = true
        gutter.editor = editor
        gutter.clientView = editor
        gutter.ruleThickness = 58
        editor.gutter = gutter
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(
            context.coordinator, selector: #selector(Coordinator.selection),
            name: NSTextView.didChangeSelectionNotification, object: editor)
        center.addObserver(
            context.coordinator, selector: #selector(Coordinator.scrolled),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(
            context.coordinator, selector: #selector(Coordinator.scrolled), name: NSView.frameDidChangeNotification,
            object: scroll.contentView)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = context.coordinator.editor else { return }
        if editor.isEditable != editable {
            editor.isEditable = editable
            editor.setAccessibilityLabel(editable ? "YAML 编辑器" : "只读 YAML")
        }
        editor.change = editable ? { value in self.text = value } : nil
        editor.indentWidth = indent == 4 ? 4 : 2
        let theme = selected == "follow" ? themes.active : themes.all.first { $0.id == selected } ?? themes.active
        editor.applyTheme(theme, appearance: appearance)
        editor.configure(wrap: wrap, size: size)
        if !editor.hasMarkedText() { editor.load(text) }
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.editor?.change = nil
        NotificationCenter.default.removeObserver(coordinator)
    }
}
