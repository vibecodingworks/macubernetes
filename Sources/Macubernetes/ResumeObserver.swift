import AppKit
import Network

/// Only accelerates existing, retryable subscriptions after a real network transition.
/// Never initiates an idle connection or recreates a terminal or write.
@MainActor final class ResumeObserver {
    private weak var workspace: Workspace?
    private let monitor = NWPathMonitor()
    private var wasAvailable: Bool?
    private var task: Task<Void, Never>?
    private var wake: NSObjectProtocol?
    private var started = false

    func start(_ store: Workspace) {
        guard !started, !benchMode else { return }
        started = true
        workspace = store
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.started else { return }
                if self.wasAvailable == false && available { self.signal() }
                self.wasAvailable = available
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.vibecodingworks.macubernetes.path", qos: .utility))
        wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.signal() }
        }
    }
    static func eligible(_ s: Session) -> Bool {
        s.active && !s.profile.demo && s.state == "retrying" && (s.retryDate?.timeIntervalSinceNow ?? 0) > 1
    }
    private func signal() {
        guard started else { return }
        task?.cancel()
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(700))
                guard let store = self?.workspace, store.rpc != nil else { return }
                var targets = store.sessions.filter(Self.eligible).map { ($0.id, $0.generation) }
                if let current = targets.firstIndex(where: { $0.0 == store.selection }) {
                    targets.swapAt(0, current)
                }
                for (id, generation) in targets {
                    try Task.checkCancellation()
                    guard let session = store.sessions.first(where: { $0.id == id && $0.generation == generation }),
                        Self.eligible(session), store.rpc != nil
                    else { continue }
                    store.connect(id)
                    try await Task.sleep(for: .milliseconds(Int.random(in: 180...480)))
                }
            } catch {}
        }
    }
    func stop() {
        guard started else { return }
        started = false
        monitor.cancel()
        task?.cancel()
        task = nil
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        wake = nil
    }
}
