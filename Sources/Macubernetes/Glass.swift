import AppKit
import SwiftUI

struct WindowBackdrop: View {
    var body: some View { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
}
struct NavigationMaterial: View {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var body: some View {
        ZStack {
            if !opaque { SidebarMaterial() }
            Color(nsColor: .windowBackgroundColor).opacity(opaque ? 1 : 0.65)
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
        var body: some View {
            configuration.label.background(
                .primary.opacity(configuration.isPressed ? 0.12 : over ? 0.065 : 0),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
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
