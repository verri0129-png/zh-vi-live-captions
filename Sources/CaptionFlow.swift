import AppKit

/// 一段帶「逐字顏色」的文字：`tones[i]` 指出第 i 個字是原文（false）還是譯文（true）。
/// 顏色本身由顯示層決定（原文一色、譯文一色），排版層只負責把字形與 tone 一起搬。
struct StyledText {
    var text: String = ""
    var tones: [Bool] = []

    var isEmpty: Bool { text.isEmpty }

    /// 依序附上一段文字，並把它整段標成原文或譯文
    mutating func append(_ piece: String, isTranslation: Bool) {
        guard !piece.isEmpty else { return }
        if tones.count < text.count { tones += Array(repeating: false, count: text.count - tones.count) }
        text += piece
        tones += Array(repeating: isTranslation, count: piece.count)
    }
}

/// 單欄字幕的「行式」排版。
///
/// 行為（依據字幕社群/標準的共識）：
///
///  1. **逐字往右長**：新字只接在目前這一行的尾巴，已顯示的字位置不動。
///  2. **整行上推**：一行填滿才換下一行；**畫面沒佔滿就什麼都不移除**，只有整欄 `maxLines` 行
///     都滿了，最上面那一行才會被推掉。
///  3. **斷行點凍結**：一行填滿就固定住，之後不再重新換行。
///  4. **更正政策**：來源文字被原地改字時直接換掉來源（`lineEnds` 不動 → 版面與位置不變）；
///     差異過大（例如來源被從前面修剪、整體往前挪）就整組重來。
///     （Google CHI 2023 的研究：使用者偏好穩定勝於準確，更正不得破壞既有行的排列。）
///  5. **`wordWrap`**：越南文用——斷行時往前退到空白，單字不會被切成兩行（找不到空白才照字切）。
///  6. **最小停留**：整行上推若距離上次上推不到 `minDwell` 秒，記一次違規（只做指標）。
final class LineColumn {
    let font: NSFont
    private(set) var wrapWidth: CGFloat
    let maxLines: Int
    /// 越南文用：不顯示「還在長的最後一個詞」，等整個詞到齊才顯示
    var holdLastPartialWord = false
    /// 越南文用：斷行時不切開單字
    var wordWrap = false
    /// 整行被推走前至少要停留幾秒
    var minDwell: TimeInterval = 1.2

    /// 目前收到的完整文字（含逐字 tone）
    private var source = StyledText()
    /// 已完成行在 `source.text` 中的結束位移（斷行點，凍結後不再改）
    private var lineEnds: [Int] = []
    private var lastPushAt = Date.distantPast
    /// 安全上限：避免異常輸入造成大量斷行
    private let maxLinesKept = 500

    // 統計（寫進 log / 快照，用來驗收「穩定」這件事）
    private(set) var pushCount = 0
    private(set) var dwellViolations = 0
    private(set) var inPlaceCorrections = 0
    private(set) var skippedRevisions = 0

    init(font: NSFont, wrapWidth: CGFloat, maxLines: Int) {
        self.font = font
        self.wrapWidth = max(40, wrapWidth)
        self.maxLines = max(1, maxLines)
    }

    var frozenCount: Int { lineEnds.last ?? 0 }

    func reset() {
        source = StyledText()
        lineEnds.removeAll()
    }

    /// 面板寬度改變時更新可用寬度（會重排，因為斷行基準變了）
    func updateWrapWidth(_ w: CGFloat) {
        let v = max(40, w)
        guard abs(v - wrapWidth) > 0.5 else { return }
        wrapWidth = v
        reset()
    }

    /// 餵入「這場為止的完整文字」，回傳要顯示的內容（最多 maxLines 行，行間以 \n 分隔，顏色逐字帶著）。
    @discardableResult
    func update(_ incoming: StyledText) -> StyledText {
        let t = holdLastPartialWord ? Self.wholeWords(incoming) : incoming

        // 來源變短（模型大改、或開新的一場）→ 整組重來
        if t.text.count < source.text.count { reset() }

        // 已凍結區域的更正：直接換掉來源（lineEnds 不動 → 版面不變）；
        // 差異過大時整組重來，避免用錯的位移切出錯誤的文字。
        let frozen = frozenCount
        if frozen > 0 && t.text.count >= frozen {
            let newPrefix = String(t.text.prefix(frozen))
            let oldPrefix = String(source.text.prefix(frozen))
            if newPrefix != oldPrefix {
                let common = zip(oldPrefix, newPrefix).prefix { $0 == $1 }.count
                if common >= frozen - 60 {
                    inPlaceCorrections += 1
                } else {
                    skippedRevisions += 1
                    reset()
                }
            }
        }
        source = t

        // 填行：填滿就凍結成完成行（切完不再重排）
        var guardCount = 0
        while lineEnds.count < maxLinesKept, guardCount < maxLinesKept {
            guardCount += 1
            let live = String(source.text.dropFirst(frozenCount))
            guard width(live) > wrapWidth, let k = cutIndex(live) else { break }
            lineEnds.append(frozenCount + k)
            pushCount += 1
            let now = Date()
            if now.timeIntervalSince(lastPushAt) < minDwell { dwellViolations += 1 }
            lastPushAt = now
        }
        return displayed()
    }

    /// 目前已經被推到畫面外的行數（>0 代表最上面那行已經離開）。
    /// 顯示層靠它判斷「要不要播一次上推動畫」：一次只推掉一行 → 動畫；其他情況直接換掉。
    var overflowLines: Int {
        let live = source.text.count > frozenCount ? 1 : 0
        return max(0, lineEnds.count + live - maxLines)
    }

    /// 目前畫面上要顯示的內容：最後 `maxLines` 段（完成行 + 正在長的那一行）。
    /// 給 `maxLines` 比預設多 1 可以拿到「上一行還沒離開」的版本，上推動畫的起點要用它。
    func displayed(maxLines requested: Int? = nil) -> StyledText {
        let limit = max(1, requested ?? maxLines)
        var pairs: [(Int, Int)] = []
        var prev = 0
        for e in lineEnds { pairs.append((prev, e)); prev = e }
        if source.text.count > prev { pairs.append((prev, source.text.count)) }
        let shown = Array(pairs.suffix(limit))
        guard !shown.isEmpty else { return StyledText() }

        var out = StyledText()
        let chars = Array(source.text)
        for (i, pair) in shown.enumerated() {
            let a = max(0, min(pair.0, chars.count))
            let b = max(a, min(pair.1, chars.count))
            if i > 0 { out.append("\n", isTranslation: false) }
            out.text += String(chars[a..<b])
            out.tones += toneSlice(a, b)
        }
        return out
    }

    /// 顯示行數（快照用）
    var displayedLineCount: Int {
        let hasLive = source.text.count > frozenCount
        let done = min(lineEnds.count, maxLines)
        return hasLive ? min(done, maxLines - 1) + 1 : done
    }
    var fullText: String { source.text }

    // MARK: - 內部

    private func toneSlice(_ a: Int, _ b: Int) -> [Bool] {
        guard b > a else { return [] }
        if a >= source.tones.count { return Array(repeating: false, count: b - a) }
        var out = Array(source.tones[a..<min(b, source.tones.count)])
        if out.count < b - a { out += Array(repeating: false, count: b - a - out.count) }
        return out
    }

    private func width(_ s: String) -> CGFloat {
        guard !s.isEmpty else { return 0 }
        return (s as NSString).size(withAttributes: [.font: font]).width
    }

    /// 一行放得下的最大字數（二分搜尋）；放不下 2 個字就回 nil 以免無窮迴圈
    private func lastFittingIndex(_ s: String) -> Int? {
        if width(String(s.prefix(1))) > wrapWidth { return nil }
        var lo = 1, hi = s.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if width(String(s.prefix(mid))) <= wrapWidth { lo = mid } else { hi = mid - 1 }
        }
        return lo >= 2 ? lo : nil
    }

    /// 斷行位置：`wordWrap` 時往前退到空白，讓單字保持完整（空白留在上一行；找不到空白才照字切）
    private func cutIndex(_ s: String) -> Int? {
        guard let k = lastFittingIndex(s) else { return nil }
        guard wordWrap else { return k }
        let prefix = Array(s.prefix(k))
        if let sp = prefix.lastIndex(of: " "), sp >= 2 { return sp + 1 }
        return k
    }

    /// 只保留「已經結束的詞」：最後一個詞若還沒出現空白或標點，就先不顯示（越南文用）
    static func wholeWords(_ s: StyledText) -> StyledText {
        let text = s.text
        guard !text.isEmpty else { return s }
        guard let last = text.last, !" \u{00A0}\n\t.,!?;:…。，！？；：".contains(last) else { return s }
        guard let i = text.lastIndex(of: " ") else { return StyledText() }
        let keep = text.distance(from: text.startIndex, to: i) + 1
        return StyledText(text: String(text.prefix(keep)), tones: Array(s.tones.prefix(keep)))
    }
}
