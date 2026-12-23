#!/usr/bin/env swift
// Run with swift packaging/icon.swift path/to/Macubernetes.icns
import AppKit

private let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

private func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    let components = [16, 8, 0].map { CGFloat((hex >> $0) & 255) / 255 } + [alpha]
    return CGColor(colorSpace: rgb, components: components)!
}

private func render(_ pixels: Int) -> Data {
    // Draw each size independently so the cube's seams stay visible at Finder list sizes.
    let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                           bytesPerRow: pixels * 4, space: rgb,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 1024
    let compact = pixels <= 32
    canvas.translateBy(x: 0, y: CGFloat(pixels))
    canvas.scaleBy(x: scale, y: -scale)
    canvas.setLineCap(.round)
    canvas.setLineJoin(.round)

    func fill(_ path: CGPath, _ colors: [Int], from: CGPoint, to: CGPoint) {
        canvas.saveGState()
        canvas.addPath(path)
        canvas.clip()
        let gradient = CGGradient(colorsSpace: rgb, colors: colors.map { color($0) } as CFArray, locations: nil)!
        canvas.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        canvas.restoreGState()
    }

    func stroke(_ path: CGPath, _ ink: CGColor, _ width: CGFloat) {
        canvas.setStrokeColor(ink)
        canvas.setLineWidth(width)
        canvas.addPath(path)
        canvas.strokePath()
    }

    let bounds = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tile = CGPath(roundedRect: bounds, cornerWidth: 186, cornerHeight: 186, transform: nil)
    canvas.saveGState()
    canvas.setShadow(offset: CGSize(width: 0, height: -13 * scale), blur: 22 * scale, color: color(0x032351, 0.32))
    canvas.setFillColor(color(0x046ADA))
    canvas.addPath(tile)
    canvas.fillPath()
    canvas.restoreGState()
    fill(tile, [0x0DAFFF, 0x0565D6, 0x103995], from: CGPoint(x: 366, y: 100), to: CGPoint(x: 634, y: 924))
    if !compact { stroke(tile, color(0xFFFFFF, 0.24), 5) }

    func facet(_ points: [CGPoint], _ shades: [Int]) {
        let path = CGMutablePath()
        let winding = points.indices.reduce(CGFloat.zero) { area, index in
            let a = points[index]
            let b = points[(index + 1) % points.count]
            return area + (a.x * b.y - b.x * a.y)
        }
        path.addLines(between: winding < 0 ? points : points.reversed())
        path.closeSubpath()
        let frame = path.boundingBoxOfPath
        let outline = path.copy(strokingWithWidth: 24, lineCap: .round, lineJoin: .round, miterLimit: 1)
        path.addPath(outline)
        fill(path, shades, from: frame.origin, to: CGPoint(x: frame.maxX, y: frame.maxY))
    }

    let gap: CGFloat = compact ? 33 : 24
    let left: CGFloat = 306
    let right = 1024 - left
    facet([CGPoint(x: 512, y: 226), CGPoint(x: right - 18, y: 330),
           CGPoint(x: 512, y: 434), CGPoint(x: left + 18, y: 330)], [0xFFFFFF, 0xDCFBFF])
    facet([CGPoint(x: left, y: 330 + gap * 2), CGPoint(x: 512 - gap, y: 444 + gap * 1.45),
           CGPoint(x: 512 - gap, y: 662), CGPoint(x: left, y: 558)], [0xE8F8FF, 0x8DD7FF])
    facet([CGPoint(x: right, y: 330 + gap * 2), CGPoint(x: 512 + gap, y: 444 + gap * 1.45),
           CGPoint(x: 512 + gap, y: 662), CGPoint(x: right, y: 558)], [0x77F9FF, 0x03D3EB])

    let source = CGPoint(x: 250, y: 616)
    let destination = CGPoint(x: 774, y: 616)
    let hop = CGMutablePath()
    hop.move(to: source)
    hop.addCurve(to: destination, control1: CGPoint(x: 355, y: 798), control2: CGPoint(x: 669, y: 798))
    stroke(hop, color(0xF6FFFF), compact ? 48 : 34)
    let radius: CGFloat = compact ? 57 : 47
    for point in [source, destination] {
        canvas.setFillColor(color(0xF6FFFF))
        canvas.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                      width: radius * 2, height: radius * 2))
    }
    return NSBitmapImageRep(cgImage: canvas.makeImage()!).representation(using: .png, properties: [:])!
}

private func main() throws {
    guard CommandLine.arguments.count == 2 else {
        FileHandle.standardError.write(Data("Usage: swift packaging/icon.swift output.icns\n".utf8))
        exit(2)
    }
    let output = URL(fileURLWithPath: CommandLine.arguments[1])
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let suffix = scale == 1 ? "" : "@2x"
            let file = "icon_\(size)x\(size)\(suffix).png"
            try render(size * scale).write(to: folder.appendingPathComponent(file))
        }
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["--convert", "icns", "--output", output.path, folder.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    if iconutil.terminationStatus != 0 { throw CocoaError(.fileWriteUnknown) }
}

try main()
