import AppKit
import Darwin
import SwiftTerm
import SwiftUI

struct ContextSurface: NSViewRepresentable {
    let shell: ContextShell

    func makeNSView(context: Context) -> TerminalView { shell.view }
    func updateNSView(_ view: TerminalView, context: Context) {}
}

/// A local PTY for a leased kubeconfig or an explicitly configured SSH destination.
@MainActor final class ContextShell: ObservableObject, TerminalViewDelegate, @preconcurrency LocalProcessDelegate {
    let view: TerminalView
    var onExit: (() -> Void)?
    private var process: LocalProcess?
    private(set) var temporaryHome: URL?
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
        guard !ended, process == nil, kubeconfig.hasPrefix("/"), !kubeconfig.contains(":"),
            !kubeconfig.utf8.contains(0)
        else { throw Failure("本机终端的临时配置路径无效，或会话已经结束。") }
        let root = URL(fileURLWithPath: kubeconfig).deletingLastPathComponent()
        let home = root.appendingPathComponent("home-" + id.uuidString, isDirectory: true)
        guard mkdir(home.path, 0o700) == 0 else { throw Failure("无法创建本机终端临时目录。") }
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
        try launch("/bin/zsh", ["-f", "-i"], env, home.path)
        temporaryHome = home
    }

    func startSSH(_ target: NodeSSHTarget, focus: Bool = true) throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let args = try target.arguments()
        var env = [
            "HOME=" + home, "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM=xterm-256color", "LANG=en_US.UTF-8", "SSH_ASKPASS_REQUIRE=never",
        ]
        if let agent = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !agent.isEmpty {
            env.append("SSH_AUTH_SOCK=" + agent)
        }
        try launch("/usr/bin/ssh", args, env, home, focus: focus)
    }

    private func launch(
        _ executable: String, _ args: [String], _ environment: [String], _ directory: String, focus: Bool = true
    ) throws {
        guard !ended, process == nil else { throw Failure("终端会话已经结束。") }
        let local = LocalProcess(delegate: self, dispatchQueue: .main)
        guard
            case .success = local.startProcessChecked(
                executable: executable, args: args, environment: environment, currentDirectory: directory)
        else { throw Failure("无法启动终端进程。") }
        process = local
        if focus {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process != nil else { return }
                self.view.window?.makeFirstResponder(self.view)
            }
        }
    }

    func stop(clear: Bool = true) {
        guard !ended else { return }
        ended = true
        onExit = nil
        let process = self.process
        self.process = nil
        temporaryHome = nil
        view.terminalDelegate = nil
        if clear { clearOutput() }
        guard let process else { return }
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

    // LocalProcess is configured for serial delivery on the main queue.
    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        guard source === process else { return }
        let completion = onExit
        completion?()
        stop()
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        if process != nil { view.feed(byteArray: slice) }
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
        guard newCols > 0, newRows > 0, let process else { return }
        var size = getWindowSize()
        size.ws_row = UInt16(clamping: newRows)
        size.ws_col = UInt16(clamping: newCols)
        process.updateWindowSize(&size)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !data.isEmpty else { return }
        process?.send(data: data) { _ in }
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
    func clearOutput() {
        view.resetToInitialState()
        view.clearScrollback()
    }

    var testProcessID: pid_t? { qaMode ? process?.shellPid : nil }

    func sendInput(_ text: String) { send(source: view, data: Array(text.utf8)[...]) }
    func screenContains(_ marker: String) -> Bool {
        view.terminalStateSnapshot().visibleRows.contains { $0.text.contains(marker) }
    }
}
