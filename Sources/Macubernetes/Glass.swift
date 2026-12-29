import AppKit
import SwiftUI

struct WindowBackdrop: View {
    var body: some View { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
}
struct NavigationMaterial: View {
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var body: some View {
        ZStack {
            if !opaque { SidebarMaterial() }
            Color(nsColor: theme.color("workbench.sidebar") ?? .windowBackgroundColor).opacity(opaque ? 1 : 0.76)
            Color.primary.opacity(0.025)
        }
    }
    private struct SidebarMaterial: NSViewRepresentable {
        func makeNSView(context: Context) -> NSVisualEffectView {
            let view = NSVisualEffectView()
            view.material = .sidebar
            view.blendingMode = .behindWindow
            view.state = .followsWindowActiveState
            return view
        }
        func updateNSView(_ view: NSVisualEffectView, context: Context) {}
    }
}
private struct GlassSurface: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var opaque
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            if !opaque, #available(macOS 26.0, *) {
                shape.fill(.primary.opacity(0.025)).glassEffect(.regular, in: shape)
            } else {
                shape.fill(Color.primary.opacity(0.055))
            }
        }.overlay(shape.stroke(.primary.opacity(0.07), lineWidth: 0.6).allowsHitTesting(false))
    }
}
extension View {
    func liquidSurface(radius: CGFloat = 22) -> some View { modifier(GlassSurface(radius: radius)) }
}
struct HoverAction: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverLabel(configuration: configuration)
    }
    private struct HoverLabel: View {
        let configuration: ButtonStyle.Configuration
        @LocalState var over = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            configuration.label.background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(configuration.isPressed ? 0.18 : over ? 0.09 : 0))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: over)
            }
            .onHover { over = $0 }
        }
    }
}
struct IconAction: View {
    var icon: String, title: String, action: () -> Void
    init(_ icon: String, _ title: String, action: @escaping () -> Void) {
        self.icon = icon
        self.title = title
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverAction()).help(title).accessibilityLabel(title)
    }
}
struct StatusDot: View {
    let color: Color
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
    }
}

struct ConnectionMark: View {
    let state: String
    let color: Color

    private var symbol: String {
        switch state {
        case "online": return "circle.fill"
        case "idle", "paused": return "circle"
        case "blocked": return "exclamationmark.triangle.fill"
        case "engine": return "bolt.slash.fill"
        case "retrying": return "clock.arrow.circlepath"
        default: return "circle.dotted"
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: state == "online" ? 7 : 10, weight: .medium))
            .foregroundStyle(color).frame(width: 11).accessibilityHidden(true)
    }
}
