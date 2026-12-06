import AppKit

/// 一欄字幕的顯示層：固定行數的裁切框 + 整行上推動畫。
///
/// 為什麼要「裁切框 + 3 行高的 label」（都是離屏量出來的，不要靠猜）：
///  - **`NSTextField` 的高度決定它畫得出幾行。** 22pt 每行 26pt：高度 77.73 只畫 2 行，
///    給到 78 才畫得出第 3 行；所以要「滑動」就必須讓 label 高到能畫 3 行，再用裁切框擋掉。
///  - **多行 `NSTextField` 是貼齊頂端、不是垂直置中。** 高度 64 與 52 畫出來的字位置完全相同
///    （空白留在下面），所以 label 變高不會把字往下擠。
///  - **裁切框高度必須剛好等於可見行數 × 行高。** 多留就會在第 3 行存在時露出一條字的頭
///    （上推前的那一幀看起來像閃一下）。
final class CaptionColumnView {
    let clip = NSView()
    let label: NSTextField
    /// 一行的高度（用文字系統量，22pt → 26.0、18pt → 21.0）
    let lineHeight: CGFloat
    let visibleLines: Int

    /// 動畫結束時通知外層（外層用它決定何時可以拍快照）
    var onFinish: (() -> Void)?

    /// 上推一次要花的時間
    let animationDuration: TimeInterval = 0.18

    private let font: NSFont
    private let originalColor: NSColor
    private let translationColor: NSColor
    private var top: NSLayoutConstraint!
    private var timer: Timer?
    private(set) var animationStart: CFTimeInterval = 0
    private(set) var animating = false
    /// 上次看到的「已被推掉的行數」（來自 `LineColumn.overflowLines`）
    private var lastOverflow = 0
    /// 最新一次要顯示的內容（動畫期間先記著，結束才套上去）
    private var lastShown = StyledText()

    init(font: NSFont, original: NSColor, translation: NSColor, visibleLines: Int) {
        self.font = font
        self.originalColor = original
        self.translationColor = translation
        self.visibleLines = max(1, visibleLines)
        self.lineHeight = Self.lineHeight(of: font)

        clip.wantsLayer = true
        clip.layer?.masksToBounds = true          // 第 3 行要真的被擋掉

        label = NSTextField(labelWithString: "")
        label.font = font
        label.textColor = original
        label.alignment = .left
        label.usesSingleLineMode = false
        label.maximumNumberOfLines = self.visibleLines + 1     // 動畫期間要塞 3 行
        label.lineBreakMode = .byClipping
        label.cell?.wraps = false
        label.cell?.isScrollable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(label)

        top = label.topAnchor.constraint(equalTo: clip.topAnchor, constant: 0)
        NSLayoutConstraint.activate([
            top,
            label.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            label.heightAnchor.constraint(equalToConstant: CGFloat(self.visibleLines + 1) * lineHeight),
        ])
    }

    /// 行高要用文字系統量（`boundingRect` ÷ 行數），不能用字形高度：
    /// 22pt 實測 26.0（字形量 25.91）、18pt 實測 21.0（字形量 21.20）；拿字形值當 label 高度會少畫一行。
    static func lineHeight(of font: NSFont) -> CGFloat {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byClipping
        let attr = NSAttributedString(string: "字\n字", attributes: [.font: font, .paragraphStyle: para])
        let r = attr.boundingRect(with: NSSize(width: 400, height: 10000),
                                  options: [.usesLineFragmentOrigin, .usesFontLeading])
        return max(1, (r.height / 2).rounded())
    }

    /// 裁切框高度＝可見行數 × 行高（剛好，不要多留）
    var clipHeight: CGFloat { CGFloat(visibleLines) * lineHeight }

    var isAnimating: Bool { animating }
    var currentOffset: CGFloat { top.constant }

    /// 顯示最新內容。`overflow` = `LineColumn.overflowLines`：
    /// **只增加 1** 時播一次上推動畫（第一次長出第二行、一次推掉多行都不播）。
    func show(_ shown: StyledText, overflow: Int, overflowContent: @autoclosure () -> StyledText) {
        lastShown = shown
        let delta = overflow - lastOverflow
        lastOverflow = overflow

        if animating { return }                  // 動畫中：只記內容，結束再畫
        guard delta == 1 else {
            paint(shown)
            setOffset(0)
            return
        }
        // 起點＝3 行版本：要被推掉的那行還在最上面、新的那行在裁切框外 → 與舊畫面完全一樣
        paint(overflowContent())
        setOffset(0)
        animating = true
        animationStart = CACurrentMediaTime()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self, self.animating else { return }
            self.tick(CACurrentMediaTime())
        }
    }

    /// 一幀：label 往上滑一個行高（ease-out cubic；60Hz 約 11 幀）
    func tick(_ now: CFTimeInterval) {
        guard animating else { return }
        let t = min(1, max(0, (now - animationStart) / animationDuration))
        setOffset(-CGFloat(1 - pow(1 - t, 3)) * lineHeight)
        if t >= 1 { finishPush() }
    }

    private func finishPush() {
        timer?.invalidate()
        timer = nil
        animating = false
        setOffset(0)
        paint(lastShown)                          // 收尾一律換成最新的兩行
        onFinish?()
    }

    /// 停止字幕 / 重新開始：動畫、內容、位移全部歸零
    func reset() {
        timer?.invalidate()
        timer = nil
        animating = false
        lastOverflow = 0
        lastShown = StyledText()
        paint(StyledText())
        setOffset(0)
    }

    /// 把 label 上移多少（0 = 正常位置、-lineHeight = 剛好滑掉一行）；動畫與離屏探針共用
    func setOffset(_ v: CGFloat) {
        top.constant = v
        clip.layoutSubtreeIfNeeded()
    }

    private func paint(_ s: StyledText) {
        label.attributedStringValue = render(s)
    }

    /// 逐字上色：原文一色、譯文一色
    private func render(_ s: StyledText) -> NSAttributedString {
        let out = NSMutableAttributedString()
        guard !s.text.isEmpty else { return out }
        let chars = Array(s.text)
        var i = 0
        while i < chars.count {
            let tone = i < s.tones.count ? s.tones[i] : false
            var j = i
            while j < chars.count, (j < s.tones.count ? s.tones[j] : false) == tone { j += 1 }
            out.append(NSAttributedString(string: String(chars[i..<j]),
                                          attributes: [.font: font,
                                                       .foregroundColor: tone ? translationColor : originalColor]))
            i = j
        }
        return out
    }
}
