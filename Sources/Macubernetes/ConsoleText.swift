import AppKit
import SwiftUI

// Compute the exact styled overlap off the main thread. A failed match always
// falls back to replacement. No prior text or frames are kept by the edit.
struct ConsoleEdit: Sendable {
    let base: UUID
    let remove, keep: Int

    init?(base: UUID, old: ConsoleFrame, new: ConsoleFrame) {
        guard old.format == new.format, old.content.length > 0, new.content.length > 0 else { return nil }
        let before = old.content
        let after = new.content
        var cut = 0
        if old.offsets.count > 1, new.offsets.count > 1 {
            let first = (after.string as NSString).substring(to: new.offsets[1])
            cut = (before.string as NSString).range(of: first, options: .literal).location
            guard cut != NSNotFound, old.offsets.contains(cut) else { return nil }
        }
        let length = before.length - cut
        guard length > 0, length <= after.length,
            length == after.length || new.offsets.contains(length + 1)
        else { return nil }
        let suffix = cut == 0 ? before : before.attributedSubstring(from: NSRange(location: cut, length: length))
        let prefix =
            length == after.length
            ? after : after.attributedSubstring(from: NSRange(location: 0, length: length))
        guard suffix.string.utf8.elementsEqual(prefix.string.utf8), suffix.isEqual(to: prefix) else { return nil }
        self.base = base
        remove = cut
        keep = length
    }
}

// A genuine selectable text view. Selection, wrapping and scrolling are local
// to the viewer. The scrollback buffer in the engine keeps moving independently.
struct ConsoleText: NSViewRepresentable {
    let frame: ConsoleFrame
    let stamp: UUID
    let edit: ConsoleEdit?
    let wrap: Bool
    @Binding var pinned: Bool

    @MainActor final class Coordinator: NSObject {
        var frame: ConsoleFrame?
        var stamp: UUID?
        var wrap: Bool?
        var pinned: Binding<Bool>
        weak var view: NSTextView?
        var updating = false
        var wasPinned = false
        var lastY: CGFloat = 0

        init(_ tail: Binding<Bool>) { pinned = tail }

        @objc func scrolled() {
            guard let text = view, let bounds = text.enclosingScrollView?.contentView.bounds else { return }
            let dy = bounds.minY - lastY
            lastY = bounds.minY
            guard !updating, frame != nil, dy != 0, text.selectedRange().length == 0 else { return }
            // Re-enable only when crossing the bottom from above.
            let threshold = text.bounds.maxY - 4
            let bottom = bounds.maxY >= threshold
            if pinned.wrappedValue && dy < 0 && !bottom { pinned.wrappedValue = false }
            if !pinned.wrappedValue && bottom && bounds.maxY - dy < threshold { pinned.wrappedValue = true }
        }
        @objc func selected() {
            if !updating, let view, view.selectedRange().length > 0, pinned.wrappedValue {
                pinned.wrappedValue = false
            }
        }
        deinit { NotificationCenter.default.removeObserver(self) }
    }

    func makeCoordinator() -> Coordinator { Coordinator($pinned) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let t = NSTextView(frame: scroll.contentView.bounds)
        t.isEditable = false
        t.isSelectable = true
        t.isRichText = false
        t.isAutomaticLinkDetectionEnabled = false
        t.isAutomaticDataDetectionEnabled = false
        t.allowsUndo = false
        t.drawsBackground = false
        t.isVerticallyResizable = true
        t.textContainerInset = NSSize(width: 17, height: 10)
        t.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        t.textContainer?.lineFragmentPadding = 0
        t.setAccessibilityLabel("容器日志")
        t.identifier = NSUserInterfaceItemIdentifier("containerOutput")
        scroll.documentView = t
        let coordinator = context.coordinator
        coordinator.view = t
        // Clip bounds also change on keyboard navigation and scrollbar clicks.
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            coordinator, selector: #selector(Coordinator.scrolled),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(
            coordinator, selector: #selector(Coordinator.selected), name: NSTextView.didChangeSelectionNotification,
            object: t)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.pinned = $pinned
        guard let t = c.view, let storage = t.textStorage else { return }
        let wrapping = c.wrap != wrap
        let update = c.frame !== frame
        let patch = edit.flatMap { candidate in
            candidate.base == c.stamp && c.frame?.format == frame.format
                && candidate.remove + candidate.keep == storage.length ? candidate : nil
        }
        let unchanged = patch?.remove == 0 && patch?.keep == frame.content.length
        let shouldScroll = pinned && (!c.wasPinned || (update && !unchanged) || wrapping)
        c.wasPinned = pinned
        guard wrapping || update || shouldScroll else { return }
        c.updating = true
        defer {
            c.lastY = scroll.contentView.bounds.minY
            c.updating = false
        }
        let horizontal = scroll.contentView.bounds.minX
        if wrapping {
            scroll.hasHorizontalScroller = !wrap
            t.isHorizontallyResizable = !wrap
            t.autoresizingMask = wrap ? [.width] : []
            t.textContainer?.widthTracksTextView = wrap
            t.textContainer?.containerSize = NSSize(
                width: wrap ? max(1, scroll.contentSize.width - 34) : 10_000_000,
                height: CGFloat.greatestFiniteMagnitude)
            t.setFrameSize(
                NSSize(width: max(1, scroll.contentSize.width), height: max(1, scroll.contentSize.height)))
            c.wrap = wrap
        }
        if update {
            let selection = t.selectedRange()
            let sameText =
                c.stamp == stamp && c.frame?.format.query == frame.format.query
                && c.frame?.format.level == frame.format.level
                && c.frame?.format.timestamps == frame.format.timestamps
            c.frame = frame
            c.stamp = stamp
            if let patch {
                if !unchanged {
                    storage.beginEditing()
                    if patch.remove > 0 { storage.deleteCharacters(in: NSRange(location: 0, length: patch.remove)) }
                    if patch.keep < frame.content.length {
                        let tail = NSRange(location: patch.keep, length: frame.content.length - patch.keep)
                        storage.append(frame.content.attributedSubstring(from: tail))
                    }
                    storage.endEditing()
                }
            } else {
                storage.setAttributedString(frame.content)
                if !pinned, sameText, selection.length > 0, NSMaxRange(selection) <= storage.length {
                    t.setSelectedRange(selection)
                }
            }
        }
        if shouldScroll {
            t.setSelectedRange(NSRange(location: storage.length, length: 0))
            t.scrollToEndOfDocument(nil)
            if !wrap, scroll.contentView.bounds.minX != horizontal {
                scroll.contentView.scroll(to: NSPoint(x: horizontal, y: scroll.contentView.bounds.minY))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}
