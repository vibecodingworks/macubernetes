import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let workspace = Workspace()
    var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        menus()
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let width = qaMode ? 1310 : min(1310, screen.width - 36)
        let height = qaMode ? 764 : min(790, screen.height - 64)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered,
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
        if qaMode { Task { await self.runQA() } }
    }
    func applicationWillTerminate(_ notification: Notification) { workspace.shutdown() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    @objc func add() { if window.attachedSheet == nil { workspace.editing = Profile() } }
    @objc func reload() {
        guard window.attachedSheet == nil else { return }
        if let s = workspace.current, s.isOnline, [Route.nodes, .groups].contains(s.route) {
            NotificationCenter.default.post(name: Notification.Name("MacubernetesDirectoryRefresh"), object: nil)
        } else {
            workspace.connect(workspace.selection)
        }
    }
    @objc func toggleNav() {
        NotificationCenter.default.post(name: Notification.Name("MacubernetesNavigator"), object: nil)
    }
    @objc func toggleInspector() {
        guard let i = workspace.index, workspace.sessions[i].route == .pods else { return }
        workspace.sessions[i].showInspector.toggle()
    }
    @objc func toggleDock() { if let i = workspace.index { workspace.sessions[i].showDock.toggle() } }
    @objc func search() {
        guard window.attachedSheet == nil, let i = workspace.index else { return }
        if ![Route.nodes, .groups].contains(workspace.sessions[i].route) { workspace.sessions[i].route = .pods }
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
            withTitle: "关于 Macubernetes", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 Macubernetes", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(
            withTitle: "退出 Macubernetes", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu("集群")
        file.addItem(withTitle: "添加集群…", action: #selector(add), keyEquivalent: "n").target = self
        file.addItem(withTitle: "刷新资源或重连", action: #selector(reload), keyEquivalent: "r").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = menu("编辑")
        for (name, selector, key) in [
            ("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"),
            ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a"),
        ] {
            edit.addItem(withTitle: name, action: Selector(selector), keyEquivalent: key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: "筛选资源", action: #selector(search), keyEquivalent: "f").target = self
        let view = menu("显示")
        view.addItem(withTitle: "显示或隐藏导航器", action: #selector(toggleNav), keyEquivalent: "0").target = self
        let inspector = view.addItem(withTitle: "显示或隐藏检查器", action: #selector(toggleInspector), keyEquivalent: "0")
        inspector.target = self
        inspector.keyEquivalentModifierMask = [.option, .command]
        let win = menu("窗口")
        win.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        win.addItem(withTitle: "显示或隐藏诊断", action: #selector(toggleDock), keyEquivalent: "j").target = self
        win.addItem(withTitle: "主窗口", action: #selector(showWindow), keyEquivalent: "").target = self
        NSApp.windowsMenu = win
        NSApp.mainMenu = bar
    }
}
signal(SIGPIPE, SIG_IGN)
MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.setActivationPolicy(qaMode ? .accessory : .regular)
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
