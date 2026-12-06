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

    /// 翻譯提示詞：讀使用者自己的 translate_prompt.txt；`{target}` 會換成目標語言。
    static var translatePromptURL: URL { directory.appendingPathComponent("translate_prompt.txt") }
    static let defaultTranslatePrompt = "把這句翻成{target}，只輸出譯文。"

    static func loadTranslatePrompt() -> String {
        let text = (try? String(contentsOf: translatePromptURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? defaultTranslatePrompt : text
    }

    struct Term { let source: String; let target: String }

    /// 翻譯用詞庫：soniox_context.json 的 `translation_terms` 加上 mt_terms.json。
    static func loadTranslationTerms() -> [Term] {
        let raw = (loadSonioxContext()?["translation_terms"] as? [[String: Any]]) ?? []
        var out: [Term] = raw.compactMap { d in
            guard let s = d["source"] as? String, let t = d["target"] as? String,
                  !s.isEmpty, !t.isEmpty else { return nil }
            return Term(source: s, target: t)
        }
        for (k, v) in loadMTTerms() where !out.contains(where: { $0.source == k }) {
            out.append(Term(source: k, target: v))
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

    /// 只給翻譯模型用的詞庫（不會送給 Soniox）。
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
