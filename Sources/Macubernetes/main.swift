import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let workspace = Workspace()
    private let resumeObserver = ResumeObserver()
    var window: NSWindow!
    private(set) lazy var preferences = PreferencesWindow(workspace: workspace)
    @objc func openPreferences() { preferences.open() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if connectionCommand {
            Task { await self.runConnectionCommand() }
            return
        }
        PreferencesWindow.applyAppearance(appPreferences.string(forKey: "app.appearance") ?? "system")
        menus()
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let width = qaMode ? 1310 : min(1310, screen.width - 36)
        let height = qaMode ? 764 : min(790, screen.height - 64)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.title = "Macubernetes"
        window.delegate = self
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MainWindow(store: workspace))
        host.safeAreaRegions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 1020, height: 655)
        window.setContentSize(NSSize(width: width, height: height))
        window.center()
        if !benchMode { window.setFrameAutosaveName("MacubernetesWorkspace") }
        if !qaMode {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            window.setFrameOrigin(NSPoint(x: -16000, y: -16000))
            window.orderBack(nil)
        }
        workspace.start()
        resumeObserver.start(workspace)
        if qaMode { Task { await self.runQA() } }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard workspace.needsQuitConfirmation else { return .terminateNow }
        if qaMode { return .terminateCancel }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "仍有变更结果待确认，确定退出吗？"
        alert.informativeText = "退出无法撤销已发送的请求，也会丢失本次核对所需的回执。建议先留在应用中核对结果，避免重复提交。"
        if workspace.changes.values.contains(where: { $0.hasDraft }) {
            alert.messageText = "仍有未保存的变更，确定退出吗？"
            alert.informativeText = "退出后未保存的草稿和核对回执将丢失。退出无法撤回已经发送的请求。"
        }
        alert.addButton(withTitle: "留在应用中").keyEquivalent = "\r"
        alert.addButton(withTitle: "仍要退出").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        resumeObserver.stop()
        workspace.shutdown()
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === window { workspace.closeWorkspaceShells() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !connectionCommand }
    @objc func add() {
        if window.isKeyWindow && window.attachedSheet == nil { workspace.editing = Profile() }
    }
    @objc func editYAML() {
        guard let front = NSApp.keyWindow, front === window, front.attachedSheet == nil,
            let session = workspace.current, let doc = session.currentDocument, doc.canEditYAML
        else { return }
        workspace.changeWindow(session, doc, .apply)
    }
    @objc func saveYAML() {
        guard let front = NSApp.keyWindow, front === window, front.attachedSheet == nil,
            let session = workspace.current, let doc = session.currentDocument
        else { return }
        if workspace.inlineChange(sessionID: session.id, documentID: doc.id) != nil {
            prepareSave(in: front)
        } else {
            editYAML()
        }
    }
    func prepareSave(in front: NSWindow) {
        guard front === window, front.attachedSheet == nil,
            let session = workspace.current, let doc = session.currentDocument,
            let model = workspace.inlineChange(sessionID: session.id, documentID: doc.id)
        else { return }
        model.prepare()
    }
    @objc func newTerminal() {
        guard let front = NSApp.keyWindow, front.attachedSheet == nil else { return }
        if front === window, let s = workspace.current {
            workspace.openTerminal(s)
        } else if let terminal = workspace.terminals.values.first(where: { $0.window === front }),
            let session = workspace.sessions.first(where: {
                $0.profile == terminal.profile && $0.generation == terminal.generation
                    && $0.connectionEpoch == terminal.connectionEpoch && $0.accessEpoch == terminal.accessEpoch
            })
        {
            workspace.openTerminal(session)
        }
    }
    @objc func reload() {
        guard window.isKeyWindow, window.attachedSheet == nil else { return }
        if let session = workspace.current, session.selectedTab != nil, session.currentDocument == nil { return }
        if let session = workspace.current, let doc = session.currentDocument,
            let model = workspace.inlineChange(sessionID: session.id, documentID: doc.id)
        {
            model.reloadDocument()
            return
        }
        if let i = workspace.index, workspace.sessions[i].isOnline,
            let id = workspace.sessions[i].selectedTab,
            let j = workspace.sessions[i].documents.firstIndex(where: { $0.id == id })
        {
            workspace.sessions[i].documents[j].request()
        } else if let s = workspace.current, s.isOnline,
            s.route.isCatalog || [Route.pods, .nodes, .groups, .secrets, .helm].contains(s.route)
        {
            NotificationCenter.default.post(
                name: Notification.Name("MacubernetesDirectoryRefresh"), object: nil)
        } else {
            workspace.requestConnection(workspace.selection)
        }
    }
    @objc func closePage() {
        if let key = NSApp.keyWindow, key !== window, key.sheetParent !== window {
            key.performClose(nil)
            return
        }
        if let sheet = window.attachedSheet {
            if let writer = workspace.secretWriter, writer.awaitingResult {
                writer.requestClose()
                return
            }
            sheet.performClose(nil)
            return
        }
        if let session = workspace.current, let id = session.selectedTab {
            workspace.closeWorkspaceTabs([id], in: session.id)
        } else {
            window.performClose(nil)
        }
    }
    @objc func chooseCluster(_ sender: NSMenuItem) {
        let ids = workspace.orderedInstances
        guard window.isKeyWindow, window.attachedSheet == nil, ids.indices.contains(sender.tag) else {
            return
        }
        workspace.selection = ids[sender.tag]
        if let id = workspace.folders.folderID(for: workspace.selection) {
            workspace.layout.closed.remove(id)
        }
    }
    @objc func forwardPage() {
        if window.isKeyWindow { workspace.cycleWorkspaceTab(1) }
    }
    @objc func backPage() {
        if window.isKeyWindow { workspace.cycleWorkspaceTab(-1) }
    }
    @objc func toggleNav() {
        NotificationCenter.default.post(name: Notification.Name("MacubernetesNavigator"), object: nil)
    }
    @objc func toggleInspector() {
        guard let i = workspace.index, workspace.sessions[i].route == .pods else { return }
        workspace.sessions[i].showInspector.toggle()
    }
    @objc func toggleDock() { if let i = workspace.index { workspace.sessions[i].toggleBottomPane() } }
    @objc func jumpToLine() {
        guard let front = NSApp.keyWindow, let editor = YAMLTextView.inWindow(front) else { return }
        NotificationCenter.default.post(name: .yamlJump, object: editor)
    }
    @objc func search() {
        if window.isKeyWindow, let session = workspace.current,
            session.selectedTab != nil, session.currentDocument == nil
        { return }
        if let front = NSApp.keyWindow, let editor = YAMLTextView.inWindow(front),
            !(front.firstResponder is NSTextView
                && (front.firstResponder as? NSTextView)?.identifier?.rawValue == "containerOutput")
        {
            editor.showSearch()
            return
        }
        guard window.isKeyWindow, window.attachedSheet == nil, let i = workspace.index else { return }
        if workspace.sessions[i].currentDocument != nil {
            NotificationCenter.default.post(name: .documentFind, object: nil)
            return
        }
        let route = workspace.sessions[i].route
        if !route.isCatalog && ![Route.nodes, .groups, .pods, .secrets, .helm].contains(route) {
            workspace.sessions[i].route = .pods
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("MacubernetesSearch"), object: nil)
        }
    }
    @objc func showWindow() { window.makeKeyAndOrderFront(nil) }
    private func menus() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            bar.addItem(item)
            let child = NSMenu(title: title)
            item.submenu = child
            return child
        }
        let app = menu("Macubernetes")
        app.addItem(
            withTitle: "关于 Macubernetes",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "设置…", action: #selector(openPreferences), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(
            withTitle: "隐藏 Macubernetes", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(
            withTitle: "退出 Macubernetes", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")
        let file = menu("集群")
        file.addItem(withTitle: "添加集群…", action: #selector(add), keyEquivalent: "n").target = self
        file.addItem(withTitle: "打开实例终端", action: #selector(newTerminal), keyEquivalent: "t").target = self
        file.addItem(withTitle: "编辑 YAML…", action: #selector(editYAML), keyEquivalent: "E").target = self
        file.addItem(withTitle: "保存 YAML…", action: #selector(saveYAML), keyEquivalent: "s").target = self
        file.addItem(withTitle: "刷新资源或重连", action: #selector(reload), keyEquivalent: "r").target = self
        file.addItem(.separator())
        for index in 1...9 {
            let item = file.addItem(
                withTitle: "切换到第 \(index) 个实例", action: #selector(chooseCluster(_:)),
                keyEquivalent: String(index))
            item.tag = index - 1
            item.target = self
        }
        file.addItem(.separator())
        file.addItem(withTitle: "关闭标签或窗口", action: #selector(closePage), keyEquivalent: "w").target =
            self
        let edit = menu("编辑")
        for (name, selector, key) in [
            ("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"),
            ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a"),
        ] {
            edit.addItem(withTitle: name, action: Selector(selector), keyEquivalent: key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: "筛选资源", action: #selector(search), keyEquivalent: "f").target = self
        edit.addItem(withTitle: "跳转到行…", action: #selector(jumpToLine), keyEquivalent: "l").target = self
        let view = menu("显示")
        view.addItem(withTitle: "显示或隐藏导航器", action: #selector(toggleNav), keyEquivalent: "0").target =
            self
        let inspector = view.addItem(
            withTitle: "显示或隐藏检查器", action: #selector(toggleInspector), keyEquivalent: "0")
        inspector.target = self
        inspector.keyEquivalentModifierMask = [.option, .command]
        view.addItem(withTitle: "下一个标签", action: #selector(forwardPage), keyEquivalent: "}").target =
            self
        view.addItem(withTitle: "上一个标签", action: #selector(backPage), keyEquivalent: "{").target = self
        let win = menu("窗口")
        win.addItem(
            withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(withTitle: "显示或隐藏底部控制台", action: #selector(toggleDock), keyEquivalent: "j").target =
            self
        win.addItem(withTitle: "主窗口", action: #selector(showWindow), keyEquivalent: "").target = self
        NSApp.windowsMenu = win
        NSApp.mainMenu = bar
    }
}
extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(saveYAML) || item.action == #selector(editYAML) else { return true }
        guard let front = NSApp.keyWindow, front.attachedSheet == nil else { return false }
        guard front === window, let session = workspace.current, session.isOnline, let doc = session.currentDocument
        else { return false }
        if let editor = workspace.inlineChange(sessionID: session.id, documentID: doc.id) {
            return item.action == #selector(saveYAML) && editor.canPreview
        }
        return doc.canEditYAML
    }
}
signal(SIGPIPE, SIG_IGN)
MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.setActivationPolicy((qaMode || connectionCommand) ? .accessory : .regular)
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
