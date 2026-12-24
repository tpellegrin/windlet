// Draws the app icon: five blades on a rounded square. Usage: icon <folder.iconset>
import AppKit

let folder = URL(filePath: CommandLine.arguments[1])

func draw(pixels: Int) -> Data {
    let image = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    let context = NSGraphicsContext.current!.cgContext
    context.scaleBy(x: Double(pixels) / 1024, y: Double(pixels) / 1024)

    let plate = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(
        starting: NSColor(srgbRed: 0.16, green: 0.30, blue: 0.48, alpha: 1),
        ending: NSColor(srgbRed: 0.08, green: 0.14, blue: 0.25, alpha: 1)
    )!.draw(in: plate, angle: -90)

    context.translateBy(x: 512, y: 512)
    NSColor(srgbRed: 0.90, green: 0.95, blue: 1.0, alpha: 1).setFill()
    for _ in 0..<5 {
        let blade = NSBezierPath()
        blade.move(to: NSPoint(x: 18, y: 78))
        blade.curve(to: NSPoint(x: 150, y: 285), controlPoint1: NSPoint(x: 20, y: 180), controlPoint2: NSPoint(x: 70, y: 262))
        blade.curve(to: NSPoint(x: -62, y: 262), controlPoint1: NSPoint(x: 90, y: 352), controlPoint2: NSPoint(x: -20, y: 340))
        blade.curve(to: NSPoint(x: -48, y: 64), controlPoint1: NSPoint(x: -100, y: 192), controlPoint2: NSPoint(x: -86, y: 118))
        blade.close()
        blade.fill()
        context.rotate(by: 2 * .pi / 5)
    }
    NSBezierPath(ovalIn: NSRect(x: -52, y: -52, width: 104, height: 104)).fill()
    return image.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(pixels: size).write(to: folder.appending(path: "icon_\(size)x\(size).png"))
    try draw(pixels: size * 2).write(to: folder.appending(path: "icon_\(size)x\(size)@2x.png"))
}
