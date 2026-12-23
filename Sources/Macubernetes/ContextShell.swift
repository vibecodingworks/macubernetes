import AppKit
import Darwin
import SwiftTerm
import SwiftUI

struct ContextSurface: NSViewRepresentable {
    let shell: ContextShell

    func makeNSView(context: Context) -> TerminalView { shell.view }
    func updateNSView(_ view: TerminalView, context: Context) {}
}

/// One local terminal per leased kubeconfig. The engine owns the lease and its file.
@MainActor final class ContextShell: ObservableObject, TerminalViewDelegate, @preconcurrency LocalProcessDelegate {
    let view: TerminalView
    var onExit: (() -> Void)?
    private var session: ContextPTY?
    var temporaryHome: URL? { session?.home }
    private var ended = false

    init() {
        view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 460))
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.nativeBackgroundColor = NSColor(srgbRed: 0.095, green: 0.105, blue: 0.12, alpha: 1)
        view.nativeForegroundColor = NSColor(white: 0.92, alpha: 1)
        view.changeScrollback(2500)
        view.terminalDelegate = self
    }

    // The lease ID must match openContext so the engine can reclaim this shell's HOME.
    func start(kubeconfig: String, id: UUID) throws {
        guard !ended, session == nil, kubeconfig.hasPrefix("/"), !kubeconfig.contains(":"),
            !kubeconfig.utf8.contains(0)
        else { throw Failure("本机终端的临时配置路径无效，或会话已经结束。") }
        let pty = try ContextPTY(delegate: self, kubeconfig: kubeconfig, id: id)
        try pty.launch(kubeconfig: kubeconfig)
        session = pty
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session != nil else { return }
            self.view.window?.makeFirstResponder(self.view)
        }
    }

    func stop() {
        guard !ended else { return }
        ended = true
        onExit = nil
        session?.close()
        session = nil
        view.terminalDelegate = nil
        view.resetToInitialState()
        view.clearScrollback()
    }

    // LocalProcess is configured for serial delivery on the main queue.
    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        guard source === session?.process else { return }
        let completion = onExit
        stop()
        completion?()
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        if session != nil { view.feed(byteArray: slice) }
    }

    func getWindowSize() -> winsize {
        let grid = view.terminalDimensions
        let scale = view.window?.backingScaleFactor ?? 1
        return winsize(
            ws_row: UInt16(clamping: max(1, grid.rows)), ws_col: UInt16(clamping: max(1, grid.cols)),
            ws_xpixel: UInt16(clamping: Int(view.bounds.width * scale)),
            ws_ypixel: UInt16(clamping: Int(view.bounds.height * scale)))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0, let process = session?.process else { return }
        var size = getWindowSize()
        size.ws_row = UInt16(clamping: newRows)
        size.ws_col = UInt16(clamping: newCols)
        process.updateWindowSize(&size)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !data.isEmpty else { return }
        session?.process?.send(data: data) { _ in }
    }

    // No transcript, logging or automatic clipboard access. Only user-initiated
    // copy/paste is handled by SwiftTerm's native responder.
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func notification(source: TerminalView, title: String, body: String) {}
    func bell(source: TerminalView) {}

    // In-process checks use the real PTY and current visible rows, never a shadow output buffer.
    func sendInput(_ text: String) { send(source: view, data: Array(text.utf8)[...]) }
    func screenContains(_ marker: String) -> Bool {
        view.terminalStateSnapshot().visibleRows.contains { $0.text.contains(marker) }
    }
}

private final class ContextPTY {
    let home: URL
    private(set) var process: LocalProcess?

    init(delegate: LocalProcessDelegate, kubeconfig: String, id: UUID) throws {
        let root = URL(fileURLWithPath: kubeconfig).deletingLastPathComponent()
        let directory = root.appendingPathComponent("home-" + id.uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw Failure("无法创建本机终端临时目录。") }
        home = directory
        process = LocalProcess(delegate: delegate, dispatchQueue: .main)
    }

    func launch(kubeconfig: String) throws {
        let orb = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orbstack/bin").path
        var path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if !orb.contains(":") { path += ":" + orb }
        // Replace, never merge, the application environment. No login shell,
        // user rc files, history file, inherited credentials or shell source interpolation.
        let env = [
            "HOME=" + home.path, "ZDOTDIR=" + home.path, "TMPDIR=" + home.path + "/",
            "KUBECONFIG=" + kubeconfig, "KUBERNETES_MASTER=https://127.0.0.1:0",
            "PATH=" + path, "SHELL=/bin/zsh",
            "TERM=xterm-256color", "COLORTERM=truecolor", "LANG=en_US.UTF-8", "PROMPT=macubernetes %% ",
        ]
        guard let process,
            case .success = process.startProcessChecked(
                executable: "/bin/zsh", args: ["-f", "-i"], environment: env, currentDirectory: home.path)
        else { throw Failure("无法启动本机 zsh 终端。") }
    }

    func close() {
        guard let process else { return }
        self.process = nil
        // TIOCSIG targets only this PTY's current foreground process group. Never
        // signal a remembered PID. SwiftTerm serializes shell termination against
        // reaping and escalates to SIGKILL on release for a nonresponsive child.
        if case .success(let fd?) = process.duplicatePrimaryDescriptor() {
            _ = ioctl(fd, TIOCSIG, SIGHUP)
            _ = Darwin.close(fd)
        }
        process.terminate()
        // The engine removes HOME through its open directory handle on lease release
        // or disconnect. Walking kubectl caches here would block the main actor and
        // race that cleanup. Workspace handles abandoned leases after an engine crash.
    }

    deinit { close() }
}
