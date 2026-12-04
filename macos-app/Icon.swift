import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for size in [16, 32, 64, 128, 256, 512, 1024] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let scale = CGFloat(size) / 1024
    let transform = NSAffineTransform()
    transform.scale(by: scale)
    transform.concat()
    let background = NSBezierPath(roundedRect: NSRect(x: 64, y: 64, width: 896, height: 896), xRadius: 205, yRadius: 205)
    NSGradient(starting: NSColor(calibratedRed: 0.10, green: 0.27, blue: 0.46, alpha: 1),
               ending: NSColor(calibratedRed: 0.03, green: 0.10, blue: 0.22, alpha: 1))!.draw(in: background, angle: -45)
    NSColor(calibratedRed: 0.43, green: 0.88, blue: 0.73, alpha: 1).setStroke()
    let chip = NSBezierPath(roundedRect: NSRect(x: 248, y: 264, width: 528, height: 496), xRadius: 64, yRadius: 64)
    chip.lineWidth = 34
    chip.stroke()
    for position in stride(from: 344, through: 680, by: 112) {
        let pins = NSBezierPath()
        pins.lineWidth = 26
        pins.move(to: NSPoint(x: position, y: 204)); pins.line(to: NSPoint(x: position, y: 264))
        pins.move(to: NSPoint(x: position, y: 760)); pins.line(to: NSPoint(x: position, y: 820))
        pins.move(to: NSPoint(x: 188, y: position)); pins.line(to: NSPoint(x: 248, y: position))
        pins.move(to: NSPoint(x: 776, y: position)); pins.line(to: NSPoint(x: 836, y: position))
        pins.stroke()
    }
    let text: NSString = "GPU"
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 172, weight: .bold), .foregroundColor: NSColor.white]
    let textSize = text.size(withAttributes: attributes)
    text.draw(at: NSPoint(x: (1024 - textSize.width) / 2, y: 460), withAttributes: attributes)
    let line = NSBezierPath()
    line.lineWidth = 24
    line.lineJoinStyle = .round
    line.move(to: NSPoint(x: 330, y: 382))
    for point in [NSPoint(x: 420, y: 382), NSPoint(x: 470, y: 440), NSPoint(x: 525, y: 340), NSPoint(x: 580, y: 410), NSPoint(x: 695, y: 410)] { line.line(to: point) }
    line.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let data = bitmap.representation(using: .png, properties: [:])!
    for base in [16, 32, 128, 256, 512] {
        if size == base { try data.write(to: destination.appendingPathComponent("icon_\(base)x\(base).png")) }
        if size == base * 2 { try data.write(to: destination.appendingPathComponent("icon_\(base)x\(base)@2x.png")) }
    }
}
