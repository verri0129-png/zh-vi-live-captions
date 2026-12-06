import Foundation

/// 簡體 → 繁體（台灣標準），OpenCC `s2twp` 的做法：單次掃描、詞組優先。
///
/// 兩個關鍵實作細節（做錯就會出「幹涉」「一公裏」這種錯）：
///   1. 每個字元位置先試詞組字典（最長匹配），命中就輸出並消耗，**不再讓單字字典二次改寫**。
///      若改成「整串先跑詞組、再整串跑單字」，詞組字典的保護條目會被單字字典蓋掉。
///   2. 詞組字典必須保留 `key == value` 的條目 —— 那是「這個詞不要改」的保護規則（例如 干涉→干涉）。
///
/// 字典檔放在 `~/Library/Application Support/MeetingCaption/opencc/`，讀不到就整層停用（字幕維持簡體）。
final class S2T {
    static let shared = S2T()

    private var stPhrases: [String: String] = [:]
    private var stChars: [String: String] = [:]
    private var twPhrases: [[String: String]] = []
    private var twVariants: [String: String] = [:]
    private var stMax = 1
    private var twMax = 1
    private(set) var ready = false

    var totalCalls = 0
    var totalMillis = 0.0
    var lastMillis = 0.0

    static var dictDir: URL { Glossary.directory.appendingPathComponent("opencc", isDirectory: true) }

    /// 啟動字幕時呼叫一次；字典載入約 50–90ms。
    func loadIfNeeded() {
        guard !ready else { return }
        let dir = S2T.dictDir
        let t0 = Date()
        stPhrases = Self.load("STPhrases.txt", in: dir, keepNoOp: true, maxLen: &stMax)
        var charMax = 1
        stChars = Self.load("STCharacters.txt", in: dir, keepNoOp: true, maxLen: &charMax)
        for name in ["TWPhrasesIT.txt", "TWPhrasesName.txt", "TWPhrasesOther.txt"] {
            var m = 0
            let d = Self.load(name, in: dir, keepNoOp: true, maxLen: &m)
            if !d.isEmpty { twPhrases.append(d); twMax = max(twMax, m) }
        }
        var vm = 0
        twVariants = Self.load("TWVariants.txt", in: dir, keepNoOp: true, maxLen: &vm)
        twMax = max(twMax, vm)

        guard !stPhrases.isEmpty || !stChars.isEmpty else {
            sonioxLog("s2t: 字典讀不到（\(dir.path)），維持簡體輸出")
            return
        }
        ready = true
        sonioxLog(String(format: "s2t: 已載入 STPhrases %d 條、STCharacters %d 條、TWPhrases %d 組、TWVariants %d 條，耗時 %.0fms",
                         stPhrases.count, stChars.count, twPhrases.count, twVariants.count,
                         Date().timeIntervalSince(t0) * 1000))
    }

    private static func load(_ name: String, in dir: URL, keepNoOp: Bool, maxLen: inout Int) -> [String: String] {
        var map: [String: String] = [:]
        guard let content = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else { return map }
        for line in content.split(separator: "\n") {
            let s = String(line)
            if s.isEmpty || s.hasPrefix("#") { continue }
            let parts = s.components(separatedBy: "\t")
            guard parts.count >= 2 else { continue }
            let key = parts[0]
            guard let first = parts[1].components(separatedBy: " ").first(where: { !$0.isEmpty }) else { continue }
            if key == first && !keepNoOp { continue }
            map[key] = first
            if key.count > maxLen { maxLen = key.count }
        }
        return map
    }

    /// 單一字典的最長匹配套用（用在已經產生的繁體片段上）
    private func apply(_ input: String, _ dict: [String: String], _ maxLen: Int) -> String {
        guard !dict.isEmpty, input.count > 1 else { return dict[input] ?? input }
        if let v = dict[input] { return v }
        let chars = Array(input)
        var out = ""
        var i = 0
        while i < chars.count {
            var matched = false
            var len = min(maxLen, chars.count - i)
            while len >= 2 {
                let key = String(chars[i..<(i + len)])
                if let v = dict[key] { out += v; i += len; matched = true; break }
                len -= 1
            }
            if matched { continue }
            let key = String(chars[i])
            out += dict[key] ?? key
            i += 1
        }
        return out
    }

    func convert(_ input: String) -> String {
        guard ready, !input.isEmpty else { return input }
        let t0 = Date()
        defer {
            let ms = Date().timeIntervalSince(t0) * 1000
            lastMillis = ms
            totalMillis += ms
            totalCalls += 1
        }
        let chars = Array(input)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            var produced: String
            var consume = 1
            var hit: String? = nil
            var len = min(stMax, chars.count - i)
            while len >= 2 {
                let key = String(chars[i..<(i + len)])
                if let v = stPhrases[key] { hit = v; consume = len; break }
                len -= 1
            }
            if let h = hit {
                produced = h
            } else {
                let key = String(chars[i])
                produced = stChars[key] ?? key
            }
            for d in twPhrases { produced = apply(produced, d, twMax) }
            produced = apply(produced, twVariants, twMax)
            out += produced
            i += consume
        }
        return out
    }

    var averageMillis: Double { totalCalls == 0 ? 0 : totalMillis / Double(totalCalls) }
}
