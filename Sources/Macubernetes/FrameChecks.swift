import AppKit
import CoreMedia
import CoreVideo
import Darwin
import ScreenCaptureKit

// Keep only two small grayscale strips from the disposable Lab window. No display capture,
// image files, microphone, cursor or screen recording permission request.
private struct LabFrame {
    let displayed: UInt64
    let title, names: [UInt8]

    // Sample at one pixel per point. The title is in the 48 pt toolbar. Sample several
    // Pod name suffixes below the tabs and offline notice, away from changing age / counts.
    static let titleWidth = 136
    static let namesWidth = 74
    init?(_ sample: CMSampleBuffer, sidebar: Int) {
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            let info = attachments.first, let status = info[.status] as? Int,
            status == SCFrameStatus.complete.rawValue,
            let stamp = info[.displayTime] as? NSNumber, stamp.uint64Value > 0,
            let buffer = sample.imageBuffer, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
            CVPixelBufferGetWidth(buffer) >= sidebar + 120 + Self.titleWidth, CVPixelBufferGetHeight(buffer) >= 500,
            CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        func strip(_ x: Int, _ width: Int, _ rows: Range<Int>) -> [UInt8] {
            var pixels = [UInt8]()
            pixels.reserveCapacity(width * rows.count)
            for y in rows {
                let start = y * stride + 4 * (sidebar + x)
                for i in 0..<width { pixels.append(base[start + 4 * i + 1]) }
            }
            return pixels
        }
        displayed = stamp.uint64Value
        title = strip(120, Self.titleWidth, 8..<40)
        names = strip(81, Self.namesWidth, 220..<500)
    }
}

private final class LabFrameOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let sidebar: Int
    private let lock = NSLock()
    private var frames = [LabFrame]()
    private var failure: Failure?

    init(sidebar: Int) { self.sidebar = sidebar }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let frame = LabFrame(sample, sidebar: sidebar) else { return }
        lock.withLock {
            guard frames.count < 128 else {
                failure = Failure("Lab frame queue overflow")
                return
            }
            frames.append(frame)
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failure = Failure("Lab window capture stopped (\((error as NSError).code))") }
    }
    func take() throws -> [LabFrame] {
        try lock.withLock {
            if let failure { throw failure }
            defer { frames.removeAll() }
            return frames
        }
    }
}

// Calibrate from the actual rendered Lab windows. Use positive glyph evidence in both
// regions, so a blank frame or an updated toolbar above the previous table cannot pass.
private struct LabTemplate {
    let title, names: [Int]
    init(target: LabFrame, other: LabFrame) throws {
        func ink(_ a: [UInt8], _ b: [UInt8], margin: Int = 0) -> [Int] {
            (margin..<(a.count - margin)).filter { a[$0] < 120 && b[$0] > 198 }
        }
        title = ink(target.title, other.title)
        names = ink(target.names, other.names, margin: 14 * LabFrame.namesWidth)
        guard title.count >= 12, names.count >= 60 else {
            throw Failure("Lab window calibration indistinguishable: title \(title.count), Pods \(names.count)")
        }
    }
    func matches(_ frame: LabFrame) -> Bool {
        func visible(_ mask: [Int], _ pixels: [UInt8], offset: Int = 0) -> Bool {
            let count = mask.reduce(0) { $0 + (pixels[$1 + offset] < 155 ? 1 : 0) }
            return count * 100 >= mask.count * 85
        }
        guard visible(title, frame.title) else { return false }
        // The retry notice may change height when Alpha starts its next attempt.
        return (-14...14).contains { visible(names, frame.names, offset: $0 * LabFrame.namesWidth) }
    }
}

extension AppDelegate {
    func checkLabFrames() async throws {
        let w = workspace
        guard qaMode, !connectionCommand, w.sessions.count == 2,
            w.sessions.allSatisfy({ $0.profile.demo && $0.route == .pods && $0.currentDocument == nil }),
            w.orderedInstances == ["tunnel", "direct"], w.layout.showNav, w.demo == .blackhole,
            let panel = window, panel.attachedSheet == nil
        else { throw Failure("frame check requires isolated Lab Pod tables") }
        let origin = panel.frame.origin
        let selection = w.selection
        let activationPolicy = NSApp.activationPolicy()
        defer {
            w.selection = selection
            panel.setFrameOrigin(origin)
            panel.orderBack(nil)
            NSApp.setActivationPolicy(activationPolicy)
        }
        // The rest of self-check runs as an accessory app. Use regular activation
        // while measuring real, foreground shortcuts so AppKit can assign a key window.
        guard NSApp.setActivationPolicy(.regular) else { throw Failure("Lab could not become a foreground app") }
        panel.center()
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))
        let focusDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < focusDeadline,
            !panel.isKeyWindow || !NSApp.isActive
                || !panel.occlusionState.contains(.visible)
        {
            try await Task.sleep(for: .milliseconds(50))
        }
        func verify() throws {
            guard panel.isKeyWindow, NSApp.isActive, panel.occlusionState.contains(.visible),
                panel.attachedSheet == nil, !panel.isMiniaturized
            else {
                throw Failure(
                    "Lab window must stay visible and focused for the frame check "
                        + "(active=\(NSApp.isActive), key=\(panel.isKeyWindow), "
                        + "visible=\(panel.occlusionState.contains(.visible)), sheet=\(panel.attachedSheet != nil))"
                )
            }
            guard w.sessions[0].stale, w.sessions[1].isOnline, w.demo == .blackhole else {
                throw Failure("Lab isolation lost during frame check")
            }
        }
        try verify()
        let content = try await SCShareableContent.currentProcess
        guard
            let own = content.windows.first(where: {
                $0.windowID == CGWindowID(panel.windowNumber) && $0.owningApplication?.processID == getpid()
                    && $0.isOnScreen
            })
        else { throw Failure("ScreenCaptureKit cannot see this process's Lab window") }
        let config = SCStreamConfiguration()
        config.width = Int(panel.frame.width)
        config.height = Int(panel.frame.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        config.showsCursor = false
        config.minimumFrameInterval = .zero
        let output = LabFrameOutput(sidebar: Int(w.layout.navWidth))
        let stream = SCStream(
            filter: SCContentFilter(desktopIndependentWindow: own), configuration: config, delegate: output)
        try stream.addStreamOutput(
            output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "Macubernetes.LabFrames"))
        try await stream.startCapture()

        // Enqueue local AppKit events, never global keystrokes. Include application queue time.
        func press(_ index: Int) throws -> UInt64 {
            try verify()
            let text = String(index + 1)
            guard
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                    keyCode: UInt16(18 + index))
            else { throw Failure("could not create Lab shortcut") }
            _ = try output.take()
            let start = mach_absolute_time()
            NSApp.postEvent(event, atStart: false)
            return start
        }
        func calibrate(_ index: Int) async throws -> LabFrame {
            let start = try press(index)
            try await Task.sleep(for: .milliseconds(450))
            try verify()
            guard w.index == index, let last = try output.take().last, last.displayed > start else {
                throw Failure("no fresh Lab window frame after calibration shortcut ⌘\(index + 1)")
            }
            return last
        }
        do {
            let alpha = try await calibrate(0)
            let beta = try await calibrate(1)
            let templates = [
                try LabTemplate(target: alpha, other: beta), try LabTemplate(target: beta, other: alpha),
            ]
            var clock = mach_timebase_info_data_t()
            mach_timebase_info(&clock)
            let ms = Double(clock.numer) / Double(clock.denom) / 1_000_000
            var samples = [[Double](), [Double]()]
            for i in 0..<60 {
                let target = i % 2
                let start = try press(target)
                var match: UInt64?
                while match == nil && Double(mach_absolute_time() - start) * ms < 1500 {
                    try await Task.sleep(for: .milliseconds(8))
                    try verify()
                    match = try output.take().first {
                        $0.displayed > start && templates[target].matches($0)
                    }?.displayed
                }
                guard let match, w.index == target else {
                    throw Failure("missing Lab title and Pod frame after shortcut ⌘\(target + 1), sample \(i + 1)")
                }
                samples[target].append(Double(match - start) * ms)
            }
            for (i, values) in samples.enumerated() {
                let sorted = values.sorted()
                print(
                    "SAMPLE AppKit shortcut to WindowServer ms", w.sessions[i].id, "count", sorted.count,
                    "p95", sorted[28], "max", sorted[29])
            }
            guard samples.allSatisfy({ $0.sorted()[28] <= 150 }) else {
                throw Failure("Lab shortcut to WindowServer P95 exceeded 150 ms")
            }
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try await stream.stopCapture()
        print("PASS 60 in-app shortcuts to first matching WindowServer frame, both directions P95 <= 150 ms")
    }
}
