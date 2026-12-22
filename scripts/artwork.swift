// Render the icon, layout illustration and installer artwork with AppKit.
// Run from the project root with make artwork.
import AppKit

guard let publisher = NSImage(contentsOfFile: "Resources/AmarLogo.svg"), publisher.size.width > 0 else {
    fatalError("Cannot load Resources/AmarLogo.svg")
}

func wordmark(x: CGFloat, y: CGFloat, width: CGFloat) {
    let height = width * publisher.size.height / publisher.size.width
    publisher.draw(in: NSRect(x: x, y: y, width: width, height: height))
}

let work = CommandLine.arguments.dropFirst().first ?? ".build/artwork"
let icons = "\(work)/Multi.iconset"
try FileManager.default.createDirectory(atPath: icons, withIntermediateDirectories: true)

func render(_ path: String, width: Int, height: Int, scale: CGFloat, draw: () -> Void) throws {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    NSGraphicsContext.current!.cgContext.scaleBy(x: scale, y: scale)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
}

func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat,
         _ top: Int, _ bottom: Int) {
    let shape = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
    NSGradient(starting: color(top), ending: color(bottom))!.draw(in: shape, angle: -90)
}

func label(_ text: String, at x: CGFloat, _ y: CGFloat, size: CGFloat, ink: Int,
           weight: NSFont.Weight = .semibold, centered: Bool = true) {
    let string = NSAttributedString(string: text, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color(ink)])
    string.draw(at: NSPoint(x: centered ? x - string.size().width / 2 : x, y: y))
}

func panel(_ center: CGFloat, _ y: CGFloat, _ w: CGFloat, primary: Bool) {
    let u = w / 100
    let x = center - w / 2
    box(center - 5*u, y, 10*u, 16*u, u, 0x7894bb, 0xe4f3ff)
    box(center - 20*u, y, 40*u, 4*u, 2*u, 0xffffff, 0xa9bfd6)
    box(x, y + 11*u, w, 64*u, 7*u, 0xffffff, 0xbcd0ef)
    box(x + 4*u, y + 15*u, 92*u, 56*u, 4*u, primary ? 0x62ffe4 : 0x80dcff,
        primary ? 0x007eac : 0x2347d1)
    let wave = NSBezierPath()
    wave.move(to: NSPoint(x: x + 4*u, y: y + 29*u))
    wave.curve(to: NSPoint(x: x + 96*u, y: y + 58*u),
               controlPoint1: NSPoint(x: x + 50*u, y: y + 68*u),
               controlPoint2: NSPoint(x: x + 54*u, y: y + 21*u))
    wave.line(to: NSPoint(x: x + 96*u, y: y + 21*u))
    wave.curve(to: NSPoint(x: x + 4*u, y: y + 29*u),
               controlPoint1: NSPoint(x: x + 62*u, y: y + 55*u),
               controlPoint2: NSPoint(x: x + 56*u, y: y + 10*u))
    NSColor.white.withAlphaComponent(0.36).setFill()
    wave.fill()
}

for size in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let pixels = size * factor
        let name = "icon_\(size)x\(size)" + (factor == 2 ? "@2x" : "") + ".png"
        try render("\(icons)/\(name)", width: pixels, height: pixels, scale: CGFloat(pixels)/1024) {
            box(100, 100, 824, 824, 185, 0x2d487c, 0x081331)
            panel(350, 415, 400, primary: false)
            panel(674, 415, 400, primary: false)
            box(256, 286, 512, 336, 38, 0x122749, 0x081331)
            panel(512, 244, 482, primary: true)
        }
    }
}

try render("docs/hybrid.png", width: 1680, height: 540, scale: 2) {
    box(0, 0, 840, 270, 20, 0x162d52, 0x091831)
    for (x, title) in [(160, "Virtual HiDPI"), (420, "Native HiDPI"), (680, "Virtual HiDPI")] {
        panel(CGFloat(x), 87, 204, primary: x == 420)
        label(title, at: CGFloat(x), 51, size: 19, ink: x == 420 ? 0x6dffe1 : 0xacdfff)
    }
    label("3840 × 2160   ·   2×   ·   60 Hz on each display", at: 420, 18, size: 15, ink: 0xd4e2fa, weight: .regular)
}

try render("docs/release.png", width: 1280, height: 400, scale: 2) {
    box(0, 0, 640, 200, 0, 0xf4fbff, 0xdcedff)
    let icon = NSImage(contentsOfFile: "\(icons)/icon_256x256@2x.png")!
    icon.draw(in: NSRect(x: 16, y: 12, width: 176, height: 176))
    wordmark(x: 208, y: 133, width: 80)
    label("ForceHiDPI-Multi", at: 208, 76, size: 39, ink: 0x122749, centered: false)
    label("Native and virtual HiDPI for multiple displays", at: 208, 48,
          size: 17, ink: 0x324965, weight: .regular, centered: false)
}

for scale in [1, 2] {
    let suffix = scale == 2 ? "@2x" : ""
    try render("\(work)/Install\(suffix).png", width: 620*scale, height: 360*scale, scale: CGFloat(scale)) {
        box(0, 0, 620, 360, 0, 0xe2f3ff, 0xf9fbff)
        label("Install ForceHiDPI-Multi", at: 310, 287, size: 26, ink: 0x122749)
        label("Drag the app to Applications.", at: 310, 253, size: 16, ink: 0x324965, weight: .regular)
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 271, y: 169))
        arrow.line(to: NSPoint(x: 349, y: 169))
        arrow.move(to: NSPoint(x: 331, y: 187))
        arrow.line(to: NSPoint(x: 349, y: 169))
        arrow.line(to: NSPoint(x: 331, y: 151))
        arrow.lineWidth = 6
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        color(0x1765af).setStroke()
        arrow.stroke()
        wordmark(x: 518, y: 22, width: 80)
        label("Open the app from Applications, then look in the menu bar.", at: 26, 25,
              size: 14, ink: 0x324965, weight: .regular, centered: false)
    }
}
