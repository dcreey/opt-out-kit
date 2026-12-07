// The App Store screenshots with their captions (store/metadata.md, "Screenshots and app preview"): each of the app's own screenshots, made by
// tools/store_media.sh, is set on a black page under a headline and a line that say what the screen does, in the app icon's gold.
//
//   swift tools/store_frames.swift <folder of c-*.png> <output folder>
//
// The captions and their order come from the table under "**Screenshot captions**" in store/metadata.md: | n | c-name | headline | line |.
// Writes 1-name.png ... at 1320 x 2868 (the 6.9-inch display).
import AppKit

let args = CommandLine.arguments
guard args.count == 3 else { print("usage: swift tools/store_frames.swift <raw folder> <out folder>"); exit(2) }
let raw = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2])
let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let metadata = try String(contentsOf: repo.appendingPathComponent("store/metadata.md"), encoding: .utf8)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

struct Caption { let n: Int; let shot: String; let headline: String; let line: String }
let table = metadata.components(separatedBy: "**Screenshot captions**")[1].components(separatedBy: "\n\n")[1]
let captions: [Caption] = table.split(separator: "\n").compactMap { row in
    let cells = row.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    guard cells.count == 4, let n = Int(cells[0]) else { return nil }
    return Caption(n: n, shot: cells[1].replacingOccurrences(of: "`", with: ""), headline: cells[2], line: cells[3])
}
guard !captions.isEmpty, captions.count <= 10 else { print("store_frames: expected 1 to 10 captions, found \(captions.count)"); exit(1) }

let width = 1320, height = 2868
let gold = NSColor(srgbRed: 0.98, green: 0.72, blue: 0.24, alpha: 1)
let page = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)

func draw(_ text: String, font: NSFont, color: NSColor, in rect: NSRect) -> CGFloat {
    let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byWordWrapping; style.lineHeightMultiple = 1.05
    let s = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    let size = s.boundingRect(with: NSSize(width: rect.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
    s.draw(with: NSRect(x: rect.minX, y: rect.maxY - size.height, width: rect.width, height: size.height), options: [.usesLineFragmentOrigin, .usesFontLeading])
    return ceil(size.height)
}

for c in captions {
    guard let shot = NSImage(contentsOf: raw.appendingPathComponent(c.shot + ".png")) else { print("store_frames: missing \(c.shot).png"); exit(1) }
    // No alpha channel: App Store Connect refuses screenshots with one.
    let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
    page.setFill(); NSRect(x: 0, y: 0, width: width, height: height).fill()
    // Text from the top (AppKit's y grows upwards).
    var top = CGFloat(height) - 150
    let margin: CGFloat = 90
    top -= draw(c.headline, font: .systemFont(ofSize: 104, weight: .heavy), color: gold, in: NSRect(x: margin, y: 0, width: CGFloat(width) - 2 * margin, height: top))
    top -= 40
    top -= draw(c.line, font: .systemFont(ofSize: 54, weight: .medium), color: .white, in: NSRect(x: margin, y: 0, width: CGFloat(width) - 2 * margin, height: top))
    // The screenshot below, as large as fits, with rounded corners and a thin gold edge.
    let room = top - 90 - 110
    let scale = min(room / shot.size.height, (CGFloat(width) - 2 * 130) / shot.size.width)
    let w = shot.size.width * scale, h = shot.size.height * scale
    let frame = NSRect(x: (CGFloat(width) - w) / 2, y: 110, width: w, height: h)
    let radius = 70 * scale / 0.75
    let edge = NSBezierPath(roundedRect: frame.insetBy(dx: -6, dy: -6), xRadius: radius + 6, yRadius: radius + 6)
    gold.withAlphaComponent(0.55).setFill(); edge.fill()
    NSGraphicsContext.current?.saveGraphicsState()
    NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius).addClip()
    shot.draw(in: frame)
    NSGraphicsContext.current?.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    let name = c.shot.hasPrefix("c-") ? String(c.shot.dropFirst(2)) : c.shot
    let rep = NSBitmapImageRep(cgImage: cg.makeImage()!)
    try rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("\(c.n)-\(name).png"))
    print("\(c.n)-\(name).png")
}
