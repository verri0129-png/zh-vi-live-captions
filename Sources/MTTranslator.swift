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

/// 翻譯模型的服務商。決定 body 怎麼組（見 QwenMTTranslator 的說明）。
enum MTProvider: String {
    case deepinfra
    case qwenMT
}

// MARK: - Qwen-MT（QwenCloud 專用翻譯模型）

/// Qwen-MT Flash：翻譯專用模型，實測整句 470ms（V4-Flash 的 1/4.4）、術語命中 92%。
///
/// 打法跟通用 LLM 完全不同，接線時三個地方會踩：
/// 1. **不吃 system prompt**：只有單一 user message。語言與術語一律走 `translation_options`
///    （`source_lang` / `target_lang` / `terms`），所以 glossary 的規則文字（em ơi 那些）注入不了。
/// 2. **terms 方向要跟翻譯方向一致**：越→中若照中→越的順序送，模型會把中文換成越南文，
///    整段變回越南文（實測過）。
/// 3. **非串流不能帶 `stream_options`**：會回 400。
final class QwenMTTranslator: MTTranslator {
    struct Term { let source: String; let target: String }

    static let endpoint = "https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1/chat/completions"

    private let apiKey: String
    private let model: String
    private let label: String
    private let terms: [Term]
    private let keepAsIs: [String]
    private let session = URLSession(configuration: .default)

    var displayName: String { label }

    /// 把每次呼叫的 token 用量寫一行到本機帳本（`~/Library/Logs/MeetingCaption-usage/qwen-mt.jsonl`）。
    ///
    /// 為什麼要自己記：QwenCloud 沒有可讀的用量 API（`/compatible-mode/v1/usage` 等五個路徑全 404），
    /// 官方只有 CLI 的 `usage payg`，而且要管理登入。回應 body 本身就帶 usage，所以在這裡記最省。
    /// 單價用 QwenCloud 新加坡區牌價：input $0.16/M、output $0.49/M。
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
        let ctx = Glossary.loadSonioxContext() ?? [:]
        let raw = (ctx["translation_terms"] as? [[String: Any]]) ?? []
        var list: [Term] = raw.compactMap { d in
            guard let s = d["source"] as? String, let t = d["target"] as? String,
                  !s.isEmpty, !t.isEmpty else { return nil }
            return Term(source: s, target: t)
        }
        // 只屬於「本機 1.7B ＋ Qwen-MT Flash」的術語（mt_terms.json）疊在上面，
        // 不動 Soniox 的 soniox_context.json——Soniox 那邊維持不灌詞庫。
        for (k, v) in Glossary.loadMTTerms() where !list.contains(where: { $0.source == k }) {
            list.append(Term(source: k, target: v))
        }
        list.sort { $0.source.count > $1.source.count }
        terms = list
        keepAsIs = ((ctx["terms"] as? [String]) ?? []).sorted { $0.count > $1.count }
    }

    /// 只挑這句真的出現的術語；兩邊都比對（越→中時命中的是越南文那側）
    ///
    /// 詞庫存的是繁體，ASR 輸出是簡體——只比原字串會整批對不到（實測「示範產品」
    /// 明明在句子裡，術語卻沒送出去，模型自由翻譯）。
    /// 所以先用 S2T 轉成繁體再比一次。
    private func relevantTerms(_ text: String) -> [Term] {
        let hay = [text, S2T.shared.convert(text)].map { $0.lowercased() }
        var out: [Term] = []
        for t in terms {
            if out.count >= 45 { break }
            let src = t.source.lowercased(), tgt = t.target.lowercased()
            if hay.contains(where: { $0.contains(src) || $0.contains(tgt) }) {
                out.append(t)
            }
        }
        return out
    }

    private func relevantKeepAsIs(_ text: String) -> [String] {
        let hay = [text, S2T.shared.convert(text)].map { $0.lowercased() }
        var out: [String] = []
        for t in keepAsIs {
            if out.count >= 5 { break }
            // 含中文字的詞不能當「照原文保留」送給 Qwen-MT：中文→越南文時會被原樣留在越南文譯文裡
            // （實測「小明今天請假」→「Hôm nay,小明 xin nghỉ phép」）。越南文→中文時句子本來就沒有中文字。
            if t.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) { continue }
            let k = t.lowercased()
            if hay.contains(where: { $0.contains(k) }) { out.append(t) }
        }
        return out
    }

    /// 組 `translation_options`：方向決定 terms 的 source/target 哪邊放中文。
    /// 專有名詞用「source == target」的 identity 條目送進去，這是它唯一能表達「照原文保留」的辦法。
    private func translationOptions(text: String, target: String) -> [String: Any] {
        let rel = relevantTerms(text)
        var dicts: [[String: String]] = []
        if target == "vi" {
            dicts = rel.map { ["source": $0.source, "target": $0.target] }
        } else {
            dicts = rel.map { ["source": $0.target, "target": $0.source] }
        }
        for k in relevantKeepAsIs(text) where dicts.count < 50 {
            dicts.append(["source": k, "target": k])
        }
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
            "translation_options": translationOptions(text: text, target: target),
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
        let relN = relevantTerms(trimmed).count
        sonioxLog("mai: qwen-mt 串流請求開始 →\(target) \(trimmed.count) 字（術語 \(relN) 條）model=\(model)")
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
                        // 串流的 usage 是最後一包才給的累計值，所以是「覆蓋」不是「累加」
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
