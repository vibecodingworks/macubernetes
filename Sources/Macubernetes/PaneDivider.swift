import SwiftUI

// Global coordinates keep the drag stable while the adjacent view changes width.
struct PaneDivider: View {
    @Binding var size: CGFloat
    let limits: ClosedRange<CGFloat>
    var vertical = false
    var reversed = false
    @LocalState private var initial: CGFloat?
    @LocalState private var hovering = false
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.1))
            .frame(width: vertical ? nil : 1, height: vertical ? 1 : nil)
            .overlay {
                Color.clear.contentShape(Rectangle())
                    .frame(width: vertical ? nil : 8, height: vertical ? 8 : nil)
                    .overlay {
                        if hovering || initial != nil {
                            Rectangle().fill(Color.accentColor.opacity(0.7)).frame(
                                width: vertical ? nil : 2, height: vertical ? 2 : nil
                            ).allowsHitTesting(false)
                        }
                    }
                    .onHover { on in
                        if on != hovering {
                            hovering = on
                            if on {
                                (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                    }
                    .onDisappear {
                        if hovering {
                            NSCursor.pop()
                            hovering = false
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { input in
                            if initial == nil { initial = size }
                            let delta = vertical ? input.translation.height : input.translation.width
                            size = max(
                                limits.lowerBound,
                                min(limits.upperBound, (initial ?? size) + (reversed ? -delta : delta)))
                        }.onEnded { _ in initial = nil })
            }.zIndex(5)
    }
}
