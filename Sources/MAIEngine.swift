import Foundation
import AVFoundation

// MARK: - 音訊來源（麥克風 / 檔案，讓引擎可以離屏驗證）

/// 提供 24k mono Int16 PCM 的來源。App 用麥克風，探針用檔案（同一條管線）。
protocol PCM16Source: AnyObject {
    func start(_ onChunk: @escaping (Data) -> Void) throws
    func stop()
}

/// 麥克風：AVAudioEngine → 24k mono Int16
final class MicPCM16Source: PCM16Source {
    private let audio = AVAudioEngine()
    private var converter: AVAudioConverter?
    /// 轉成 24k Int16；聲道數跟輸入一樣，最後再自己挑「有訊號的那一聲道」混成單聲道。
    /// 為什麼不讓 AVAudioConverter 直接轉 mono：它會取第一聲道，而 某些錄音介面的麥克風可能
    /// 插在 input 2（右聲道），左聲道是數位靜音 → 整個 App 收到 -91dB 的空白（2026-11-04）。
    private var target: AVAudioFormat?
    private(set) var sentBytes = 0
    private(set) var sentFrames = 0

    func start(_ onChunk: @escaping (Data) -> Void) throws {
        let input = audio.inputNode
        let fmt = input.inputFormat(forBus: 0)
        sonioxLog("mai: audio input \(fmt.channelCount)ch \(Int(fmt.sampleRate))Hz")
        let ch = min(2, max(1, fmt.channelCount))
        guard fmt.channelCount > 0, fmt.sampleRate > 0,
              let tgt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                      channels: AVAudioChannelCount(ch),
                                      interleaved: true),
              let conv = AVAudioConverter(from: fmt, to: tgt) else {
            throw NSError(domain: "MicPCM16Source", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "麥克風格式無法轉換"])
        }
        converter = conv
        target = tgt
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buffer, _ in
            guard let self, let pcm = self.toPCM16(buffer) else { return }
            self.sentBytes += pcm.count
            self.sentFrames += pcm.count / 2
            onChunk(pcm)
        }
        audio.prepare()
        try audio.start()
    }

    func stop() {
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
    }

    private func toPCM16(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let converter, let target else { return nil }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var err: NSError?
        var supplied = false
        let status = converter.convert(to: out, error: &err) { _, s in
            if supplied { s.pointee = .noDataNow; return nil }
            supplied = true
            s.pointee = .haveData
            return buffer
        }
        if status == .error { return nil }
        let frames = Int(out.frameLength)
        guard frames > 0, let p = out.int16ChannelData?[0] else { return nil }
        let ch = Int(out.format.channelCount)
        guard ch > 1 else { return Data(bytes: p, count: frames * MemoryLayout<Int16>.size) }
        // 交錯排列：p[i*ch + c]。挑能量最大的那一聲道，避免拿到空的左聲道。
        var energy = [Double](repeating: 0, count: ch)
        for c in 0..<ch {
            var sum = 0.0
            var i = c
            while i < frames * ch { let v = Double(p[i]); sum += v * v; i += ch }
            energy[c] = sum
        }
        let best = energy.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        var mono = [Int16](repeating: 0, count: frames)
        var i = best
        var k = 0
        while i < frames * ch { mono[k] = p[i]; k += 1; i += ch }
        return Data(bytes: mono, count: frames * MemoryLayout<Int16>.size)
    }
}

/// 檔案：把 raw PCM16 24k mono 依真實時間速率餵出來（離屏驗證用）
final class FilePCM16Source: PCM16Source {
    private let data: Data
    private let chunkMs: Int
    private var timer: DispatchSourceTimer?
    private var offset = 0
    private(set) var sentBytes = 0
    private(set) var sentFrames = 0

    init(path: String, chunkMs: Int = 100) throws {
        data = try Data(contentsOf: URL(fileURLWithPath: path))
        self.chunkMs = chunkMs
    }

    func start(_ onChunk: @escaping (Data) -> Void) throws {
        let chunk = 24000 * 2 * chunkMs / 1000
        let q = DispatchQueue(label: "mai.file.source")
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: .milliseconds(chunkMs))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.offset < self.data.count else { t.cancel(); self.timer = nil; return }
            let end = min(self.offset + chunk, self.data.count)
            let piece = self.data.subdata(in: self.offset..<end)
            self.offset = end
            self.sentBytes += piece.count
            self.sentFrames += piece.count / 2
            onChunk(piece)
        }
        timer = t
        t.resume()
    }

    func stop() { timer?.cancel(); timer = nil }
}

// MARK: - DeepInfra 翻譯

/// 用 DeepInfra 上的 DeepSeek 把一句話翻成另一邊的語言。
/// 只把「這句真的出現的術語」放進 prompt（整份詞庫塞進去會慢 2.4 倍、貴 20 倍且更不準）。
final class DeepInfraTranslator: MTTranslator {
    struct Term { let source: String; let target: String }

    private let apiKey: String
    private let model: String
    /// Qwen3 這類預設會思考的模型：request 要帶 chat_template_kwargs.enable_thinking=false，
    /// 否則一次翻譯會跑 10 秒以上（實測 12s vs 2.4s），字幕直接廢掉。
    private let noThinking: Bool
    private let terms: [Term]
    /// 專有名詞（glossary 的 `terms`）：這些要照原文保留，不要翻
    private let keepAsIs: [String]
    private let session = URLSession(configuration: .default)

    /// 給狀態列顯示用（去掉 provider 前綴）
    var displayName: String { model.components(separatedBy: "/").last ?? model }

    private(set) var callCount = 0
    private(set) var failCount = 0
    private(set) var totalMillis = 0.0
    private(set) var totalPromptTokens = 0
    private(set) var totalCompletionTokens = 0

    init(apiKey: String, model: String, noThinking: Bool = false) {
        self.apiKey = apiKey
        self.model = model
        self.noThinking = noThinking
        // 術語只留「有兩邊對照」的條目，長條目優先（避免短詞先命中）
        let ctx = Glossary.loadSonioxContext() ?? [:]
        let raw = (ctx["translation_terms"] as? [[String: Any]]) ?? []
        var list: [Term] = raw.compactMap { d in
            guard let s = d["source"] as? String, let t = d["target"] as? String,
                  !s.isEmpty, !t.isEmpty else { return nil }
            return Term(source: s, target: t)
        }
        list.sort { $0.source.count > $1.source.count }
        terms = list
        keepAsIs = ((ctx["terms"] as? [String]) ?? []).sorted { $0.count > $1.count }
    }

    /// 只挑這句真的含有的術語（上限 40 條）。
    /// **兩邊都要比對**：講中文時命中 source、對方講越南文時命中 target，
    /// 只比對中文側的話「越南文→中文」那個方向永遠一條都對不到。
    private func relevantTerms(_ text: String) -> [Term] {
        let lower = text.lowercased()
        var out: [Term] = []
        for t in terms {
            if out.count >= 40 { break }
            if lower.contains(t.source.lowercased()) || lower.contains(t.target.lowercased()) {
                out.append(t)
            }
        }
        return out
    }

    /// 這句出現的專有名詞（上限 20 條）：照原文保留，不要翻
    private func relevantKeepAsIs(_ text: String) -> [String] {
        let lower = text.lowercased()
        var out: [String] = []
        for t in keepAsIs {
            if out.count >= 20 { break }
            if lower.contains(t.lowercased()) { out.append(t) }
        }
        return out
    }

    private func systemPrompt(text: String, target: String, terms: [Term], keep: [String]) -> String {
        let table = terms.map { "\($0.source)=>\($0.target)" }.joined(separator: "、")
        var glossary = table.isEmpty ? "" : "\n術語必須原樣照抄下表（原文=>譯文），不得改寫或另選同義詞：\(table)"
        if !keep.isEmpty { glossary += "\n以下專有名詞照原文保留、不要翻譯：\(keep.joined(separator: "、"))" }
        // 越→中：只在這句真的踩到 em/anh/chị/đơn 時才帶規則（每條約 30 tokens）
        let rules = target == "vi" ? [] : Glossary.relevantViToZhRules(text)
        let ruleBlock = rules.isEmpty ? "" : "\n翻譯規則（必須遵守）：" + rules.map { "\n- " + $0 }.joined()
        if target == "vi" {
            return """
            你是工作會議的資深中越口譯。把使用者說的句子翻成越南文，只輸出譯文，不要解釋、不要加引號。
            譯文裡不可以出現任何中文字；人名、公司名、產品代號保留原文。\(glossary)
            """
        }
        return """
        你是工作會議的資深中越口譯。把使用者說的越南文句子翻成繁體中文，只輸出譯文，不要解釋、不要加引號。
        只使用繁體字，不要簡體字；人名、公司名、產品代號保留原文。\(glossary)\(ruleBlock)
        """
    }

    /// 串流翻譯：每收到一段 delta 就回呼「目前為止的整段譯文」，回傳可取消的工作。
    /// 一次性版本留給「講話中的暫定句」（暫定句每次重打，整段替換才不會一直清掉重長）。
    @discardableResult
    func translateStreaming(_ text: String, to target: String,
                            onDelta: @escaping (String) -> Void,
                            onDone: @escaping (String?) -> Void) -> Task<Void, Never>? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { onDone(nil); return nil }
        var req = URLRequest(url: URL(string: "https://api.deepinfra.com/v1/openai/chat/completions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "max_tokens": max(96, trimmed.count * 6),
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": [
                ["role": "system", "content": systemPrompt(text: trimmed, target: target, terms: relevantTerms(trimmed), keep: relevantKeepAsIs(trimmed))],
                ["role": "user", "content": trimmed],
            ],
        ]
        if noThinking { body["chat_template_kwargs"] = ["enable_thinking": false] }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        callCount += 1
        let started = Date()
        let sess = session
        let relN = relevantTerms(trimmed).count, keepN = relevantKeepAsIs(trimmed).count
        sonioxLog("mai: 串流請求開始 →\(target) \(trimmed.count) 字（術語 \(relN) 條、專有名詞 \(keepN) 個）model=\(model)")
        return Task { [weak self] in
            var acc = ""
            var firstAt: Double?
            do {
                let (bytes, response) = try await sess.bytes(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    sonioxLog("mai: 串流翻譯 HTTP \(http.statusCode)")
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
                        self?.totalPromptTokens += u["prompt_tokens"] as? Int ?? 0
                        self?.totalCompletionTokens += u["completion_tokens"] as? Int ?? 0
                    }
                    guard let choices = d["choices"] as? [[String: Any]],
                          let delta = choices.first?["delta"] as? [String: Any],
                          let piece = delta["content"] as? String, !piece.isEmpty else { continue }
                    acc += piece
                    if firstAt == nil {
                        firstAt = Date().timeIntervalSince(started) * 1000
                        sonioxLog(String(format: "mai: 串流首字 %.0fms", firstAt!))
                    }
                    onDelta(acc)
                }
            } catch {
                if !Task.isCancelled { sonioxLog("mai: 串流翻譯中斷 \(error.localizedDescription)") }
            }
            let ms = Date().timeIntervalSince(started) * 1000
            self?.totalMillis += ms
            if Task.isCancelled { return }
            var out = acc.trimmingCharacters(in: .whitespacesAndNewlines)
            out = out.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”「」"))
            if out.isEmpty { self?.failCount += 1; onDone(nil); return }
            sonioxLog(String(format: "mai: 串流翻譯 %d 字→%d 字 %.0fms", trimmed.count, out.count, ms))
            onDone(out)
        }
    }

    /// 非同步翻譯一句；callback 一律在背景佇列
    func translate(_ text: String, to target: String, completion: @escaping (String?) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion(nil); return }
        var req = URLRequest(url: URL(string: "https://api.deepinfra.com/v1/openai/chat/completions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "max_tokens": max(96, trimmed.count * 6),
            "messages": [
                ["role": "system", "content": systemPrompt(text: trimmed, target: target, terms: relevantTerms(trimmed), keep: relevantKeepAsIs(trimmed))],
                ["role": "user", "content": trimmed],
            ],
        ]
        if noThinking { body["chat_template_kwargs"] = ["enable_thinking": false] }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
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
                  var out = msg["content"] as? String else {
                self.failCount += 1
                let snippet = data.flatMap { String(data: $0, encoding: .utf8) }?.prefix(200) ?? "\(err?.localizedDescription ?? "?")"
                sonioxLog("mai: 翻譯失敗 \(snippet)")
                completion(nil)
                return
            }
            if let usage = json["usage"] as? [String: Any] {
                self.totalPromptTokens += usage["prompt_tokens"] as? Int ?? 0
                self.totalCompletionTokens += usage["completion_tokens"] as? Int ?? 0
            }
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
            out = out.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”「」"))
            if out.isEmpty { self.failCount += 1; completion(nil); return }
            sonioxLog(String(format: "mai: 翻譯 %d 字→%d 字 %.0fms", trimmed.count, out.count, ms))
            completion(out)
        }.resume()
    }
}

// MARK: - MAI-Transcribe-2-Streaming 引擎

/// MAI 只做語音辨識（原文），翻譯交給 DeepInfra 的 DeepSeek；兩邊各自比較便宜。
/// 對外介面與 SonioxEngine 相同：`onPartial(中文欄, 越南文欄)`，顏色由 tone 決定。
final class MAIEngine: CaptionEngine {
    var onPartial: ((StyledText, StyledText) -> Void)?
    var onStatus: ((String) -> Void)?
    /// MAI 這條路還沒接閒置自動停止（只宣告以符合 protocol）；Soniox 才是目前預設引擎。
    var onIdle: (() -> Void)?

    private let endpoint: String
    /// realtime 路徑與查詢字串：MAI 是 /mai/v1/realtime，Azure OpenAI 是
    /// /openai/v1/realtime?deployment=…&intent=transcription（兩邊協定相同，只有路徑不同）
    private let realtimePath: String
    private let realtimeQuery: String
    /// 稽核與狀態列要顯示「這條是 MAI 還是 GPT」
    private let asrLabel: String
    private let apiKey: String
    private let deployment: String
    private let translator: MTTranslator
    private let source: PCM16Source

    private var task: URLSessionWebSocketTask?
    /// 所有字幕狀態的變更都排到這一條序列佇列（ws 回呼＋串流翻譯兩邊都要進來）
    private let stateQueue = DispatchQueue(label: "mai.engine.state")
    private var streamTask: Task<Void, Never>?
    private var pendingStreamRender: DispatchWorkItem?
    private var lastStreamRender = Date.distantPast
    private var running = false
    private var ready = false
    private var audioStarted = false
    private var pendingAudio: [Data] = []
    private let session = URLSession(configuration: .default)

    // 字幕狀態
    private struct Segment { var text: String; var lang: String; var translation: String? }
    private var segments: [Segment] = []
    private var currentText = ""          // 已 delta 定稿、但還沒 commit 的這一段
    private var partialText = ""          // 這一段目前的暫定尾巴（intermediate，是取代不是附加）
    private var translatedChars = 0       // 已翻好的字數（統計用）

    private var msgCount = 0
    private var sentBytes = 0
    private var sentFrames = 0
    private var errorCount = 0
    private var commitCount = 0

    // 斷句：能量 + 靜音
    private var speechMs = 0
    private var silenceMs = 0
    private var inSpeech = false
    private let silenceCommitMs = 600
    private let minSpeechMs = 300
    private let maxSegmentMs = 10000

    // 暫定譯文的去抖
    private var partialTranslation: String?
    private var partialTimer: DispatchWorkItem?
    private var partialGen = 0
    private var lastPartialTranslateAt = Date.distantPast

    private var sessionStart: Date?
    private var lastTextAt: Date?

    // 給 main.swift / state.jsonl 的統計（與 SonioxEngine 同名，介面才接得起來）
    private(set) var mistranslatedTransTokens = 0
    private(set) var lastUttZhChars = 0
    private(set) var lastUttViChars = 0
    private(set) var sentenceCount = 0

    init(endpoint: String, apiKey: String, deployment: String,
         translator: MTTranslator, source: PCM16Source = MicPCM16Source(),
         realtimePath: String = "/mai/v1/realtime",
         realtimeQuery: String = "intent=transcription",
         asrLabel: String = "mai") {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.deployment = deployment
        self.translator = translator
        self.source = source
        self.realtimePath = realtimePath
        self.realtimeQuery = realtimeQuery
        self.asrLabel = asrLabel
    }

    // MARK: 連線

    private var realtimeURL: URL? {
        guard var comps = URLComponents(string: endpoint) else { return nil }
        comps.scheme = "wss"
        comps.path = realtimePath
        comps.query = realtimeQuery
        return comps.url
    }

    func start() async throws {
        guard !running else { return }
        segments = []; currentText = ""; partialText = ""; partialTranslation = nil
        msgCount = 0; sentBytes = 0; sentFrames = 0; errorCount = 0; commitCount = 0
        speechMs = 0; silenceMs = 0; inSpeech = false
        translatedChars = 0; mistranslatedTransTokens = 0
        lastUttZhChars = 0; lastUttViChars = 0; sentenceCount = 0
        pendingAudio.removeAll()
        ready = false
        audioStarted = false

        let granted: Bool = await withCheckedContinuation { c in
            AVCaptureDevice.requestAccess(for: .audio) { c.resume(returning: $0) }
        }
        guard granted else {
            onStatus?("麥克風權限未授權")
            throw NSError(domain: "MAIEngine", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "麥克風權限未授權"])
        }

        S2T.shared.loadIfNeeded()
        guard realtimeURL != nil else { throw NSError(domain: "MAIEngine", code: 3) }
        running = true
        sessionStart = Date()
        openSocket()
        onStatus?("MAI 連線中…")
    }

    /// 開一條新連線（第一次與斷線重連都走這裡；音訊在 ready 之前會先排隊）
    private func openSocket() {
        guard running, let url = realtimeURL else { return }
        ready = false
        var req = URLRequest(url: url)
        req.setValue(apiKey, forHTTPHeaderField: "api-key")
        let ws = session.webSocketTask(with: req)
        task = ws
        ws.resume()
        sonioxLog("mai: ws resume -> \(url.absoluteString) deployment=\(deployment)")
        receiveLoop(ws)
    }

    /// session.created 之後才送設定（client 先送會 400）
    private func configure() {
        // 有 prompt 就帶著（實驗用：MAI 串流到底吃不吃術語提示）
        var trans: [String: Any] = ["model": deployment]
        if let p = ProcessInfo.processInfo.environment["MAI_PROMPT"], !p.isEmpty { trans["prompt"] = p }
        let payload: [String: Any] = [
            "type": "session.update",
            "event_id": "configure-1",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24000],
                        // 注意：language 傳 null 會被回 invalid_type，要嘛省略、要嘛給語言碼
                        "transcription": trans,
                    ]
                ],
            ],
        ]
        send(payload)
    }

    private func send(_ obj: [String: Any]) {
        guard let ws = task, let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(text)) { [weak self] err in
            guard let err, let self, self.running else { return }
            sonioxLog("mai: send error \(err.localizedDescription)")
        }
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                self.stateQueue.async {
                    switch msg {
                    case .string(let text): self.handle(text)
                    case .data(let d): if let t = String(data: d, encoding: .utf8) { self.handle(t) }
                    @unknown default: break
                    }
                    if self.running { self.receiveLoop(ws) }
                }
            case .failure(let err):
                guard self.running else { return }
                self.errorCount += 1
                sonioxLog("mai: ws receive failure \(err.localizedDescription)（1.5 秒後重連）")
                self.onStatus?("MAI 斷線，重連中…")
                self.task = nil
                self.ready = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard self.running, self.task == nil else { return }
                    self.openSocket()
                }
            }
        }
    }

    // MARK: 音訊

    private func startAudio() {
        ready = true
        for chunk in pendingAudio { appendAudio(chunk) }
        pendingAudio.removeAll()
        guard !audioStarted else { return }   // 重連後麥克風本來就還開著
        audioStarted = true
        do {
            try source.start { [weak self] chunk in self?.appendAudio(chunk) }
            sonioxLog("mai: 開始送音訊（session 已就緒）")
            onStatus?("\(asrLabel == "gpt" ? "GPT" : "MAI") 辨識中（翻譯：\(translator.displayName)）")
        } catch {
            sonioxLog("mai: 麥克風啟動失敗 \(error)")
            onStatus?("麥克風啟動失敗")
        }
    }

    private func appendAudio(_ raw: Data) {
        guard running else { return }
        let pcm = MicControl.shared.process(raw)
        sentBytes += pcm.count
        sentFrames += pcm.count / 2
        if ready {
            send(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
        } else {
            pendingAudio.append(pcm)   // 連線還沒 ready 的音訊先排著，不要丟
        }
        detectBoundary(pcm)
    }

    /// 能量型 VAD：講完 0.6 秒就 commit（伺服器端 turn_detection 已被 session.update 關掉）
    private func detectBoundary(_ pcm: Data) {
        let ms = pcm.count / 2 / 24   // 24000 samples/s → 每 ms 24 個 sample（Int16）
        var sum = 0.0
        pcm.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in stride(from: 0, to: p.count, by: 2) {
                let v = Double(p[i]) / 32768.0
                sum += v * v
            }
        }
        let rms = sqrt(sum / Double(max(1, pcm.count / 4)))
        let voiced = rms > 0.012
        if voiced {
            inSpeech = true
            speechMs += ms
            silenceMs = 0
        } else if inSpeech {
            silenceMs += ms
        }
        if inSpeech && ((silenceMs >= silenceCommitMs && speechMs >= minSpeechMs) || speechMs >= maxSegmentMs) {
            commit()
        }
    }

    private func commit() {
        guard ready else { return }
        send(["type": "input_audio_buffer.commit"])
        commitCount += 1
        inSpeech = false
        speechMs = 0
        silenceMs = 0
    }

    // MARK: 事件

    private func handle(_ text: String) {
        guard running else { return }
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }
        msgCount += 1
        switch type {
        case "session.created":
            configure()
        case "session.updated":
            startAudio()
        case "conversation.item.input_audio_transcription.delta":
            if let d = json["delta"] as? String, !d.isEmpty {
                currentText += d
                partialText = ""
                lastTextAt = Date()
                render()
                schedulePartialTranslation()
            }
        case "conversation.item.input_audio_transcription.intermediate":
            partialText = (json["intermediate"] as? String) ?? ""
            lastTextAt = Date()
            render()
            schedulePartialTranslation()
        case "conversation.item.input_audio_transcription.completed":
            let final = ((json["transcript"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            finishSegment(final.isEmpty ? (currentText + partialText) : final)
        case "input_audio_buffer.committed":
            break
        case "error":
            errorCount += 1
            let detail = String(describing: json["error"] ?? json).prefix(300)
            sonioxLog("mai: API ERROR \(detail)")
            onStatus?("MAI error：\(detail)")
        default:
            if msgCount <= 5 { sonioxLog("mai: 未處理事件 \(type)") }
        }
    }

    /// 一段話定稿：寫進 segments，立刻送去翻譯
    private func finishSegment(_ text: String) {
        currentText = ""
        partialText = ""
        partialTranslation = nil
        partialGen += 1              // 讓還在路上的暫定譯文失效，不要蓋到下一段
        partialTimer?.cancel(); partialTimer = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { render(); return }
        let lang = scriptOf(trimmed)
        guard lang == "zh" || lang == "vi" else {
            sonioxLog("mai: 無法判定語言，丟棄一段：\(trimmed.prefix(40))")
            render(); return
        }
        let idx = segments.count
        segments.append(Segment(text: trimmed, lang: lang, translation: nil))
        sentenceCount += 1
        if lang == "zh" { lastUttZhChars = trimmed.count } else { lastUttViChars = trimmed.count }
        render()
        translatedChars += trimmed.count
        // 先套顯示層的字串修正（錯字），再送去翻譯——免得中文錯字跟著被翻進越南文
        let sourceText = lang == "zh" ? Glossary.correct(trimmed) : Glossary.correctVietnamese(trimmed)
        // 定稿句走串流：第一個字約 1 秒就出現，之後邊收邊長（同一段字往右長，不會重排）
        // 不要因為下一句定稿就把上一句的串流砍掉——短句連發時會留下翻譯到一半的越南文
        let startedAudit = Date()
        streamTask = translator.translateStreaming(
            sourceText, to: lang == "zh" ? "vi" : "zh",
            onDelta: { [weak self] acc in
                guard let self, self.running else { return }
                self.stateQueue.async {
                    guard idx < self.segments.count else { return }
                    self.segments[idx].translation = acc
                    self.throttledRender()
                }
            },
            onDone: { [weak self] final in
                guard let self, self.running else { return }
                self.appendAudit([
                    "ts": Int(Date().timeIntervalSince1970 * 1000),
                    "app": "caption",
                    "asr": self.asrLabel,
                    "llm": self.translator.displayName,
                    "dir": lang == "zh" ? "zh2vi" : "vi2zh",
                    "src": sourceText,
                    "hyp": final ?? "",
                    "ms": Int(Date().timeIntervalSince(startedAudit) * 1000),
                    "ok": final != nil,
                ])
                self.stateQueue.async {
                    guard idx < self.segments.count else { return }
                    if let final { self.segments[idx].translation = final }
                    self.lastStreamRender = Date()
                    self.render()
                }
            })
    }

    /// 講話中就先給暫定譯文（去抖 0.5 秒、最快 1.2 秒一次），讓另一欄不用等到斷句
    private func schedulePartialTranslation() {
        partialTimer?.cancel()
        let now = Date()
        let wait = max(0.5, 1.2 - now.timeIntervalSince(lastPartialTranslateAt))
        let gen = partialGen
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, gen == self.partialGen else { return }
            let live = (self.currentText + self.partialText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard live.count >= 2 else { return }
            let lang = self.scriptOf(live)
            guard lang == "zh" || lang == "vi" else { return }
            self.lastPartialTranslateAt = Date()
            let src = lang == "zh" ? Glossary.correct(live) : Glossary.correctVietnamese(live)
            self.translator.translate(src, to: lang == "zh" ? "vi" : "zh") { [weak self] out in
                guard let self, self.running, gen == self.partialGen, let out else { return }
                self.stateQueue.async {
                    guard gen == self.partialGen else { return }
                    self.partialTranslation = out
                    self.render()
                }
            }
        }
        partialTimer = work
        DispatchQueue.global().asyncAfter(deadline: .now() + wait, execute: work)
    }

    // MARK: 組字

    /// 串流翻譯時每個 delta 都重畫會太吃 CPU（整場文字要重跑 corrections＋簡繁），節流到 12fps
    private func throttledRender() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastStreamRender)
        if elapsed >= 0.08 { lastStreamRender = now; render(); return }
        guard pendingStreamRender == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingStreamRender = nil
            self.lastStreamRender = Date()
            self.render()
        }
        pendingStreamRender = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (0.08 - elapsed), execute: work)
    }

    private func scriptOf(_ s: String) -> String {
        var han = false, latin = false
        for u in s.unicodeScalars {
            let v = u.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) { han = true }
            if (0x0041...0x024F).contains(v) { latin = true }
        }
        if han { return "zh" }
        if latin { return "vi" }
        return ""
    }

    private func looksVietnamese(_ s: String) -> Bool {
        let special = "ăâđêôơưĂÂĐÊÔƠƯ"
        for u in s.unicodeScalars {
            if (0x1EA0...0x1EF9).contains(u.value) { return true }
            if special.unicodeScalars.contains(u) { return true }
        }
        return false
    }

    private func containsHan(_ s: String) -> Bool {
        s.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) || (0xF900...0xFAFF).contains($0.value)
        }
    }

    private static func zhText(_ s: String) -> String {
        S2T.shared.convert(Glossary.correct(s))
    }

    private static func viText(_ s: String) -> String {
        Glossary.correctVietnamese(s)
    }

    private func render() {
        let live = (currentText + partialText).trimmingCharacters(in: .whitespacesAndNewlines)
        var zh = StyledText()
        var vi = StyledText()

        /// 越南文是靠空白分詞，兩段之間一定要補一個空格（中文字直接相接即可）
        func put(_ text: String, lang: String, translation: String?) {
            guard !text.isEmpty else { return }
            if lang == "zh" {
                zh.append(MAIEngine.zhText(text), isTranslation: false)
                if let t = translation, !t.isEmpty {
                    let piece = MAIEngine.viText(t)
                    vi.append(vi.text.isEmpty ? piece : " " + piece, isTranslation: true)
                }
            } else {
                let original = MAIEngine.viText(text)
                vi.append(vi.text.isEmpty ? original : " " + original, isTranslation: false)
                if let t = translation, !t.isEmpty {
                    zh.append(MAIEngine.zhText(t), isTranslation: true)
                }
            }
        }

        for seg in segments {
            // 譯文語言異常防護：越南文欄不該出現純中文、中文欄不該出現純越南文
            var trans = seg.translation
            if let t = trans, seg.lang == "zh", !looksVietnamese(t), containsHan(t) {
                mistranslatedTransTokens += 1; trans = nil
            }
            if let t = trans, seg.lang == "vi", !containsHan(t) {
                mistranslatedTransTokens += 1; trans = nil
            }
            put(seg.text, lang: seg.lang, translation: trans)
        }
        if !live.isEmpty {
            let lang = scriptOf(live)
            put(live, lang: lang, translation: partialTranslation)
        }
        DispatchQueue.main.async { self.onPartial?(zh, vi) }
    }

    // MARK: 停止 / 統計

    func stop() {
        guard running else { return }
        running = false
        partialTimer?.cancel(); partialTimer = nil
        partialGen += 1
        // 收尾：把還沒 commit 的這一段送出去，並留一點時間拿最終稿
        if ready { send(["type": "input_audio_buffer.commit"]) }
        streamTask?.cancel()
        streamTask = nil
        pendingStreamRender?.cancel()
        pendingStreamRender = nil
        source.stop()
        audioStarted = false
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        let s = Double(sentFrames) / 24000.0
        let avg = translator.callCount > 0 ? translator.totalMillis / Double(translator.callCount) : 0
        sonioxLog(String(format: "mai: stopped 音訊 %.1fs（%d bytes）訊息 %d 段 %d commit %d 錯誤 %d 翻譯 %d 次（平均 %.0fms、失敗 %d）token in/out %d/%d",
                         s, sentBytes, msgCount, segments.count, commitCount, errorCount,
                         translator.callCount, avg, translator.failCount,
                         translator.totalPromptTokens, translator.totalCompletionTokens))
        onStatus?("已停止（\(segments.count) 段）")
    }

    // MARK: 稽核紀錄

    /// 每句落一筆中越對照，事後才查得出「ASR 聽錯」還是「翻譯翻錯」。
    /// 只寫在本機：~/Library/Logs/MeetingCaptionSoniox-shots/audit-YYYYMMDD.jsonl
    private static let auditDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MeetingCaptionSoniox-shots", isDirectory: true)
    private static let auditDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        f.timeZone = .current
        return f
    }()

    private func appendAudit(_ rec: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: rec),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        try? FileManager.default.createDirectory(at: Self.auditDir, withIntermediateDirectories: true)
        let url = Self.auditDir.appendingPathComponent("audit-\(Self.auditDayFormatter.string(from: Date())).jsonl")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: url.path, contents: Data(line.utf8))
        }
    }

    func statsSnapshot() -> (Int, Int, Int, Int, Int) {
        (sentBytes, sentFrames, msgCount, segments.count, translatedChars)
    }
}
