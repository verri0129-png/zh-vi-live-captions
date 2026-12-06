import Foundation

// MARK: - 翻譯器介面

/// MAIEngine 只依賴這個介面，所以「通用 LLM + system prompt」與
/// 「專用翻譯模型 + translation_options」兩條路可以並存、選單直接切換。
protocol MTTranslator: AnyObject {
    /// 給狀態列顯示用
    var displayName: String { get }

    var callCount: Int { get }
    var failCount: Int { get }
    var totalMillis: Double { get }
    var totalPromptTokens: Int { get }
    var totalCompletionTokens: Int { get }

    @discardableResult
    func translateStreaming(_ text: String, to target: String,
                            onDelta: @escaping (String) -> Void,
                            onDone: @escaping (String?) -> Void) -> Task<Void, Never>?

    func translate(_ text: String, to target: String, completion: @escaping (String?) -> Void)
}

/// 翻譯模型的服務商。決定 body 怎麼組。
enum MTProvider: String {
    case deepinfra
    case qwenMT
}

// MARK: - Qwen-MT（QwenCloud 專用翻譯模型）

/// Qwen-MT：翻譯專用模型，語言與詞庫走 `translation_options`。
final class QwenMTTranslator: MTTranslator {
    static let endpoint = "https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1/chat/completions"

    private let apiKey: String
    private let model: String
    private let label: String
    private let terms: [Glossary.Term]
    private let session = URLSession(configuration: .default)

    var displayName: String { label }

    /// 把每次呼叫的 token 用量寫一行到本機帳本（`~/Library/Logs/MeetingCaption-usage/qwen-mt.jsonl`）。
    /// 單價是寫程式當時的牌價，請自行核對。
    static func logUsage(model: String, promptTokens: Int, completionTokens: Int) {
        guard promptTokens > 0 || completionTokens > 0 else { return }
        let usd = Double(promptTokens) / 1_000_000 * 0.16
                + Double(completionTokens) / 1_000_000 * 0.49
        let df = ISO8601DateFormatter()
        df.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")
        let row: [String: Any] = [
            "ts": df.string(from: Date()),
            "model": model,
            "in": promptTokens,
            "out": completionTokens,
            "usd": (usd * 1_000_000).rounded() / 1_000_000,
            "src": "caption",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: row),
              let text = String(data: data, encoding: .utf8) else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MeetingCaption-usage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("qwen-mt.jsonl")
        let entry = text + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(entry.data(using: .utf8)!)
            try? h.close()
        } else {
            try? entry.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private(set) var callCount = 0
    private(set) var failCount = 0
    private(set) var totalMillis = 0.0
    private(set) var totalPromptTokens = 0
    private(set) var totalCompletionTokens = 0

    init(apiKey: String, model: String, label: String) {
        self.apiKey = apiKey
        self.model = model
        self.label = label
        terms = Glossary.loadTranslationTerms()
    }

    /// 組 `translation_options`：詞庫裡跟翻譯方向相符的條目整份附上。
    private func translationOptions(target: String) -> [String: Any] {
        let sourceIsChinese = target == "vi"
        let dicts = terms
            .filter { term in
                term.source.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) == sourceIsChinese
            }
            .map { ["source": $0.source, "target": $0.target] }
        return [
            "source_lang": target == "vi" ? "Chinese" : "Vietnamese",
            "target_lang": target == "vi" ? "Vietnamese" : "Traditional Chinese",
            "terms": dicts,
        ]
    }

    private func body(text: String, target: String, stream: Bool) -> Data? {
        var b: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": text]],
            "translation_options": translationOptions(target: target),
        ]
        if stream {
            b["stream"] = true
            b["stream_options"] = ["include_usage": true]
        }
        return try? JSONSerialization.data(withJSONObject: b)
    }

    private func request(text: String, target: String, stream: Bool, timeout: TimeInterval) -> URLRequest? {
        guard let payload = body(text: text, target: target, stream: stream) else { return nil }
        var req = URLRequest(url: URL(string: Self.endpoint)!)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payload
        return req
    }

    private func clean(_ s: String) -> String {
        var out = s.trimmingCharacters(in: .whitespacesAndNewlines)
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”「」"))
        return out
    }

    @discardableResult
    func translateStreaming(_ text: String, to target: String,
                            onDelta: @escaping (String) -> Void,
                            onDone: @escaping (String?) -> Void) -> Task<Void, Never>? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let req = request(text: trimmed, target: target, stream: true, timeout: 25) else {
            onDone(nil)
            return nil
        }
        callCount += 1
        let started = Date()
        let sess = session
        sonioxLog("mai: qwen-mt 串流請求開始 →\(target) \(trimmed.count) 字model=\(model)")
        let modelName = model
        return Task { [weak self] in
            var acc = ""
            var firstAt: Double?
            var pTok = 0
            var cTok = 0
            do {
                let (bytes, response) = try await sess.bytes(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    sonioxLog("mai: qwen-mt 串流 HTTP \(http.statusCode)")
                    self?.failCount += 1
                    onDone(nil)
                    return
                }
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    guard line.hasPrefix("data: "), line != "data: [DONE]" else { continue }
                    guard let payload = String(line.dropFirst(6)).data(using: .utf8),
                          let d = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
                    if let u = d["usage"] as? [String: Any] {
                        let p = u["prompt_tokens"] as? Int ?? 0
                        let c = u["completion_tokens"] as? Int ?? 0
                        if p > 0 || c > 0 {
                            pTok = p
                            cTok = c
                            self?.totalPromptTokens = p
                            self?.totalCompletionTokens = c
                        }
                    }
                    guard let choices = d["choices"] as? [[String: Any]],
                          let delta = choices.first?["delta"] as? [String: Any],
                          let piece = delta["content"] as? String, !piece.isEmpty else { continue }
                    acc += piece
                    if firstAt == nil {
                        firstAt = Date().timeIntervalSince(started) * 1000
                        sonioxLog(String(format: "mai: qwen-mt 串流首字 %.0fms", firstAt!))
                    }
                    onDelta(acc)
                }
            } catch {
                if !Task.isCancelled { sonioxLog("mai: qwen-mt 串流中斷 \(error.localizedDescription)") }
            }
            let ms = Date().timeIntervalSince(started) * 1000
            self?.totalMillis += ms
            if pTok > 0 || cTok > 0 {
                QwenMTTranslator.logUsage(model: modelName, promptTokens: pTok, completionTokens: cTok)
            }
            if Task.isCancelled { return }
            let out = self?.clean(acc) ?? ""
            if out.isEmpty { self?.failCount += 1; onDone(nil); return }
            sonioxLog(String(format: "mai: qwen-mt 串流翻譯 %d 字→%d 字 %.0fms", trimmed.count, out.count, ms))
            onDone(out)
        }
    }

    func translate(_ text: String, to target: String, completion: @escaping (String?) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let req = request(text: trimmed, target: target, stream: false, timeout: 20) else {
            completion(nil)
            return
        }
        let started = Date()
        callCount += 1
        session.dataTask(with: req) { [weak self] data, _, err in
            guard let self else { return }
            let ms = Date().timeIntervalSince(started) * 1000
            self.totalMillis += ms
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let msg = choices.first?["message"] as? [String: Any],
                  let raw = msg["content"] as? String else {
                self.failCount += 1
                let snippet = data.flatMap { String(data: $0, encoding: .utf8) }?.prefix(200)
                    ?? "\(err?.localizedDescription ?? "?")"
                sonioxLog("mai: qwen-mt 翻譯失敗 \(snippet)")
                completion(nil)
                return
            }
            if let usage = json["usage"] as? [String: Any] {
                let p = usage["prompt_tokens"] as? Int ?? 0
                let c = usage["completion_tokens"] as? Int ?? 0
                self.totalPromptTokens += p
                self.totalCompletionTokens += c
                QwenMTTranslator.logUsage(model: self.model, promptTokens: p, completionTokens: c)
            }
            let out = self.clean(raw)
            if out.isEmpty { self.failCount += 1; completion(nil); return }
            sonioxLog(String(format: "mai: qwen-mt 翻譯 %d 字→%d 字 %.0fms", trimmed.count, out.count, ms))
            completion(out)
        }.resume()
    }
}
