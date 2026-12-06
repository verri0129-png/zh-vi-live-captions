import AppKit

// 畫 MeetingCaptionSoniox 的 App 圖示：藍色 squircle + 三條字幕橫條（兩條原文、一條譯文）
// 用法: make_icon <輸出資料夾>
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func renderIcon(pixels: Int) -> Data? {
    let size = CGFloat(pixels)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let g = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = g
    let ctx = g.cgContext
    ctx.setShouldAntialias(true)

    // macOS 風格的圓角方形（約佔畫布 80%，圓角 22.37%）
    let margin = size * 0.098
    let side = size - margin * 2
    let rect = CGRect(x: margin, y: margin, width: side, height: side)
    let radius = side * 0.2237
    let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    let colors = [NSColor(srgbRed: 0.29, green: 0.56, blue: 0.98, alpha: 1).cgColor,
                  NSColor(srgbRed: 0.09, green: 0.16, blue: 0.47, alpha: 1).cgColor]
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: size), end: CGPoint(x: 0, y: 0), options: [])
    ctx.restoreGState()

    // 三條字幕橫條：上面兩條白（原文兩行）、下面一條淺藍（譯文）
    func bar(_ yFraction: CGFloat, _ widthFraction: CGFloat, _ color: NSColor) {
        let h = side * 0.108
        let w = side * widthFraction
        let box = CGRect(x: rect.midX - w / 2, y: rect.minY + side * yFraction, width: w, height: h)
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: h / 2, cornerHeight: h / 2, transform: nil))
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }
    bar(0.575, 0.62, NSColor(white: 1, alpha: 0.98))
    bar(0.412, 0.50, NSColor(white: 1, alpha: 0.86))
    bar(0.243, 0.40, NSColor(srgbRed: 0.53, green: 0.87, blue: 1.0, alpha: 1))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

// iconset 需要的尺寸組合（@1x/@2x 對）
let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
let iconset = URL(fileURLWithPath: outDir).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for (name, px) in specs {
    guard let data = renderIcon(pixels: px) else { print("✗ \(name)"); continue }
    try? data.write(to: iconset.appendingPathComponent(name))
    print("  \(name)  \(px)x\(px)  \(data.count / 1024) KB")
}
// 另外輸出一張 1024 的 PNG 方便檢視
if let d = renderIcon(pixels: 1024) {
    try? d.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("AppIcon-preview-1024.png"))
}
print("iconset -> \(iconset.path)")
