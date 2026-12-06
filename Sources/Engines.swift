import Foundation
import AVFoundation

// MARK: - Logging

private let sonioxLogURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("MeetingCaptionSoniox.log")
}()

private let sonioxLogFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss.SSS"
    return f
}()

func sonioxLog(_ message: String) {
    let line = "[\(sonioxLogFormatter.string(from: Date()))] \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
    if let handle = try? FileHandle(forWritingTo: sonioxLogURL) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        FileManager.default.createFile(atPath: sonioxLogURL.path, contents: Data(line.utf8))
    }
}

// MARK: - 引擎介面（Soniox 與 MAI+DeepSeek 兩條路可切換）

/// 字幕引擎的共用介面：只吐「中文欄 / 越南文欄」兩段帶顏色的文字。
/// 兩個實作：`SonioxEngine`（Soniox 一支做辨識＋翻譯）與 `MAIEngine`（MAI 辨識＋DeepInfra 翻譯）。
/// 麥克風控制（三個引擎共用）：靜音與收音距離。
/// 靜音：麥克風照開、連線照留，送出去的音訊換成數位靜音（時間軸與閒置計時照走，不重連）。
/// 收音距離：音量沒過門檻的音訊一律換成靜音，旁人的人聲不送辨識。門檻是 Int16 正規化後的 RMS，
/// 跟手機版同一把尺（近=0.04）。預設「遠」＝不過濾，維持原本行為。
enum MicLevel: String, CaseIterable {
    case far, mid, near, close
    var label: String {
        switch self {
        case .far: return "遠（不過濾）"
        case .mid: return "中（約 1 公尺內）"
        case .near: return "近（約 30 公分內）"
        case .close: return "很近（貼近麥克風）"
        }
    }
    var threshold: Double {
        switch self { case .far: return 0; case .mid: return 0.02; case .near: return 0.04; case .close: return 0.07 }
    }
}

final class MicControl {
    static let shared = MicControl()
    private let lock = NSLock()
    private var _muted = false
    private var _level: MicLevel
    private var holdUntil = Date.distantPast
    private let holdSec = 0.6      // 超過門檻後再撐 0.6 秒，句中小停頓不被切掉

    private init() {
        let raw = UserDefaults.standard.string(forKey: "micLevel") ?? ""
        _level = MicLevel(rawValue: raw) ?? .far
    }
    var muted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _muted }
        set { lock.lock(); _muted = newValue; lock.unlock() }
    }
    var level: MicLevel {
        get { lock.lock(); defer { lock.unlock() }; return _level }
        set {
            lock.lock(); _level = newValue; holdUntil = .distantPast; lock.unlock()
            UserDefaults.standard.set(newValue.rawValue, forKey: "micLevel")
        }
    }
    /// 輸入：24k mono Int16 PCM；輸出：同長度（可能被換成靜音）
    func process(_ pcm: Data) -> Data {
        lock.lock(); defer { lock.unlock() }
        if _muted { return Data(count: pcm.count) }
        let th = _level.threshold
        if th <= 0 { return pcm }
        var sum = 0.0
        let n = pcm.count / 2
        pcm.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<n { let v = Double(p[i]) / 32768.0; sum += v * v }
        }
        let rms = n > 0 ? (sum / Double(n)).squareRoot() : 0
        let now = Date()
        if rms >= th { holdUntil = now.addingTimeInterval(holdSec) }
        return now < holdUntil ? pcm : Data(count: pcm.count)
    }
}

protocol CaptionEngine: AnyObject {
    var onPartial: ((StyledText, StyledText) -> Void)? { get set }
    var onStatus: ((String) -> Void)? { get set }
    /// 閒置太久（預設 10 分鐘沒收到任何字）時呼叫：由 UI 層負責停止收音。
    /// 為什麼要有：Soniox 對「連線開著但沒講話」照收整段串流時間（官方 keepalive 文件：
    /// billed for the full stream duration），閒置的空氣照樣 $0.06/hr，忘了關一晚就是 $0.5。
    var onIdle: (() -> Void)? { get set }
    var mistranslatedTransTokens: Int { get }
    var lastUttZhChars: Int { get }
    var lastUttViChars: Int { get }
    var sentenceCount: Int { get }
    func start() async throws
    func stop()
    /// (送出 bytes, 送出 frames, 訊息數, 中文 token 數, 越南文 token 數)
    func statsSnapshot() -> (Int, Int, Int, Int, Int)
}

// MARK: - Soniox realtime engine

final class SonioxEngine: CaptionEngine {
    /// (中文欄, 越南文欄)，兩者都帶逐字顏色（原文/譯文）
    var onPartial: ((StyledText, StyledText) -> Void)?
    var onStatus: ((String) -> Void)?
    var onIdle: (() -> Void)?

    // ── 閒置自動停止（2026-11-03）─────────────────────────────────────────
    // Soniox 對「連線開著但沒講話」照收整段時間：官方 keepalive 文件明寫
    // billed for the full stream duration。實測空檔的損益兩平點是約 10 分鐘
    // （每次連線的詞庫 $0.0026–0.0053 ÷ 音訊 $0.001/分鐘），所以超過就斷線重開才省。
    // 上限可用 ~/.config/zh-vi-captions/caption-idle-min.txt 調（分鐘；0 或負數＝關閉）。
    private lazy var idle = IdleWatchdog { [weak self] in self?.handleIdle() }

    private let apiKey: String
    private var task: URLSessionWebSocketTask?
    private let audio = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var running = false

    // 依 token 的 language 分欄（實測：language = 該 token 文字本身的語言）；tone＝是否為譯文
    private var finalZh: [String] = []
    private var finalVi: [String] = []
    private var nonFinalZh: [String] = []
    private var nonFinalVi: [String] = []
    private var finalZhTone: [Bool] = []
    private var finalViTone: [Bool] = []
    private var nonFinalZhTone: [Bool] = []
    private var nonFinalViTone: [Bool] = []

    private var sentBytes = 0
    private var sentFrames = 0
    private var msgCount = 0
    private var unknownLangTokens = 0
    private var lateResponses = 0
    private var lastLevelLog = Date.distantPast
    private var lastStatusLog = Date.distantPast
    private var loggedFirstToken = false

    // ── 延遲量測（2026-10-29 加：只寫 log，不改任何行為）────────────────
    /// 本場開始送音的時間（「文字落後音訊幾秒」的基準）
    private var sessionStart: Date?
    /// 最後一次收到新 token 文字的時間（停頓偵測）
    private var lastTokenTextAt: Date?
    /// 這段停頓是否已經通報過（同一段停頓只寫一行）
    private var stallReported = false
    /// 本句「原文首字」「譯文首字」的時間（相對上一次句尾定案）
    private var sentFirstOrigAt: Date?
    private var sentFirstTransAt: Date?
    /// 上一次句尾定案的時間
    private var lastBoundaryAt: Date?
    /// 目前收到的最新音訊時間戳（token 的 end_ms，毫秒）——算真正的辨識延遲
    private var lastEndMs = 0
    /// 譯文語言異常（Soniox 把譯文翻成錯的語言）被丟掉的 token 數；給 log 與 state.jsonl 用
    private(set) var mistranslatedTransTokens = 0
    private(set) var mistranslatedZhSegments = 0
    private(set) var mistranslatedViSegments = 0

    // 句尾（Soniox 的 <end>）＝「這一句講完了」：只用來記錄每句字數，**不用來清畫面**
    // （畫面沒佔滿就不要移除任何文字；只有整欄兩行都滿了才推掉最上面一行，
    //   這件事由 LineColumn 自己判斷，顯示層不需要句界）
    private var zhBoundary = 0
    private var viBoundary = 0
    private var pendingZhBoundaryAt: Int?
    private var pendingBoundaryTime: Date?
    /// 等譯文尾巴到齊才把越南文那欄的邊界定下來（只影響統計，不影響畫面）
    private let boundaryGrace: TimeInterval = 1.2
    /// 上一句的長度（寫進 log 與快照，用來驗證「一句話幾個字」）
    private(set) var lastUttZhChars = 0
    private(set) var lastUttViChars = 0
    private(set) var sentenceCount = 0

    /// 每欄保留的尾段字數上限（只影響記憶體，不影響顯示）
    /// 設大一點：修剪會把文字開頭往前挪，造成排版重新斷行 → 畫面小跳動。
    /// 20000 字約等於連續講 1.8 小時，正常使用不會觸發。
    private let maxKeptChars = 20000

    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                             sampleRate: 24000,
                                             channels: 1,
                                             interleaved: true)!

    init(apiKey: String) { self.apiKey = apiKey }

    func start() async throws {
        guard !running else { return }
        _ = idle   // 先初始化：lazy 不是執行緒安全，避免跟收訊執行緒同時第一次存取
        // 每次開始都是新的一場：計數與文字全部歸零
        sentBytes = 0; sentFrames = 0; msgCount = 0; unknownLangTokens = 0; lateResponses = 0
        finalZh = []; finalVi = []; nonFinalZh = []; nonFinalVi = []
        finalZhTone = []; finalViTone = []; nonFinalZhTone = []; nonFinalViTone = []
        zhBoundary = 0; viBoundary = 0
        pendingZhBoundaryAt = nil; pendingBoundaryTime = nil
        lastUttZhChars = 0; lastUttViChars = 0; sentenceCount = 0
        loggedFirstToken = false
        sessionStart = nil; lastTokenTextAt = nil; stallReported = false
        sentFirstOrigAt = nil; sentFirstTransAt = nil; lastBoundaryAt = nil; lastEndMs = 0
        mistranslatedTransTokens = 0; mistranslatedZhSegments = 0; mistranslatedViSegments = 0
        sonioxLog("start: key_len=\(apiKey.count) (計數歸零)")

        let granted: Bool = await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
        }
        sonioxLog("mic permission granted=\(granted)")
        guard granted else {
            onStatus?("麥克風權限未授權")
            throw NSError(domain: "SonioxEngine", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "麥克風權限未授權"])
        }

        let micName = AVCaptureDevice.default(for: .audio)?.localizedName ?? "?"
        sonioxLog("mic device=\(micName)")

        let url = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .default)
        let ws = session.webSocketTask(with: req)
        self.task = ws
        ws.resume()
        sonioxLog("ws resume -> \(url.absoluteString)")

        let ctxFile = Glossary.loadSonioxContext()
        let context: [String: Any] = ctxFile ?? ["terms": Glossary.loadTerms()]
        // 2026-11-03：改用 stt-rt-v6，預設「不送詞庫」。
        // 詞庫是每次連線重送的 input text tokens；不送比較省，需要時用開關檔打開。
        // 要恢復：建立空檔 ~/Library/Application Support/MeetingCaption/soniox_context_on（詞庫檔仍在同一層）。
        let ctxSwitch = NSHomeDirectory() + "/Library/Application Support/MeetingCaption/soniox_context_on"
        let sonioxSendContext = FileManager.default.fileExists(atPath: ctxSwitch)
        sonioxLog("context 送出=\(sonioxSendContext)（v6 預設不灌詞庫）terms=\((context["terms"] as? [Any])?.count ?? 0) translation_terms=\((context["translation_terms"] as? [Any])?.count ?? 0)")
        S2T.shared.loadIfNeeded()   // 簡→繁字典（讀不到就整層停用）
        var config: [String: Any] = [
            "model": "stt-rt-v6",
            "audio_format": "pcm_s16le",
            "sample_rate": 24000,
            "num_channels": 1,
            "language_hints": ["zh", "vi"],
            "enable_language_identification": true,
            "enable_endpoint_detection": true,
            "client_reference_id": "zh-vi-live-captions",   // 用量歸因
            "translation": ["type": "two_way", "language_a": "zh", "language_b": "vi"]
        ]
        if sonioxSendContext { config["context"] = context }
        let data = try JSONSerialization.data(withJSONObject: config)
        let configText = String(data: data, encoding: .utf8)!
        ws.send(.string(configText)) { err in
            if let err { sonioxLog("config send error: \(err.localizedDescription)") }
            else { sonioxLog("config sent") }
        }

        receiveLoop(ws)

        let inputNode = audio.inputNode
        let inputFormat = inputNode.inputFormat(forBus: 0)
        sonioxLog("audio input \(inputFormat.channelCount)ch \(Int(inputFormat.sampleRate))Hz commonFormat=\(inputFormat.commonFormat.rawValue) interleaved=\(inputFormat.isInterleaved)")
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0,
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            sonioxLog("FATAL: 無法建立 input -> 24k mono Int16 轉換器")
            onStatus?("麥克風格式無法轉換")
            throw NSError(domain: "SonioxEngine", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "麥克風格式無法轉換"])
        }
        self.converter = converter
        // 延遲量測的基準點：從這裡開始送音，之後的「音訊秒數」都相對它
        sessionStart = Date()

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            guard var pcm = self.toPCM16(buffer) else { return }
            pcm = MicControl.shared.process(pcm)
            self.sentFrames += pcm.count / 2
            self.sentBytes += pcm.count
            ws.send(.data(pcm)) { err in
                // 停止後才回報的取消錯誤不要記，避免 log 被灌爆
                guard let err, self.running else { return }
                sonioxLog("audio send error: \(err.localizedDescription)")
            }
            let now = Date()
            if now.timeIntervalSince(self.lastLevelLog) > 2 {
                self.lastLevelLog = now
                var sum = 0.0, peak = 0.0
                pcm.withUnsafeBytes { raw in
                    let ptr = raw.bindMemory(to: Int16.self)
                    for i in stride(from: 0, to: ptr.count, by: 4) {
                        let v = Double(ptr[i]) / 32768.0
                        sum += v * v
                        peak = max(peak, abs(v))
                    }
                }
                let rms = sqrt(sum / Double(max(1, pcm.count / 8)))
                sonioxLog(String(format: "audio sent_bytes=%d (~%.1fs) rms=%.4f peak=%.4f", self.sentBytes, Double(self.sentFrames) / 24000.0, rms, peak))
            }
        }
        audio.prepare()
        try audio.start()
        running = true
        startIdleWatch()
        sonioxLog("engine running")
        onStatus?("✓ Soniox 就緒，可以說話了")
    }

    /// 停止：不再收音、不再送音訊，之後收到的任何回應一律丟棄（不再累計 token）
    func stop() {
        guard running else {
            sonioxLog("stop 被呼叫但本來就沒在跑（忽略）")
            return
        }
        running = false
        idle.stop()
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        nonFinalZh.removeAll()
        nonFinalVi.removeAll()
        sonioxLog("engine stopped（已停止計數）sent_bytes=\(sentBytes) msgs=\(msgCount) finalZh=\(finalZh.count) finalVi=\(finalVi.count) unknownLang=\(unknownLangTokens) late_dropped=\(lateResponses)")
        if let at = pendingZhBoundaryAt {
            sonioxLog("句尾（停止前最後一句未定案）：中文 \(max(0, at - zhBoundary)) 字")
        }
        if sentenceCount > 0 {
            sonioxLog("本場共 \(sentenceCount) 句（句尾判定），上一句 中文 \(lastUttZhChars) 字 / 越南文 \(lastUttViChars) 字")
        }
        if S2T.shared.totalCalls > 0 {
            sonioxLog(String(format: "s2t 統計：轉換 %d 次、平均 %.2fms、最後一次 %.2fms", S2T.shared.totalCalls, S2T.shared.averageMillis, S2T.shared.lastMillis))
        }
        if mistranslatedTransTokens > 0 {
            sonioxLog("譯文語言異常合計：丟棄 \(mistranslatedTransTokens) 顆（中文欄 \(mistranslatedZhSegments) 段、越南文欄 \(mistranslatedViSegments) 段）")
        }
    }

    // MARK: - 閒置自動停止

    /// 讀閒置上限（分鐘）。檔案不存在＝10 分鐘；0 或負數＝關閉。
    static func idleLimitFromDisk() -> TimeInterval {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zh-vi-captions/caption-idle-min.txt")
        guard let s = try? String(contentsOf: url, encoding: .utf8),
              let minutes = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return 600
        }
        return minutes * 60
    }

    private func startIdleWatch() {
        let limit = Self.idleLimitFromDisk()
        guard idle.start(limit: limit) else {
            sonioxLog("idle: 已關閉（caption-idle-min.txt <= 0）")
            return
        }
        sonioxLog(String(format: "idle: 上限 %.0f 分鐘（沒收到任何字就自動斷線）", limit / 60))
    }

    /// 閒置到上限：先收掉連線，再通知 UI（UI 負責把選單狀態、面板收尾）。
    private func handleIdle() {
        guard running else { return }
        sonioxLog("idle: 時間到，自動停止（目前連線的詞庫費已付，重新開始會再付一次）")
        onIdle?()
    }

    /// 給快照用的統計：(送出 bytes, 送出 frames, 收到的訊息數, 中文 token 數, 越南文 token 數)
    func statsSnapshot() -> (Int, Int, Int, Int, Int) {
        (sentBytes, sentFrames, msgCount, finalZh.count, finalVi.count)
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let text):
                    self.handleResponse(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) { self.handleResponse(text) }
                @unknown default: break
                }
                if self.running { self.receiveLoop(ws) }
            case .failure(let err):
                if self.running {
                    sonioxLog("ws receive failure: \(err.localizedDescription) (msgs=\(self.msgCount), sent_bytes=\(self.sentBytes))")
                    self.onStatus?("ws error: \(err.localizedDescription)")
                }
            }
        }
    }

    /// 這段文字含有越南文專屬字元嗎（聲調區 U+1EA0–U+1EF9 ＋ ă â đ ê ô ơ ư）
    private func looksVietnamese(_ s: String) -> Bool {
        let special = "ăâđêôơưĂÂĐÊÔƠƯ"
        for u in s.unicodeScalars {
            if (0x1EA0...0x1EF9).contains(u.value) { return true }
            if special.unicodeScalars.contains(u) { return true }
        }
        return false
    }

    /// 這段文字含有漢字嗎
    private func containsHan(_ s: String) -> Bool {
        s.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) || (0xF900...0xFAFF).contains($0.value)
        }
    }

    private func scriptOf(_ s: String) -> String {
        var hasHan = false, hasLatin = false
        for u in s.unicodeScalars {
            let v = u.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) { hasHan = true }
            if (0x0041...0x024F).contains(v) { hasLatin = true }
        }
        if hasHan { return "zh" }
        if hasLatin { return "vi" }
        return ""
    }

    private func handleResponse(_ text: String) {
        // 停止後收到的殘餘回應：丟掉，不計數
        guard running else {
            lateResponses += 1
            if lateResponses <= 3 { sonioxLog("停止後收到殘餘回應，已丟棄（第 \(lateResponses) 筆）") }
            return
        }
        msgCount += 1
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            sonioxLog("msg#\(msgCount) non-json: \(text.prefix(200))")
            return
        }
        if let code = json["error_code"] {
            sonioxLog("msg#\(msgCount) API ERROR code=\(code) message=\(String(describing: json["error_message"]))")
            onStatus?("Soniox error \(code)")
            return
        }
        guard let tokens = json["tokens"] as? [[String: Any]] else {
            if msgCount <= 5 { sonioxLog("msg#\(msgCount) no tokens key: \(text.prefix(200))") }
            return
        }

        nonFinalZh.removeAll()
        nonFinalVi.removeAll()

        var lastSourceLang = ""
        var statuses: [String] = []
        var sawEndpoint = false
        var gotOrigText = false, gotTransText = false
        /// 譯文 token 先收集，整段判斷語言對不對再決定要不要放進欄位
        /// （Soniox 偶爾把「越南文→中文」翻成越南文，但 language 仍標 zh）
        var pendingTransZh: [(String, Bool)] = []
        var pendingTransVi: [(String, Bool)] = []
        for t in tokens {
            var txt = t["text"] as? String ?? ""
            let isFinal = t["is_final"] as? Bool ?? false
            let status = (t["translation_status"] as? String) ?? "none"
            statuses.append(status)
            // token 的音訊時間戳（只有原文 token 有；譯文 token 沒有）
            if let n = t["end_ms"] as? NSNumber, n.intValue > lastEndMs { lastEndMs = n.intValue }

            // 端點標記不是字幕內容，只當「這一句講完了」的訊號
            if txt.hasPrefix("<") && txt.hasSuffix(">") && txt.count <= 8 {
                if txt == "<end>" { sawEndpoint = true }
                txt = ""
            }
            guard !txt.isEmpty else { continue }

            var lang = (t["language"] as? String) ?? ""
            if lang.isEmpty {
                // 少數 token 不帶 language：用同一段訊息的來源語言與腳本回推
                if status == "translation" {
                    lang = lastSourceLang == "zh" ? "vi" : (lastSourceLang == "vi" ? "zh" : scriptOf(txt))
                } else {
                    lang = lastSourceLang.isEmpty ? scriptOf(txt) : lastSourceLang
                }
                if !lang.isEmpty { unknownLangTokens += 1 }
            }
            if status == "original" && !lang.isEmpty { lastSourceLang = lang }

            let isTrans = (status == "translation")
            switch lang {
            case "zh":
                if isTrans {
                    pendingTransZh.append((txt, isFinal))          // 譯文先收集，整段驗語言後才放行
                } else {
                    if isFinal { finalZh.append(txt); finalZhTone.append(false) }
                    else { nonFinalZh.append(txt); nonFinalZhTone.append(false) }
                    gotOrigText = true
                }
            case "vi":
                if isTrans {
                    pendingTransVi.append((txt, isFinal))
                } else {
                    if isFinal { finalVi.append(txt); finalViTone.append(false) }
                    else { nonFinalVi.append(txt); nonFinalViTone.append(false) }
                    gotOrigText = true
                }
            default:
                unknownLangTokens += 1
                if unknownLangTokens <= 3 { sonioxLog("無法判定語言的 token：\(String(describing: t).prefix(200))") }
            }
        }
        // ── 譯文語言異常防護（2026-10-29，使用者同意）─────────────────────
        // Soniox 偶爾把「越南文→中文」翻成越南文，token 的 language 仍標 zh，
        // 於是中文欄被越南文填滿、看起來像「完全沒有中文翻譯」。整段判斷後丟掉。
        if !pendingTransZh.isEmpty {
            let joined = pendingTransZh.map { $0.0 }.joined()
            if !containsHan(joined) && looksVietnamese(joined) {
                mistranslatedTransTokens += pendingTransZh.count
                mistranslatedZhSegments += 1
                sonioxLog("譯文語言異常：\(pendingTransZh.count) 顆標成 zh 的譯文其實是越南文 → 丟棄（本場累計 \(mistranslatedTransTokens) 顆／\(mistranslatedZhSegments) 段）：\(joined.prefix(50))")
            } else {
                for (txt, isFinal) in pendingTransZh {
                    if isFinal { finalZh.append(txt); finalZhTone.append(true) }
                    else { nonFinalZh.append(txt); nonFinalZhTone.append(true) }
                }
                gotTransText = true
            }
        }
        if !pendingTransVi.isEmpty {
            let joined = pendingTransVi.map { $0.0 }.joined()
            if containsHan(joined) && !looksVietnamese(joined) {
                mistranslatedTransTokens += pendingTransVi.count
                mistranslatedViSegments += 1
                sonioxLog("譯文語言異常：\(pendingTransVi.count) 顆標成 vi 的譯文其實是中文 → 丟棄（本場累計 \(mistranslatedTransTokens) 顆／\(mistranslatedViSegments) 段）：\(joined.prefix(50))")
            } else {
                for (txt, isFinal) in pendingTransVi {
                    if isFinal { finalVi.append(txt); finalViTone.append(true) }
                    else { nonFinalVi.append(txt); nonFinalViTone.append(true) }
                }
                gotTransText = true
            }
        }

        // 上限修剪會把位移往前挪，邊界要跟著調整；tone 陣列要同步修剪以維持 token 對齊
        let droppedZh = cap(&finalZh)
        let droppedVi = cap(&finalVi)
        if droppedZh.tokens > 0 { finalZhTone.removeFirst(min(droppedZh.tokens, finalZhTone.count)) }
        if droppedVi.tokens > 0 { finalViTone.removeFirst(min(droppedVi.tokens, finalViTone.count)) }
        if droppedZh.chars > 0 {
            zhBoundary = max(0, zhBoundary - droppedZh.chars)
            if let p = pendingZhBoundaryAt { pendingZhBoundaryAt = max(0, p - droppedZh.chars) }
        }
        if droppedVi.chars > 0 { viBoundary = max(0, viBoundary - droppedVi.chars) }

        if !loggedFirstToken && !tokens.isEmpty {
            loggedFirstToken = true
            sonioxLog("first tokens: \(String(describing: Array(tokens.prefix(3))).prefix(400))")
        }
        let now = Date()
        // ── 延遲量測（只寫 log）──────────────────────────────────────────
        let audioSec = Double(sentFrames) / 24000.0
        let sinceStart = sessionStart.map { now.timeIntervalSince($0) } ?? 0
        let lag = lastEndMs > 0
            ? sinceStart - Double(lastEndMs) / 1000.0    // 真正的辨識延遲：最新一個字的音訊位置 vs 現在
            : sinceStart - audioSec
        if gotOrigText || gotTransText {
            if let last = lastTokenTextAt, !stallReported, now.timeIntervalSince(last) > 3 {
                sonioxLog(String(format: "停頓：已 %.1f 秒沒有新字（音訊已送 %.1f 秒、落後 %.1f 秒）",
                                 now.timeIntervalSince(last), audioSec, lag))
                stallReported = true
            }
            lastTokenTextAt = now
            idle.touch()             // 有字進來＝有人在講話，閒置計時歸零
            stallReported = false
            if gotOrigText, sentFirstOrigAt == nil { sentFirstOrigAt = now }
            if gotTransText, sentFirstTransAt == nil { sentFirstTransAt = now }
        }
        if msgCount <= 3 || now.timeIntervalSince(lastStatusLog) > 5 {
            lastStatusLog = now
            sonioxLog(String(format: "msg#%d tokens=%d statuses=%@ zh=%d vi=%d sent_bytes=%d lag=%.1fs",
                             msgCount, tokens.count, String(describing: Set(statuses).sorted()),
                             finalZh.count, finalVi.count, sentBytes, lag))
        }

        // ── 句尾：Soniox 的 <end> 代表「這一句講完了」（只用來記錄每句字數，不影響畫面）
        let rawZh = (finalZh + nonFinalZh).joined()
        let rawVi = (finalVi + nonFinalVi).joined()
        if sawEndpoint, pendingZhBoundaryAt == nil {
            pendingZhBoundaryAt = rawZh.count
            pendingBoundaryTime = Date()
        }
        // 譯文會晚一點才到齊 → 邊界等 grace 過後才定案（用位移記錄，晚到也切得對）
        if let at = pendingZhBoundaryAt, let since = pendingBoundaryTime,
           Date().timeIntervalSince(since) > boundaryGrace {
            lastUttZhChars = max(0, at - zhBoundary)
            lastUttViChars = max(0, rawVi.count - viBoundary)
            zhBoundary = at
            viBoundary = rawVi.count
            pendingZhBoundaryAt = nil
            pendingBoundaryTime = nil
            sentenceCount += 1
            // 每句時間表（只寫 log）：句尾落後＝這句的「講完」訊號比實際音訊晚多少秒
            let sincePrev = lastBoundaryAt.map { now.timeIntervalSince($0) } ?? sinceStart
            func rel(_ d: Date?) -> String {
                guard let d else { return "—" }
                return String(format: "%.1fs", d.timeIntervalSince(lastBoundaryAt ?? sessionStart ?? now))
            }
            let transDelay: String = {
                guard let a = sentFirstOrigAt, let b = sentFirstTransAt else { return "" }
                return String(format: "、譯文比原文晚 %.1fs", b.timeIntervalSince(a))
            }()
            sonioxLog(String(format: "句尾 #%d：中文 %d 字、越南文 %d 字｜音訊 %.1fs｜句尾落後 %.1fs｜距上句 %.1fs｜原文首字 %@、譯文首字 %@%@",
                             sentenceCount, lastUttZhChars, lastUttViChars, audioSec, lag, sincePrev,
                             rel(sentFirstOrigAt), rel(sentFirstTransAt), transDelay))
            lastBoundaryAt = now
            sentFirstOrigAt = nil
            sentFirstTransAt = nil
        }

        // 逐段轉換（簡體修正 → 簡繁），tone 跟著每一段走（段內顏色一致，不必換算位移）
        let zh = Self.buildStyled(finalZh + nonFinalZh, finalZhTone + nonFinalZhTone) {
            S2T.shared.convert(Glossary.correct($0))
        }
        let vi = Self.buildStyled(finalVi + nonFinalVi, finalViTone + nonFinalViTone) {
            Glossary.correctVietnamese($0)
        }
        // 顯示層拿「整場累積的文字」：畫面沒佔滿就不移除任何字，滿了才由 LineColumn 整行推掉
        DispatchQueue.main.async { self.onPartial?(zh, vi) }
    }

    private func cap(_ arr: inout [String]) -> (chars: Int, tokens: Int) {
        var chars = 0, tokens = 0
        var total = arr.reduce(0) { $0 + $1.count }
        while total > maxKeptChars, !arr.isEmpty {
            let first = arr.removeFirst()
            total -= first.count
            chars += first.count
            tokens += 1
        }
        return (chars, tokens)
    }

    /// 逐段轉換成帶顏色的文字：每段先轉換（簡體修正、簡繁）再附上，tone 逐字對齊，不必換算位移。
    private static func buildStyled(_ segs: [String], _ tones: [Bool], _ transform: (String) -> String) -> StyledText {
        // 以「同色連續的整段」為單位套 transform，不能逐 token 套。
        // Soniox 的中文 token 是單字級，逐 token 套會讓 corrections.txt 的多字規則
        // （修正表裡的繁體詞組）與 OpenCC 的詞組比對永遠不命中。
        var out = StyledText()
        var i = 0
        while i < segs.count {
            let t = i < tones.count ? tones[i] : false
            var j = i
            while j < segs.count && (j < tones.count ? tones[j] : false) == t { j += 1 }
            let merged = segs[i..<j].joined()
            let converted = transform(merged)
            out.append(converted, isTranslation: t)
            i = j
        }
        return out
    }

    private func toPCM16(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let converter else { return nil }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        var error: NSError?
        var supplied = false
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            sonioxLog("converter error: \(error?.localizedDescription ?? "?")")
            return nil
        }
        let frames = Int(output.frameLength)
        guard frames > 0, let pointer = output.int16ChannelData?[0] else { return nil }
        return Data(bytes: pointer, count: frames * MemoryLayout<Int16>.size)
    }
}
