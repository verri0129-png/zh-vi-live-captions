// Renders docs/demo.gif and docs/demo.png off-screen (no window, no microphone) with the app's real
// line layout (CaptionFlow) and column view (CaptionColumnView). The sentences are made up.
//
//   swiftc -o /tmp/render-demo tools/render_demo.swift Sources/CaptionFlow.swift Sources/CaptionColumnView.swift -framework AppKit
//   /tmp/render-demo docs
import AppKit
import ImageIO
import UniformTypeIdentifiers

@main
struct RenderDemo {
    static func main() {
        _ = NSApplication.shared
        let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "docs")
        let size = NSSize(width: 720, height: 160)
        let wrap: CGFloat = 640
        let font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        let zh = "大家好，今天的會議先看示範產品的進度。交期可能要提前兩天，測試報告下午會寄給大家，有問題請直接提出來。"
        let vi = "Chào mọi người, cuộc họp hôm nay trước tiên xem tiến độ của sản phẩm mẫu. Ngày giao hàng có thể phải sớm hơn hai ngày, báo cáo thử nghiệm sẽ gửi cho mọi người vào buổi chiều, có vấn đề gì xin cứ nêu ra. "
        let zhColumn = LineColumn(font: font, wrapWidth: wrap, maxLines: 2)
        let viColumn = LineColumn(font: font, wrapWidth: wrap, maxLines: 2)
        viColumn.holdLastPartialWord = true
        viColumn.wordWrap = true

        let steps = 48
        var frames: [CGImage] = []
        for step in 1...steps {
            var z = StyledText(), v = StyledText()
            z.append(String(zh.prefix(zh.count * step / steps)), isTranslation: false)
            v.append(String(vi.prefix(vi.count * step / steps)), isTranslation: true)
            let shownZh = zhColumn.update(z), shownVi = viColumn.update(v)

            let root = NSView(frame: NSRect(origin: .zero, size: size))
            root.wantsLayer = true
            root.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1).cgColor
            let zhView = CaptionColumnView(font: font, original: .white,
                translation: NSColor(calibratedRed: 1.00, green: 0.84, blue: 0.45, alpha: 1), visibleLines: 2)
            let viView = CaptionColumnView(font: font, original: NSColor(calibratedRed: 0.60, green: 0.80, blue: 1.00, alpha: 1),
                translation: NSColor(calibratedRed: 0.55, green: 0.92, blue: 0.70, alpha: 1), visibleLines: 2)
            for (view, y) in [(zhView, CGFloat(12)), (viView, CGFloat(80))] {
                view.clip.translatesAutoresizingMaskIntoConstraints = false
                root.addSubview(view.clip)
                NSLayoutConstraint.activate([
                    view.clip.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 40),
                    view.clip.widthAnchor.constraint(equalToConstant: wrap),
                    view.clip.topAnchor.constraint(equalTo: root.topAnchor, constant: y),
                    view.clip.heightAnchor.constraint(equalToConstant: view.clipHeight),
                ])
            }
            zhView.show(shownZh, overflow: 0, overflowContent: shownZh)
            viView.show(shownVi, overflow: 0, overflowContent: shownVi)
            root.layoutSubtreeIfNeeded()
            guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { fatalError("no bitmap") }
            root.cacheDisplay(in: root.bounds, to: rep)
            frames.append(rep.cgImage!)
            if step == steps {
                try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("demo.png"))
            }
        }
        let gif = CGImageDestinationCreateWithURL(out.appendingPathComponent("demo.gif") as CFURL,
                                                  UTType.gif.identifier as CFString, frames.count, nil)!
        CGImageDestinationSetProperties(gif, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for (i, frame) in frames.enumerated() {
            let delay = i == frames.count - 1 ? 2.5 : 0.18
            CGImageDestinationAddImage(gif, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(gif))
        print("wrote \(frames.count) frames")
    }
}
