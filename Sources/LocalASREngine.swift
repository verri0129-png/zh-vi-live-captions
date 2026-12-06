// LocalASREngine.swift — 本機 ASR（Qwen3-ASR-1.7B，MLX）引擎
//
// 聲音只送到本機常駐服務（需自行架設，不含在本 repo；ws://127.0.0.1:8791/asr），
// 不上雲。翻譯照舊走使用者在選單選的那顆（DeepInfra V4-Flash 或 Qwen-MT）。
//
// 與 Soniox 的差別：
//   - Soniox 一支 WebSocket 同時給辨識＋翻譯；這條只給辨識，翻譯要多一趟 LLM（約 0.5–2 秒）。
//   - 因此面板會先出現原文，譯文晚一點補上（同 MAI 那條的行為）。
//   - 沒有 partial 翻譯：暫定句只顯示原文，定稿才翻，避免每 0.5 秒打一次 LLM。

import Foundation
import AVFoundation

final class LocalASREngine: CaptionEngine {
    var onPartial: ((StyledText, StyledText) -> Void)?
    var onStatus: ((String) -> Void)?
    var onIdle: (() -> Void)?

    private(set) var mistranslatedTransTokens = 0
    private(set) var lastUttZhChars = 0
    private(set) var lastUttViChars = 0
    private(set) var sentenceCount = 0

    private let url: URL
    private let translator: MTTranslator
    private let source: PCM16Source
    private let queue = DispatchQueue(label: "qwen.local.engine")

    private var task: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .default)
    private var running = false
    private var sentBytes = 0
    private var sentFrames = 0
    private var msgCount = 0
    private var gotFinal = false

    // 講話中的即時翻譯：服務端整場只在「停止」時給一個 final，所以譯文不能等 final，
    // 要自己把 partial 的整段文字切句，已完結的句子翻一次後快取。
    // 還在長的尾巴「不翻」：欄位排版（CaptionColumnView）把行按字元位置凍結，假設文字只會在尾端增長；
    // 整句重翻會改寫開頭，凍結好的行就會斷在字中間（實測 "tiế / n độ"）。
    private var fullText = ""                       // 服務端目前整段辨識文字（partial 或 final）
    private var finalized = false
    private var settled = false                     // 文字停了一陣子：最後一句也算完結
    private var settleWork: DispatchWorkItem?
    private let settleDelay: TimeInterval = 1.2
    private var transCache: [String: String] = [:]  // 句子原文 → 譯文
    private var inflight = Set<String>()
    private var failedAt: [String: Date] = [:]      // 翻譯失敗的句子 3 秒內不重試
    private var firstSeen: [Int: Date] = [:]        // 第 i 句第一次出現（還是尾巴）的時間，量「越南文落後中文多久」
    private var doneSeen: [Int: Date] = [:]         // 第 i 句第一次被判為完結的時間
    private var shownTrans: [String] = []           // 上一次畫面上「第 i 句」的譯文（句子被 ASR 改寫、新譯文還沒回來時先沿用）

    init(url: URL = URL(string: "ws://127.0.0.1:8791/asr")!,
         translator: MTTranslator,
         source: PCM16Source = MicPCM16Source()) {
        self.url = url
        self.translator = translator
        self.source = source
    }

    func start() async throws {
        guard !running else { return }
        fullText = ""; finalized = false; settled = false; settleWork?.cancel(); transCache = [:]; inflight = []; failedAt = [:]; shownTrans = []; firstSeen = [:]; doneSeen = [:]
        sentenceCount = 0; gotFinal = false
        sentBytes = 0; sentFrames = 0; msgCount = 0

        S2T.shared.loadIfNeeded()
        running = true

        let ws = session.webSocketTask(with: url)
        task = ws
        ws.resume()
        sonioxLog("local: ws resume -> \(url.absoluteString)")
        receiveLoop(ws)
        onStatus?("本機 1.7B 連線中…（翻譯：\(translator.displayName)）")

        // 測試用：QWEN_TEST_PCM 指定 raw s16le 24k 檔，就不開麥克風（驗證管線用）
        if let pcmPath = ProcessInfo.processInfo.environment["QWEN_TEST_PCM"], !pcmPath.isEmpty {
            sendConfig()
            feedFile(pcmPath)
            return
        }
        sendConfig()
        let granted: Bool = await withCheckedContinuation { c in
            AVCaptureDevice.requestAccess(for: .audio) { c.resume(returning: $0) }
        }
        guard granted else {
            onStatus?("麥克風權限未授權")
            running = false
            task?.cancel(with: .normalClosure, reason: nil)
            task = nil
            throw NSError(domain: "LocalASR", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "麥克風權限未授權"])
        }
        startAudio()
    }

    private func sendConfig() {
        let cfg: [String: Any] = [
            "type": "config",
            "sample_rate": 24000,
            "language": NSNull(),
            "context": "",
            "chunk_sec": 0.5,
        ]
        sendJSON(cfg)
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return }
        task?.send(.string(s)) { err in
            if let err { sonioxLog("local: send config 失敗 \(err.localizedDescription)") }
        }
    }

    // 靜音閘門：1.7B 聽到純安靜／底噪會自己編出「好的」之類的短句。
    // 所以安靜超過 gateHangSec 就不再送聲音，有聲音（>= gateDB）再恢復，並補送前 gatePreRollSec。
    // 門檻預設 -46 dBFS（一般桌上麥克風安靜時約 -53 dB）；可用環境變數 QWEN_GATE_DB 覆寫，設 -200 等於關閉。
    private let gateDB: Double = Double(ProcessInfo.processInfo.environment["QWEN_GATE_DB"] ?? "") ?? -46
    private let gateHangSec: Double = 1.2
    private let gatePreRollBytes: Int = 24000 * 2 * 4 / 10     // 0.4 秒
    private var gateOpen = true
    private var gateLastLoud = Date()
    private var gatePreRoll: [Data] = []
    private var gateDroppedBytes = 0
    private var lastPartialAt: Date?

    private func chunkDB(_ chunk: Data) -> Double {
        let n = chunk.count / 2
        guard n > 0 else { return -200 }
        var sum = 0.0
        chunk.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<n { let v = Double(p[i]) / 32768.0; sum += v * v }
        }
        let rms = (sum / Double(n)).squareRoot()
        return rms > 0 ? 20 * log10(rms) : -200
    }

    private func sendAudioChunk(_ chunk: Data) {
        task?.send(.data(chunk)) { err in
            if err != nil { return }
        }
        sentBytes += chunk.count
        sentFrames += 1
    }

    private func startAudio() {
        gateOpen = true; gateLastLoud = Date(); gatePreRoll = []; gateDroppedBytes = 0
        do {
            try source.start { [weak self] chunk in
                guard let self, self.running else { return }
                let chunk = MicControl.shared.process(chunk)
                let db = self.chunkDB(chunk)
                let now = Date()
                if db >= self.gateDB { self.gateLastLoud = now }
                if now.timeIntervalSince(self.gateLastLoud) <= self.gateHangSec {
                    if !self.gateOpen {
                        self.gateOpen = true
                        sonioxLog(String(format: "gate: 有聲音，恢復送出（%.1f dB，先前略過 %d bytes）", db, self.gateDroppedBytes))
                        for c in self.gatePreRoll { self.sendAudioChunk(c) }
                        self.gatePreRoll = []
                    }
                    self.sendAudioChunk(chunk)
                } else {
                    if self.gateOpen {
                        self.gateOpen = false
                        sonioxLog(String(format: "gate: 安靜超過 %.1f 秒，暫停送出（%.1f dB，門檻 %.0f dB）", self.gateHangSec, db, self.gateDB))
                    }
                    self.gateDroppedBytes += chunk.count
                    self.gatePreRoll.append(chunk)
                    var total = self.gatePreRoll.reduce(0) { $0 + $1.count }
                    while total > self.gatePreRollBytes, !self.gatePreRoll.isEmpty { total -= self.gatePreRoll.removeFirst().count }
                }
            }
        } catch {
            sonioxLog("local: 麥克風啟動失敗 \(error.localizedDescription)")
            onStatus?("麥克風啟動失敗")
        }
    }

    /// 只給驗證用：把檔案當麥克風，每秒送 10 塊。
    private func feedFile(_ path: String) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            sonioxLog("local: QWEN_TEST_PCM 讀不到 \(path)")
            return
        }
        let step = 24000 * 2 / 10          // 100ms
        Task.detached { [weak self] in
            guard let self else { return }
            var off = 0
            while off < data.count {
                let end = min(off + step, data.count)
                self.task?.send(.data(data.subdata(in: off..<end))) { _ in }
                self.sentBytes += end - off
                self.sentFrames += 1
                off = end
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            self.task?.send(.string("end")) { _ in }
            sonioxLog("local: 測試音檔送完 \(data.count) bytes")
        }
    }

    func stop() {
        guard running else { return }
        source.stop()
        // 不能馬上關 socket：服務端要收到 "end" 才會把最後一段 decode 成 final，
        // 太早 cancel 會讓整句消失（2026-11-04 使用者實測：1.7B 完全不出字）。
        task?.send(.string("end")) { _ in }
        let t = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            if self.running {
                sonioxLog("local: final 等超過 2 秒，直接關閉（畫面用目前 partial）")
                self.running = false
                t?.cancel(with: .normalClosure, reason: nil)
                self.flushPending()
            }
        }
        sonioxLog("local: 送出 end，等 final（frames=\(sentFrames) bytes=\(sentBytes)）")
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            guard let self, self.running else { return }
            switch result {
            case .failure(let err):
                // 服務端送完 final 就關閉連線，這是正常收尾，不要當成斷線（否則 App 會立刻收面板）
                if self.gotFinal {
                    sonioxLog("local: 服務端已關閉（final 之後）")
                    self.running = false
                } else {
                    sonioxLog("local: ws receive failure \(err.localizedDescription)")
                    self.onStatus?("本機 1.7B 連線中斷")
                    self.running = false
                }
            case .success(let msg):
                switch msg {
                case .string(let s): self.handle(s)
                case .data(let d): self.handle(String(decoding: d, as: UTF8.self))
                @unknown default: break
                }
                if self.running { self.receiveLoop(ws) }
            }
        }
    }

    private func handle(_ raw: String) {
        guard let d = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let type = obj["type"] as? String else { return }
        msgCount += 1
        switch type {
        case "ready":
            sonioxLog("local: ready model=\(obj["model"] ?? "?") loaded_ms=\(obj["loaded_ms"] ?? "?")")
            onStatus?("本機 1.7B 就緒（翻譯：\(translator.displayName)）")
        case "partial":
            let text = (obj["text"] as? String) ?? ""
            queue.async {
                // 診斷：中文什麼時候到、一次長多少（只記字數，不記內容）
                let nowP = Date()
                let gap = self.lastPartialAt.map { Int(nowP.timeIntervalSince($0) * 1000) } ?? -1
                self.lastPartialAt = nowP
                if text != self.fullText {
                    sonioxLog("local: partial 字數 \(self.fullText.count)→\(text.count) 距上次 \(gap)ms")
                }
                if text != self.fullText { self.settled = false }
                self.fullText = text
                self.update()
                // 停頓一陣子沒有新字：把最後一句也當成完結（否則停在句尾時最後一句永遠不翻）
                self.settleWork?.cancel()
                let w = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.settled = true
                    self.update()
                }
                self.settleWork = w
                self.queue.asyncAfter(deadline: .now() + self.settleDelay, execute: w)
            }
        case "final":
            gotFinal = true
            let text = ((obj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lang = (obj["language"] as? String) ?? ""
            running = false
            task?.cancel(with: .normalClosure, reason: nil)
            task = nil
            bugfixFlush(text: text, lang: lang)
        case "error":
            onStatus?("本機 ASR: \(obj["message"] ?? "錯誤")")
        default:
            break
        }
    }

    /// final 到手：落地並收尾（畫面留著，等使用者再按開始才清）。
    private func bugfixFlush(text: String, lang: String) {
        _ = lang
        queue.async {
            if !text.isEmpty { self.fullText = text }   // final 空字串就保留最後的 partial
            self.settleWork?.cancel()
            self.finalized = true
            self.update()
        }
    }

    /// 把整段文字切成「已完結的句子」＋「還在長的尾巴」。
    /// 強句號（。！？!?，英文句點後接空白）一定切；逗號類只在句子夠長時才切，
    /// 否則 1.7B 不一定會標句號，尾巴會越長越慢翻。
    static func splitSentences(_ text: String) -> (done: [String], tail: String) {
        var done: [String] = []
        var cur = ""
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            cur.append(ch)
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            let isHan = ch.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
            var cut = false
            if "。！？!?".contains(ch) { cut = true }
            else if ch == ".", let n = next, n == " " || n == "\n" { cut = true }
            else if "，,、；;".contains(ch) {
                let han = cur.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
                cut = cur.count >= (han ? 14 : 45)
            }
            _ = isHan
            if cut {
                let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { done.append(t) }
                cur = ""
            }
        }
        return (done, cur.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 整段文字有變：切句、補翻譯、重畫。（在 queue 上呼叫）
    private func update() {
        let (done, tail0) = Self.splitSentences(fullText)
        // final 之後，尾巴也當成完整句子
        // ASR 每個 partial 結尾都會自己補「。」，所以「最後一個以標點結尾的句子」還不能算完結——
        // 要後面又長出新字、或停頓夠久、或 final 才算。否則會對還在長的句子反覆翻譯、改寫譯文。
        var sentences = done
        var tail = tail0
        if finalized || settled {
            if !tail.isEmpty { sentences.append(tail); tail = "" }
        } else if tail.isEmpty, let last = sentences.popLast() {
            tail = last
        }
        sentenceCount = sentences.count
        if let last = sentences.last {
            if containsHan(last) { lastUttZhChars = last.count } else { lastUttViChars = last.count }
        }
        let now = Date()
        for i in 0..<(sentences.count + (tail.isEmpty ? 0 : 1)) where firstSeen[i] == nil { firstSeen[i] = now }
        for i in 0..<sentences.count where doneSeen[i] == nil { doneSeen[i] = now }
        for (i, sent) in sentences.enumerated() { requestTranslation(sent, idx: i) }
        render(sentences: sentences, tail: tail)
    }

    /// 比對「是不是同一句」用的鍵：忽略句尾的標點與「了」。
    /// 1.7B 每個 partial 都會重辨整段，句尾的「。」「了」會一下有一下沒有；
    /// 若把它們算進鍵裡，每跳一次就當成新句子重翻、譯文跟著改（2026-11-04 使用者實測回報）。
    private func normKey(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = CharacterSet(charactersIn: "。！？!?，,、；;….了 ")
        while let last = t.unicodeScalars.last, tail.contains(last) { t.unicodeScalars.removeLast() }
        return t.isEmpty ? s : t
    }

    private func requestTranslation(_ sent: String, idx: Int) {
        let key = normKey(sent)
        guard transCache[key] == nil, !inflight.contains(key) else { return }
        if let f = failedAt[key], Date().timeIntervalSince(f) < 3 { return }
        inflight.insert(key)
        let target = containsHan(sent) ? "vi" : "zh"
        // 先套顯示層的字串修正（錯字），再送去翻譯——免得中文錯字跟著被翻進越南文
        let src = containsHan(sent) ? Glossary.correct(sent) : Glossary.correctVietnamese(sent)
        translator.translate(src, to: target) { [weak self] out in
            guard let self else { return }
            self.queue.async {
                self.inflight.remove(key)
                guard let out, !out.isEmpty else { self.failedAt[key] = Date(); return }
                self.transCache[key] = out
                let t = Date()
                let fromStart = self.firstSeen[idx].map { Int(t.timeIntervalSince($0) * 1000) } ?? -1
                let fromDone = self.doneSeen[idx].map { Int(t.timeIntervalSince($0) * 1000) } ?? -1
                sonioxLog("lag: 第\(idx + 1)句 \(sent.count)字 譯文到時：離句首 \(fromStart)ms／離判定完結 \(fromDone)ms")
                self.update()          // 譯文到了：重畫
            }
        }
    }

    /// 重畫兩欄：已完成的句子（原文＋譯文）＋目前這句的暫定原文（只有原文）。
    /// 譯文只顯示「從頭開始連續已翻好」的部分，遇到還沒回來的句子就停——
    /// 否則後面句子的譯文先到、前面的才補上，欄位前段會被改寫。
    private func render(sentences: [String], tail: String) {
        var zh = StyledText(), vi = StyledText()
        func add(_ col: inout StyledText, _ piece: String, isTrans: Bool) {
            // 用空白接，不能用 "\n"：欄位排版只按寬度換行、不認硬換行，
            // 多句之後實際行數會超過 2 行的裁切框，新字被擠到框外（2026-11-04 實測 12 行 vs 框 2 行）
            if !col.text.isEmpty { col.append(" ", isTranslation: false) }
            col.append(piece, isTranslation: isTrans)
        }
        var transOK = true
        var idx = 0
        var nextShown: [String] = []
        func put(_ sent: String, translate: Bool) {
            let srcZh = containsHan(sent)
            let orig = S2T.shared.convert(srcZh ? Glossary.correct(sent) : Glossary.correctVietnamese(sent))
            var tr: String? = nil
            if translate && transOK {
                // 新譯文優先；句子剛被 ASR 改寫、新譯文還沒回來，就沿用同一位置上次顯示的，避免整欄忽有忽無
                let raw = transCache[normKey(sent)] ?? (idx < shownTrans.count ? shownTrans[idx] : nil)
                tr = raw.map { S2T.shared.convert($0) }
                if let raw { nextShown.append(raw) }
            }
            if translate && tr == nil { transOK = false }
            if translate { idx += 1 }
            if srcZh {
                add(&zh, orig, isTrans: false)
                if let t = tr { add(&vi, t, isTrans: true) }
            } else {
                add(&vi, orig, isTrans: false)
                if let t = tr { add(&zh, t, isTrans: true) }
            }
        }
        for sent in sentences { put(sent, translate: true) }
        if !tail.isEmpty { put(tail, translate: false) }
        shownTrans = nextShown
        DispatchQueue.main.async { self.onPartial?(zh, vi) }
    }

    /// 逾時沒等到 final：用目前的 partial 收尾。
    private func flushPending() {
        queue.async {
            self.settleWork?.cancel()
            self.finalized = true
            self.update()
        }
    }

    func statsSnapshot() -> (Int, Int, Int, Int, Int) {
        (sentBytes, sentFrames, msgCount, lastUttZhChars, lastUttViChars)
    }

    /// 這句是不是中文（含漢字就算）。Soniox 那條用的是同一條判斷規則。
    private func containsHan(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
    }
}
