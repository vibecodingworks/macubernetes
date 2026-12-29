import SwiftUI

/// Only for status columns. Other catalog columns also use the engine's "status" field.
struct ResourceStatusLabel: View {
    let status: String
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.workspaceTheme) private var theme

    init(_ status: String) { self.status = status }

    private var indicator: (PodHealth, String?) {
        switch status {
        case "Ready", "Running", "Scheduled", "Bound", "Available", "Established", "Active", "deployed":
            return (.healthy, nil)
        case "Complete": return (.complete, nil)
        case "Normal": return (.complete, "info.circle")
        case "Progressing", "Pending", "pending-install", "pending-upgrade", "pending-rollback":
            return (.starting, nil)
        case "Warning", "Released", "NotReady", "NotReady, SchedulingDisabled":
            return (.unready, nil)
        case "Ready, SchedulingDisabled": return (.unready, "pause.circle")
        case "Degraded", "Failed", "Lost", "Error", "failed": return (.failed, nil)
        case "Terminating", "uninstalling": return (.terminating, nil)
        case "Paused", "Suspended": return (.unknown, "pause.circle")
        case "ScaledDown", "uninstalled", "superseded": return (.unknown, "minus.circle")
        default: return (.unknown, nil)
        }
    }

    var body: some View {
        if status.isEmpty {
            Text("—").foregroundStyle(.secondary)
        } else {
            let (tone, symbol) = indicator
            let text = status.replacingOccurrences(of: ", SchedulingDisabled", with: " · 暂停调度")
            HStack(spacing: 4) {
                Image(systemName: symbol ?? tone.symbol).font(.system(size: 11, weight: .medium))
                    .frame(width: 14).accessibilityHidden(true)
                Text(verbatim: text).fontWeight(.medium).minimumScaleFactor(0.9)
            }
            .foregroundStyle(prominence == .increased ? Color.primary : Color(nsColor: tone.ink(in: theme)))
            .lineLimit(1).help(status)
        }
    }
}
