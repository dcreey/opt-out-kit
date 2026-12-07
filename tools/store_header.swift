// The App Store's "Header and Search Results" images (store/metadata.md, "Header and search results"): the app icon's gold sun on black, the app's own
// screens on either side, and in the search result a headline. What must always show stays inside Apple's art safe area; the screens are in the area that
// may be cropped on some devices.
//
//   swift tools/store_header.swift <folder of c-*.png from tools/store_media.sh> <output folder>
//
// Writes header.png (3840 x 1646, safe area 1646 x 661 at 1097, 493) and search.png (3840 x 2560, safe area 2168 x 1030 at 836, 765), with no alpha channel.
import AppKit

let args = CommandLine.arguments
guard args.count == 3 else { print("usage: swift tools/store_header.swift <raw folder> <out folder>"); exit(2) }
let raw = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2])
let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let icon = NSImage(contentsOf: repo.appendingPathComponent("App/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png"))!
let gold = NSColor(srgbRed: 0.98, green: 0.72, blue: 0.24, alpha: 1)
let black = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)
func shot(_ name: String) -> NSImage {
    guard let i = NSImage(contentsOf: raw.appendingPathComponent(name + ".png")) else { print("store_header: missing \(name).png"); exit(1) }
    return i
}

/// Draws into a black canvas of `w` x `h` (y measured from the top, as Apple's safe areas are) and writes it as a PNG without alpha.
func canvas(_ w: Int, _ h: Int, _ name: String, _ body: (_ rect: (CGFloat, CGFloat, CGFloat, CGFloat) -> NSRect) -> Void) throws {
    let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
    black.setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
    body { x, y, rw, rh in NSRect(x: x, y: CGFloat(h) - y - rh, width: rw, height: rh) }
    NSGraphicsContext.restoreGraphicsState()
    try NSBitmapImageRep(cgImage: cg.makeImage()!).representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
    print(name)
}

/// A screen of the app with rounded corners and a thin gold edge, tilted a little, faded by `alpha`.
func phone(_ image: NSImage, in r: NSRect, tilt: CGFloat, alpha: CGFloat) {
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.saveGState()
    ctx.translateBy(x: r.midX, y: r.midY); ctx.rotate(by: tilt * .pi / 180); ctx.translateBy(x: -r.midX, y: -r.midY)
    ctx.setAlpha(alpha)
    let radius = r.width * 0.09
    gold.withAlphaComponent(0.6).setFill(); NSBezierPath(roundedRect: r.insetBy(dx: -8, dy: -8), xRadius: radius + 8, yRadius: radius + 8).fill()
    NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).addClip()
    image.draw(in: r)
    ctx.restoreGState()
}

/// The sun, with a soft gold glow behind it (the icon's own black square disappears on the black page).
func sun(in r: NSRect) {
    let ctx = NSGraphicsContext.current!.cgContext
    let colors = [gold.withAlphaComponent(0.30).cgColor, gold.withAlphaComponent(0.10).cgColor, gold.withAlphaComponent(0).cgColor] as CFArray
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 0.45, 1])!
    let c = CGPoint(x: r.midX, y: r.midY)
    ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: r.width * 0.95, options: [])
    icon.draw(in: r, from: .zero, operation: .lighten, fraction: 1)
}

func text(_ s: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, in r: NSRect, align: NSTextAlignment = .left) {
    let style = NSMutableParagraphStyle(); style.alignment = align; style.lineHeightMultiple = 1.0
    NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style])
        .draw(with: r, options: [.usesLineFragmentOrigin, .usesFontLeading])
}

let phoneW: CGFloat = 640, phoneH: CGFloat = phoneW * 2868 / 1320

// Header: the sun in the middle of the safe area, two screens on each side in the area that may be cropped.
try canvas(3840, 1646, "header.png") { rect in
    phone(shot("c-run-report"), in: rect(240, 330, phoneW, phoneH), tilt: 6, alpha: 0.55)
    phone(shot("c-first"), in: rect(980, 190, phoneW, phoneH), tilt: 3, alpha: 0.85)
    phone(shot("c-activity"), in: rect(2220, 190, phoneW, phoneH), tilt: -3, alpha: 0.85)
    phone(shot("c-summary"), in: rect(2960, 330, phoneW, phoneH), tilt: -6, alpha: 0.55)
    let s: CGFloat = 900
    sun(in: rect(1920 - s / 2, 823 - s / 2, s, s))
}

// Search result: the headline and the sun inside the safe area, screens to the right in the area that may be cropped.
try canvas(3840, 2560, "search.png") { rect in
    phone(shot("c-batch"), in: rect(3420, 520, 820, 820 * 2868 / 1320), tilt: -5, alpha: 0.55)
    phone(shot("c-first"), in: rect(3060, 640, 820, 820 * 2868 / 1320), tilt: -2, alpha: 0.9)
    sun(in: rect(836, 805, 950, 950))
    text("Get your data back from 830 data brokers", size: 150, weight: .heavy, color: gold, in: rect(1860, 800, 1144, 640))
    text("Free. Open source. No account.", size: 84, weight: .semibold, color: .white, in: rect(1860, 1460, 1144, 300))
}
