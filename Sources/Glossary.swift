import Foundation

enum Glossary {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MeetingCaption", isDirectory: true)
    }

    static var termsURL: URL { directory.appendingPathComponent("glossary.txt") }
    static var correctionsURL: URL { directory.appendingPathComponent("corrections.txt") }
    static var viCorrectionsURL: URL { directory.appendingPathComponent("vi_corrections.txt") }
    /// Soniox 的 context（terms + translation_terms），由 tools/gen_soniox_context.js 從 data/glossary.json 產生
    static var sonioxContextURL: URL { directory.appendingPathComponent("soniox_context.json") }

    /// 讀 Soniox context 物件；檔案不存在或格式不對時回 nil，由呼叫端退回 glossary.txt。
    static func loadSonioxContext() -> [String: Any]? {
        guard let data = try? Data(contentsOf: sonioxContextURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let ctx = json["context"] as? [String: Any] { return ctx }
        return json   // 也接受檔案本身就是 context 物件
    }

    /// 越→中的語言學規則（glossary.json 的 `rules.vi_to_zh`）。
    /// 原本是英文學術版，實測（32 句離屏）會把「em」一律當主語 → 譯成「我，」，
    /// 反而讓 `anh qua lấy giúp em`（我過去幫你拿）方向譯反。改成中文版＋一行示例才對。
    private static let pronounRules: [String] = [
        "越南文的 em ơi 出現在句首時是「叫對方」的呼語（對象是聽話的人），不是主語——不要譯成妹妹，也不要譯成「我」；自然帶過或省略。",
        "代名詞要按「誰在說話」來譯：說話者自稱 anh/chị（我），稱對方 em（你）；反之亦然。不要直譯成哥哥/妹妹這類親屬稱謂。",
        "例：Em ơi, anh qua lấy giúp em nhé → （欸）我過去幫你拿喔。",
    ]
    private static let pronounTriggers = ["em", "anh", "chị"]

    /// 整詞比對（越南文「em」也會出現在 xem/đem/thêm 裡，用 contains 會誤觸發）。
    private static func containsWord(_ haystack: String, _ needle: String) -> Bool {
        let hay = Array(haystack.lowercased()), nee = Array(needle)
        guard !nee.isEmpty, hay.count >= nee.count else { return false }
        for i in 0...(hay.count - nee.count) where Array(hay[i..<(i + nee.count)]) == nee {
            let before = i == 0 ? " " : hay[i - 1]
            let after = i + nee.count >= hay.count ? " " : hay[i + nee.count]
            if !before.isLetter && !after.isLetter { return true }
        }
        return false
    }

    /// 這句越南文該帶哪幾條規則（沒命中就回空陣列，prompt 不變大）。
    static func relevantViToZhRules(_ text: String) -> [String] {
        if let ctx = loadSonioxContext(),
           let custom = ctx["rules_vi_to_zh"] as? [String], !custom.isEmpty {
            // 詞庫自己帶規則時照它的（不猜 trigger，全部注入）
            return custom
        }
        var out: [String] = []
        if pronounTriggers.contains(where: { containsWord(text, $0) }) { out += pronounRules }
        if containsWord(text, "đơn") {
            out.append("越南文 đơn 在訂單語境要譯成「訂單」。")
        }
        return out
    }

    static func ensureFiles() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: termsURL.path) {
            let header = "# 每行一個詞：人名、公司名、产品名、英文縮寫\n# 修改後請重新按「開始字幕」讓模型重新載入\n"
            try? header.write(to: termsURL, atomically: true, encoding: .utf8)
        }
        if !FileManager.default.fileExists(atPath: correctionsURL.path) {
            let header = "# 每行一個修正：錯字=>正確字\n# 例：黃仁動=>黃仁勳\n"
            try? header.write(to: correctionsURL, atomically: true, encoding: .utf8)
        }
        if !FileManager.default.fileExists(atPath: viCorrectionsURL.path) {
            let header = "# 每行一個越南文修正：模型輸出=>你的標準用語\n"
            try? header.write(to: viCorrectionsURL, atomically: true, encoding: .utf8)
        }
    }

    /// 只給「本機 1.7B ＋ Qwen-MT Flash」用的術語表（與 Soniox 的 context 分開）。
    /// 使用者定調：Soniox 預設不灌詞庫，所以這裡的條目不可以流進 `soniox_context.json`。
    static var mtTermsURL: URL { directory.appendingPathComponent("mt_terms.json") }

    static func loadMTTerms() -> [(String, String)] {
        guard let d = try? Data(contentsOf: mtTermsURL),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [] }
        var out: [(String, String)] = []
        for key in ["zh_to_vi", "vi_to_zh"] {
            guard let m = obj[key] as? [String: String] else { continue }
            for (k, v) in m where !k.isEmpty && !v.isEmpty { out.append((k, v)) }
        }
        return out
    }

    static func loadTerms() -> [String] {
        guard let content = try? String(contentsOf: termsURL, encoding: .utf8) else { return [] }
        return content.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .prefix(1000)
            .map { String($0) }
    }

    static func correct(_ text: String) -> String {
        applyCorrections(text, from: correctionsURL)
    }

    static func correctVietnamese(_ text: String) -> String {
        applyCorrections(text, from: viCorrectionsURL)
    }

    private static func applyCorrections(_ text: String, from url: URL) -> String {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return text }
        var output = text
        for line in content.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let parts = trimmed.components(separatedBy: "=>")
            guard parts.count == 2 else { continue }
            let wrong = parts[0].trimmingCharacters(in: CharacterSet.whitespaces)
            let right = parts[1].trimmingCharacters(in: CharacterSet.whitespaces)
            if !wrong.isEmpty && !right.isEmpty {
                output = output.replacingOccurrences(of: wrong, with: right)
            }
        }
        return output
    }
}
