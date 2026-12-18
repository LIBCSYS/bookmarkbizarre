// render_icon.swift — the Bookmark Bizarre artwork → every PNG the macOS
// AppIcon set needs (+ Contents.json), and a Logo.imageset for in-app use.
// Icon AND logo source: design/BookmarkBizarre_logo_drawer.webp (J, 2026-12-18:
// "use this as the logo" … "change the app icon"). The eye (BookmarkBizarre_logo.webp) is retired.
// AppKit reads webp natively, so no Homebrew/Python dependency.
//
//   design/render_icon.sh            (compiles + runs this)
//
// Icon: the art sits on a warm near-black rounded square (macOS squircle
// proportions) at 82% of the canvas, so the sepia linework reads at 16px
// and the speckled edge of the source melts into the background.
import AppKit

let args = CommandLine.arguments
guard args.count == 5 else {
    FileHandle.standardError.write("usage: render_icon <icon art> <logo art> <AppIcon.appiconset dir> <Logo.imageset dir>\n".data(using: .utf8)!)
    exit(2)
}
let artURL = URL(fileURLWithPath: args[1])
let logoURL = URL(fileURLWithPath: args[2])
let iconDir = URL(fileURLWithPath: args[3], isDirectory: true)
let logoDir = URL(fileURLWithPath: args[4], isDirectory: true)

guard let art = NSImage(contentsOf: artURL), let logoArt = NSImage(contentsOf: logoURL) else {
    FileHandle.standardError.write("cannot load \(artURL.path) or \(logoURL.path)\n".data(using: .utf8)!)
    exit(1)
}

func canvas(_ pixels: Int, draw: (NSRect) -> Void) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    ctx.imageInterpolation = .high
    NSGraphicsContext.current = ctx
    NSColor.clear.set()
    let full = NSRect(x: 0, y: 0, width: pixels, height: pixels)
    full.fill()
    draw(full)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

/// Fit `image` inside `rect` preserving aspect, centered.
func drawArt(_ image: NSImage = art, in rect: NSRect) {
    let s = image.size
    let k = min(rect.width / s.width, rect.height / s.height)
    let w = s.width * k, h = s.height * k
    image.draw(in: NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h),
               from: .zero, operation: .sourceOver, fraction: 1)
}

func iconPNG(pixels: Int) -> Data {
    canvas(pixels) { full in
        let p = CGFloat(pixels)
        // macOS icon grid: the squircle occupies ~82% of the canvas, radius ~22.5% of its side.
        let side = p * 0.82
        let box = NSRect(x: (p - side) / 2, y: (p - side) / 2, width: side, height: side)
        let path = NSBezierPath(roundedRect: box, xRadius: side * 0.225, yRadius: side * 0.225)
        NSColor(calibratedRed: 0.082, green: 0.070, blue: 0.058, alpha: 1).setFill()   // warm near-black
        path.fill()
        // soft vignette so the parchment pops in the centre
        let grad = NSGradient(colors: [NSColor(calibratedWhite: 1, alpha: 0.10), NSColor(calibratedWhite: 1, alpha: 0)])!
        NSGraphicsContext.current?.saveGraphicsState()
        path.addClip()
        grad.draw(in: box, relativeCenterPosition: NSPoint(x: 0, y: 0.15))
        NSGraphicsContext.current?.restoreGraphicsState()
        drawArt(in: box.insetBy(dx: side * 0.06, dy: side * 0.06))
    }
}

let fm = FileManager.default
try fm.createDirectory(at: iconDir, withIntermediateDirectories: true)
try fm.createDirectory(at: logoDir, withIntermediateDirectories: true)

let slots: [(points: Int, scale: Int)] = [16, 32, 128, 256, 512].flatMap { [($0, 1), ($0, 2)] }
var images: [[String: String]] = []
var cache: [Int: Data] = [:]
for slot in slots {
    let px = slot.points * slot.scale
    let name = "icon_\(slot.points)x\(slot.points)\(slot.scale == 2 ? "@2x" : "").png"
    let png = cache[px] ?? iconPNG(pixels: px)
    cache[px] = png
    try png.write(to: iconDir.appendingPathComponent(name))
    images.append(["idiom": "mac", "size": "\(slot.points)x\(slot.points)", "scale": "\(slot.scale)x", "filename": name])
    print("\(name)  \(px)px")
}
var contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: iconDir.appendingPathComponent("Contents.json"))

// Logo imageset: the drawer artwork (J, 2026-12-18 — "use this as the logo") with
// alpha, 512pt @1x/@2x, for the welcome view and About. The eye stays the icon.
for (scale, px) in [(1, 512), (2, 1024)] {
    let name = "logo\(scale == 2 ? "@2x" : "").png"
    try canvas(px) { full in drawArt(logoArt, in: full) }.write(to: logoDir.appendingPathComponent(name))
    print("\(name)  \(px)px")
}
contents = ["images": [["idiom": "universal", "scale": "1x", "filename": "logo.png"],
                       ["idiom": "universal", "scale": "2x", "filename": "logo@2x.png"]],
            "info": ["author": "xcode", "version": 1],
            "properties": ["preserves-vector-representation": false]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: logoDir.appendingPathComponent("Contents.json"))
print("wrote Contents.json ×2")
