import AppKit
import Sparkle
import SwiftUI

// Previews and self-checks never read or change a user's display preferences.
let appPreferences: UserDefaults = {
    guard benchMode else { return .standard }
    let key = "com.vibecodingworks.macubernetes.ui-test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: key)!
    atexit_b { UserDefaults.standard.removePersistentDomain(forName: key) }
    return defaults
}()

private enum PreferencesTab: String, CaseIterable {
    case general, theme, editor, console
    var id: NSToolbarItem.Identifier { .init(rawValue) }
    var title: String {
        switch self {
        case .general: return "通用"
        case .theme: return "主题"
        case .editor: return "YAML 编辑器"
        case .console: return "日志控制台"
        }
    }
    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .theme: return "paintpalette"
        case .editor: return "text.alignleft"
        case .console: return "terminal"
        }
    }
    var height: CGFloat {
        switch self {
        case .general: return 181
        case .theme: return 358
        case .editor: return 400
        case .console: return 288
        }
    }
}

@MainActor final class PreferencesWindow: NSObject, NSToolbarDelegate {
    let window: NSWindow
    private let workspace: Workspace
    private let toolbar = NSToolbar(identifier: "MacubernetesSettings")
    private var tab = PreferencesTab.general

    private let updater: SPUUpdater?

    init(workspace: Workspace, updater: SPUUpdater?) {
        self.updater = updater
        self.workspace = workspace
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .preference
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.delegate = self
        window.toolbar = toolbar
        window.isMovableByWindowBackground = true
        show(.general)
        window.center()
        if !benchMode { window.setFrameAutosaveName("MacubernetesSettings") }
    }
    static func applyAppearance(_ value: String) {
        NSApp.appearance =
            value == "dark" ? NSAppearance(named: .darkAqua) : value == "light" ? NSAppearance(named: .aqua) : nil
    }
    func open() {
        if qaMode {
            window.setFrameOrigin(NSPoint(x: -16000, y: -16000))
            window.orderBack(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        PreferencesTab.allCases.map(\.id)
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = PreferencesTab(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.title
        item.image = NSImage(systemSymbolName: tab.icon, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(selectTab(_:))
        return item
    }
    @objc private func selectTab(_ item: NSToolbarItem) {
        if let tab = PreferencesTab(rawValue: item.itemIdentifier.rawValue) { show(tab) }
    }
    private func show(_ next: PreferencesTab) {
        let content = NSHostingView(
            rootView: WorkspaceThemeScope { [workspace, updater] in
                PreferencesPage(workspace: workspace, tab: next, updater: updater)
            })
        content.sizingOptions = []
        tab = next
        toolbar.selectedItemIdentifier = next.id
        window.title = next.title
        let height = next.height + (next == .general && updater != nil ? 134 : 0)
        let proposed = window.frameRect(forContentRect: .init(x: 0, y: 0, width: 536, height: height))
        var frame = window.frame
        frame.origin.y = frame.maxY - proposed.height
        frame.size = proposed.size
        window.contentView = content
        window.setFrame(
            frame, display: true,
            animate: window.isVisible && !benchMode && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func checkTabs(_ capture: (String, NSView) throws -> Void) async throws {
        guard qaMode else { return }
        let themes = ThemeStore.shared
        let original = themes.active
        defer { themes.choose(original) }
        try themes.checkFiles()
        for page in PreferencesTab.allCases {
            if page == .theme { themes.choose(themes.builtins[1]) }
            guard let item = toolbar.items.first(where: { $0.itemIdentifier == page.id }),
                let action = item.action, NSApp.sendAction(action, to: self, from: item),
                tab == page, window.title == page.title
            else { throw Failure("settings toolbar") }
            try await Task.sleep(for: .milliseconds(230))
            guard let view = window.contentView else { throw Failure("settings page") }
            try capture("settings-" + page.rawValue, view.superview ?? view)
        }
    }
}

private struct PreferencesPage: View {
    @ObservedObject var workspace: Workspace
    let tab: PreferencesTab
    let updater: SPUUpdater?
    @AppStorage("app.appearance", store: appPreferences) private var appearance = "system"
    @AppStorage("editor.wrap", store: appPreferences) private var editorWrap = false
    @AppStorage("editor.size", store: appPreferences) private var editorSize = 13
    @AppStorage("editor.indent", store: appPreferences) private var indent = 2
    @AppStorage("console.theme", store: appPreferences) private var consoleTheme = "system"
    @AppStorage("console.font", store: appPreferences) private var consoleSize = 13
    @AppStorage("console.wrap", store: appPreferences) private var consoleWrap = true
    @AppStorage("console.time", store: appPreferences) private var time = true
    @AppStorage("console.color", store: appPreferences) private var colors = true

    var body: some View {
        Form {
            switch tab {
            case .general:
                Section {
                    Picker("外观", selection: $appearance) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }.pickerStyle(.segmented).onChange(of: appearance) { _, value in
                        PreferencesWindow.applyAppearance(value)
                    }
                }
                Section {
                    Toggle(
                        "显示本机实验集群",
                        isOn: Binding(
                            get: { workspace.labEnabled },
                            set: { if $0 != workspace.labEnabled { workspace.toggleLab() } }))
                } footer: {
                    Text("Lab Alpha 和 Lab Beta 使用临时数据。关闭后会断开这两个实例并清空实验数据。")
                }
                if let updater { UpdateSettings(updater: updater) }
            case .theme: ThemeSettings()
            case .editor:
                Section {
                    fontPicker($editorSize)
                    Picker("缩进", selection: $indent) {
                        Text("2 个空格").tag(2)
                        Text("4 个空格").tag(4)
                    }
                    Toggle("自动换行", isOn: $editorWrap)
                }
                YAMLThemePicker()
            case .console:
                Section {
                    Picker("外观", selection: $consoleTheme) {
                        Text("跟随应用").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }.pickerStyle(.segmented)
                    fontPicker($consoleSize)
                }
                Section {
                    Toggle("显示日志颜色", isOn: $colors)
                    Toggle("显示时间", isOn: $time)
                    Toggle("自动换行", isOn: $consoleWrap)
                } footer: {
                    Text("应用到所有实例的日志控制台。")
                }
            }
        }.formStyle(.grouped).toggleStyle(.switch).controlSize(.regular)
            .background(Color(nsColor: .windowBackgroundColor))
    }
    private func fontPicker(_ value: Binding<Int>) -> some View {
        Picker("字号", selection: value) {
            ForEach([11, 12, 13, 14, 15, 16, 18, 20], id: \.self) { Text("\($0) pt").tag($0) }
        }
    }
}

private struct UpdateSettings: View {
    let updater: SPUUpdater
    @LocalState private var checks = false
    @LocalState private var downloads = false

    var body: some View {
        Section {
            Toggle(
                "自动检查更新",
                isOn: Binding(
                    get: { checks }, set: { updater.automaticallyChecksForUpdates = $0 }))
            Toggle(
                "自动下载并安装更新",
                isOn: Binding(
                    get: { checks && downloads }, set: { updater.automaticallyDownloadsUpdates = $0 })
            )
            .disabled(!checks)
        } footer: {
            Text("每天从 GitHub 检查一次新版本。自动更新会在后台下载，通常在退出应用时安装。")
        }
        .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) { checks = $0 }
        .onReceive(updater.publisher(for: \.automaticallyDownloadsUpdates)) { downloads = $0 }
    }
}
