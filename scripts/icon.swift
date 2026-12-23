// Dessine l'icône de l'app : swift scripts/icon.swift <dossier.iconset>
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let context = NSGraphicsContext.current!.cgContext
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGradient(starting: NSColor(red: 1, green: 0.48, blue: 0.26, alpha: 1), ending: NSColor(red: 0.93, green: 0.2, blue: 0.16, alpha: 1))!
        .draw(in: tile, angle: -90)
    tile.addClip()
    // Un vinyle qui dépasse d'un bac.
    func disc(_ radius: CGFloat, _ color: NSColor) {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 512 - radius, y: 560 - radius, width: radius * 2, height: radius * 2)).fill()
    }
    disc(262, NSColor(white: 0.09, alpha: 1))
    for radius in [222, 186, 150] as [CGFloat] {
        NSColor(white: 0.24, alpha: 1).setStroke()
        let groove = NSBezierPath(ovalIn: NSRect(x: 512 - radius, y: 560 - radius, width: radius * 2, height: radius * 2))
        groove.lineWidth = 7
        groove.stroke()
    }
    disc(98, NSColor(red: 1, green: 0.8, blue: 0.35, alpha: 1))
    disc(20, NSColor(white: 0.09, alpha: 1))
    NSColor(white: 1, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 212, y: 220, width: 600, height: 270), xRadius: 44, yRadius: 44).fill()
    NSColor(red: 0.93, green: 0.2, blue: 0.16, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 412, y: 330, width: 200, height: 54), xRadius: 27, yRadius: 27).fill()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
