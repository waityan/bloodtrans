// make-icons — 生成菜单栏模板图（译，黑字透明底）与 AppIcon.iconset。
// 用法: swift make-icons.swift <app目录>   （在 Mac 上跑，build-mac.sh 调用）
import AppKit
import Foundation

let appDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func drawYi(size: CGFloat, color: NSColor, bg: NSColor?, rounded: Bool) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    if let bg {
        bg.setFill()
        let rect = NSRect(x: 0, y: 0, width: size, height: size)
        if rounded {
            NSBezierPath(roundedRect: rect.insetBy(dx: size * 0.06, dy: size * 0.06),
                         xRadius: size * 0.2, yRadius: size * 0.2).fill()
        } else {
            rect.fill()
        }
    }
    let font = NSFont.boldSystemFont(ofSize: size * 0.62)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let s = NSAttributedString(string: "译", attributes: attrs)
    let sz = s.size()
    s.draw(at: NSPoint(x: (size - sz.width) / 2, y: (size - sz.height) / 2))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func writePNG(_ rep: NSBitmapImageRep, _ path: String) {
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
    print("icon \(path) \(data.count)B")
}

let fm = FileManager.default
// 菜单栏模板图 18/36/54
for (px, suffix) in [(18, ""), (36, "@2x"), (54, "@3x")] {
    writePNG(drawYi(size: CGFloat(px), color: .black, bg: nil, rounded: false),
             "\(appDir)/MenuBarTemplate\(suffix).png")
}
// AppIcon：青绿圆角底 + 白字
let iconset = "\(appDir)/icon.iconset"
try? fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)
let teal = NSColor(calibratedRed: 0.05, green: 0.55, blue: 0.50, alpha: 1)
for (name, px) in [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32),
                   ("icon_32x32@2x", 64), ("icon_128x128", 128),
                   ("icon_128x128@2x", 256), ("icon_256x256@2x", 512)] {
    writePNG(drawYi(size: CGFloat(px), color: .white, bg: teal, rounded: true),
             "\(iconset)/\(name).png")
}
