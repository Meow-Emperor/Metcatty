// Draws the Metcatty DMG window background: an arrow from the app icon to the
// Applications shortcut plus a short install hint.
//   swift scripts/dmg-background.swift <out.png> [scale]     # scale 1 or 2
// Layout must match scripts/make-dmg.sh (640×400 pt, icons centred at x=160 / x=480, y=190).
import AppKit

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write(Data("usage: dmg-background.swift <out.png> [scale]\n".utf8))
    exit(2)
}
let outPath = args[1]
let scale = CGFloat(Double(args.count >= 3 ? args[2] : "1") ?? 1)
let width: CGFloat = 640, height: CGFloat = 400

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { fatalError("cannot allocate bitmap") }
rep.size = NSSize(width: width, height: height)  // draw in points

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Background
let bounds = NSRect(x: 0, y: 0, width: width, height: height)
NSGradient(
    starting: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1),
    ending: NSColor(srgbRed: 0.89, green: 0.90, blue: 0.92, alpha: 1)
)!.draw(in: bounds, angle: -90)

// Arrow between the icons (Finder y=190 from the top → 210 from the bottom)
let arrowY = height - 190
let arrowColor = NSColor(srgbRed: 0.45, green: 0.47, blue: 0.52, alpha: 1)
arrowColor.setFill()
let shaft = NSBezierPath(
    roundedRect: NSRect(x: 252, y: arrowY - 5, width: 108, height: 10), xRadius: 5, yRadius: 5)
shaft.fill()
let head = NSBezierPath()
head.move(to: NSPoint(x: 392, y: arrowY))
head.line(to: NSPoint(x: 352, y: arrowY + 24))
head.line(to: NSPoint(x: 352, y: arrowY - 24))
head.close()
head.fill()

// Text
func drawCentered(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
        .paragraphStyle: style,
    ]
    let str = NSAttributedString(string: text, attributes: attrs)
    let h = str.size().height
    str.draw(in: NSRect(x: 0, y: y - h / 2, width: width, height: h))
}

let titleColor = NSColor(srgbRed: 0.16, green: 0.17, blue: 0.20, alpha: 1)
let hintColor = NSColor(srgbRed: 0.38, green: 0.40, blue: 0.45, alpha: 1)
drawCentered("安装 Metcatty", y: height - 48, size: 22, weight: .semibold, color: titleColor)
drawCentered("将 Metcatty 拖到右侧的「应用程序」文件夹", y: 78, size: 15, weight: .medium, color: hintColor)
drawCentered("Drag Metcatty onto the Applications folder to install", y: 52, size: 12, weight: .regular, color: hintColor)

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("PNG encoding failed") }
do {
    try png.write(to: URL(fileURLWithPath: outPath))
} catch {
    FileHandle.standardError.write(Data("write failed: \(error)\n".utf8))
    exit(1)
}
print("✔ \(outPath) (\(rep.pixelsWide)×\(rep.pixelsHigh))")
