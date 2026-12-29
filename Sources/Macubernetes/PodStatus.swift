import AppKit
import SwiftUI

extension Pod {
    var readyCounts: (ready: Int, total: Int)? {
        guard let slash = ready.firstIndex(of: "/"), let count = Int(ready[..<slash]),
            let total = Int(ready[ready.index(after: slash)...]), total > 0, (0...total).contains(count)
        else { return nil }
        return (count, total)
    }

    // The engine's phase also drives stream eligibility. Keep UI reasons independent of that contract.
    var statusText: String {
        if let displayReason, !displayReason.isEmpty { return displayReason }
        if phase == "Running" {
            if podReady == false { return "NotReady" }
            guard let counts = readyCounts else { return "Unknown" }
            if counts.ready != counts.total { return "NotReady" }
        }
        return phase.isEmpty ? "Unknown" : phase
    }

    var statusHelp: String {
        var lines = [statusText, "Phase · \(rawPhase ?? phase)", "容器就绪 \(ready)"]
        if podReady == false { lines.append("Pod 的 Ready 条件未满足") }
        return lines.joined(separator: "\n")
    }

    var readinessHelp: String {
        guard let containers, let containerStates, containers.count == containerStates.count
        else { return ready }
        let details = zip(containers, containerStates).map { "\($0) · \($1)" }
        return (["容器就绪 \(ready)"] + details).joined(separator: "\n")
    }
}

enum PodHealth: String, CaseIterable, Sendable {
    case healthy, starting, unready, failed, complete, terminating, unknown

    init(_ state: String) {
        let reason = state.hasPrefix("Init:") ? String(state.dropFirst(5)) : state
        switch reason {
        case "Running", "Ready": self = .healthy
        case "Completed", "Succeeded": self = .complete
        case "Pending", "ContainerCreating", "PodInitializing", "Waiting", "Initializing": self = .starting
        case "Terminating", "Deleting": self = .terminating
        case "NotReady", "Unschedulable", "SchedulingGated": self = .unready
        case "", "Unknown", "ContainerStatusUnknown": self = .unknown
        case "Failed", "Error", "OOMKilled", "Evicted", "DeadlineExceeded", "NodeLost", "ContainerCannotRun",
            "InvalidImageName", "Preempted", "Shutdown", "OutOfcpu", "OutOfmemory":
            self = .failed
        default:
            if reason.hasPrefix("Err") || reason.hasSuffix("Error") || reason.hasSuffix("BackOff")
                || reason.hasPrefix("Failed") || reason.hasPrefix("ExitCode:") || reason.hasPrefix("Signal:")
            {
                self = .failed
            } else if state.hasPrefix("Init:"), reason.contains("/") {
                self = .starting
            } else {
                self = .unknown
            }
        }
    }

    var needsAttention: Bool { self == .failed || self == .unready || self == .unknown }

    var symbol: String {
        switch self {
        case .healthy: return "checkmark.circle.fill"
        case .starting: return "clock"
        case .unready: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        case .complete: return "checkmark.circle"
        case .terminating: return "minus.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    // Darker than systemOrange/systemGreen on white so small table text stays readable.
    private static func ink(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
    private static let green = NSColor(Color.khGreen)
    private static let teal = ink(0x006F83, 0x73D5E7)
    private static let amber = ink(0x985608, 0xFFC269)
    private static let red = ink(0xBE3042, 0xFF8287)
    private static let blue = ink(0x2162B0, 0x7CB9FF)
    private static let purple = ink(0x7650A6, 0xC4A1FA)
    private static let gray = ink(0x616873, 0xB5BCC6)

    func ink(in theme: WorkspaceTheme) -> NSColor { theme.color("status." + rawValue) ?? ink }

    var ink: NSColor {
        switch self {
        case .healthy: return Self.green
        case .starting: return Self.teal
        case .unready: return Self.amber
        case .failed: return Self.red
        case .complete: return Self.blue
        case .terminating: return Self.purple
        case .unknown: return Self.gray
        }
    }
}
