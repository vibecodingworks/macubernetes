#!/usr/bin/env swift
// Run with swift packaging/icon.swift path/to/Macubernetes.icns
import Foundation
import ImageIO
import UniformTypeIdentifiers

private func main() throws {
    guard CommandLine.arguments.count == 2 else {
        FileHandle.standardError.write(Data("Usage: swift packaging/icon.swift output.icns\n".utf8))
        exit(2)
    }
    let output = URL(fileURLWithPath: CommandLine.arguments[1])
    let artwork = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Macubernetes.png")
    guard let source = CGImageSourceCreateWithURL(artwork as CFURL, nil),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int, width >= 1024,
        properties[kCGImagePropertyPixelHeight] as? Int == width
    else {
        FileHandle.standardError.write(Data("Expected a square Macubernetes.png of at least 1024 px.\n".utf8))
        exit(1)
    }
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }

    // Downsample each representation from the approved artwork, including its transparent margins.
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let pixels = size * scale
            let suffix = scale == 1 ? "" : "@2x"
            let file = folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                image.width == pixels, image.height == pixels,
                let writer = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileReadCorruptFile) }
            CGImageDestinationAddImage(writer, image, nil)
            guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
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
