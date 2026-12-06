import AppKit
import AVFoundation

@main
struct MeetingCaptionSonioxMain {
    static let delegate = AppDelegate()
    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NSPanel!
    private var origLabel: NSTextField!
    private var transLabel: NSTextField!
    private var statusLabel: NSTextField!
    /// 顯示層：每欄一個裁切框 + 3 行高的 label（整行被推掉時平滑上推）
    private var origView: CaptionColumnView!
    private var transView: CaptionColumnView!
    private var engine: CaptionEngine!
    /// 兩條路可切：Soniox（一支做辨識＋翻譯）或 MAI 辨識＋DeepInfra DeepSeek 翻譯
    private enum EngineKind: String, CaseIterable {
        // 標籤只寫「誰負責聽」。MAI / GPT 都只做辨識，翻譯要另外在「翻譯模型」選；
        // 標籤加「+ 翻譯模型」會讓人以為它內建翻譯，所以不加。
        case mai = "MAI"
        case gpt = "GPT live transcribe"
        case soniox = "Soniox v6"   // 版號寫進標籤：使用者要一眼看出現在是哪一代模型（2026-11-03）
        case local = "Qwen3-ASR 1.7B（本機）"   // 2026-11-04：本機 MLX 服務，只走 loopback
    }
    private var engineKind: EngineKind = .soniox   // 第二套引擎：預設仍是 Soniox，MAI 另外選
    private var engineItems: [NSMenuItem] = []

    /// 翻譯模型（MAI 這條路用）：選單可切，選擇記在 ~/.config/zh-vi-captions/caption-mt-model.txt
    private struct MTModel {
        let label: String
        let id: String
        /// 走哪一家：DeepInfra（通用 LLM + system prompt）或 QwenCloud（Qwen-MT 專用翻譯模型）
        var provider: MTProvider = .deepinfra
        /// Qwen3 系列預設會思考，要送 chat_template_kwargs.enable_thinking=false（否則一句 10 秒以上）
        let noThinking: Bool
    }
    private static let mtModels: [MTModel] = [
        // 2026-11-03 使用者定調：翻譯模型只留這兩顆，其餘（Gemma／Qwen3 14B／Qwen3.5-35B／Qwen3.6-35B）一律移除。
        MTModel(label: "DeepSeek V4-Flash", id: "deepseek-ai/DeepSeek-V4-Flash", noThinking: false),
        MTModel(label: "Qwen-MT Flash（快）", id: "qwen-mt-flash", provider: .qwenMT, noThinking: false),
    ]
    private var mtItems: [NSMenuItem] = []
    /// 「翻譯模型」那一列的父項目：Soniox 自己翻時整列 disable（2026-11-03）
    private var mtRootItem: NSMenuItem?
    /// 字幕分享（設定檔存在才啟用；不存在就 nil，行為與原本完全相同）
    private var share: CaptionShare?

    private var statusItem: NSStatusItem!
    private var startItem: NSMenuItem!
    private var stopItem: NSMenuItem!
    private var muteItem: NSMenuItem!
    private var micLevelItems: [NSMenuItem] = []

    private var isCapturing = false
    /// 使用者按停止後，本機辨識還要 ~1 秒才吐出最後一句（final）。
    /// 這段時間仍讓 onPartial 更新面板，否則畫面會停在半句（實測只顯示 4 個字）。
    private var latePartialsUntil: Date?
    private var snapshotTimer: Timer?
    private var panelSeq = 0
    /// state.jsonl 只保留最近 N 小時（8 小時）
    private let stateRetentionHours: Double = 8
    private var lastStatePrune = Date.distantPast
    private var lastOrig = ""
    private var lastTrans = ""
    private var lastFullOrigChars = 0
    private var lastFullTransChars = 0

    private let shotsDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MeetingCaptionSoniox-shots")
    private var stateFile: URL { shotsDir.appendingPathComponent("state.jsonl") }

    // 面板幾何
    private let panelHeight: CGFloat = 160   // 越南文降到 22pt 後收緊（原本 200 會留一條空白）
    /// 文字區垂直位置：維持原本外觀（中文離面板頂 12pt、越南文離面板頂 80pt）。
    /// 兩欄的裁切框高度已改成「剛好兩行」（52／42pt），所以越南文改吃絕對值、不再接在中文框下面 +4。
    private let origTextTop: CGFloat = 12
    private let transTextTop: CGFloat = 72
    /// 文字區 = 螢幕寬的 30%（1920 → 576pt：中文約 26 字／越南文約 56 字元一行）。
    /// 原本 20%（2026-11-04 改）：越南文長度約是中文的 3.3 倍，窄了兩行只裝得下 4～5 秒的量，
    /// 講快一點越南文就被推走、來不及讀。
    /// **黑底橫條置中、字幕在橫條內靠左起字**（只有橫條置中，字仍從左邊開始長）
    private let textWidthRatio: CGFloat = 0.30
    private var origLeading: NSLayoutConstraint!
    private var origTrailing: NSLayoutConstraint!
    private var transLeading: NSLayoutConstraint!
    private var transTrailing: NSLayoutConstraint!
    private var statusLeading: NSLayoutConstraint!
    private var statusTrailing: NSLayoutConstraint!
    private var barView: NSView!
    private var barLeading: NSLayoutConstraint!
    private var barWidth: NSLayoutConstraint!

    // 顯示規則：中越各兩行（共四行），行式排版、整行上推
    private let displayLines: Double = 2
    private var origColumn: LineColumn!
    private var transColumn: LineColumn!

    /// 文字區幾何：**橫條置中**，字幕在橫條內靠左起字（回傳 constraint 用的 leading／trailing 常數與可用寬度）
    private func textGeometry(for width: CGFloat) -> (lead: CGFloat, trail: CGFloat, wrap: CGFloat) {
        let wrap = (width * textWidthRatio).rounded()
        let lead = ((width - wrap) / 2).rounded()
        return (lead, -lead, wrap)
    }

    /// 一個中文字的寬度（黑底橫條左右各留這麼多）
    private func charPad() -> CGFloat {
        guard let font = origLabel?.font else { return 20 }
        return ("字" as NSString).size(withAttributes: [.font: font]).width.rounded()
    }

    // 逐字顏色（同一欄裡「原文」與「譯文」要用不同顏色）
    private let zhOriginalColor = NSColor.white                                                     // 中文原文（我說的）
    private let zhTranslationColor = NSColor(calibratedRed: 1.00, green: 0.84, blue: 0.45, alpha: 1)  // 中文譯文（對方說越南文翻過來）
    private let viOriginalColor = NSColor(calibratedRed: 0.60, green: 0.80, blue: 1.00, alpha: 1)     // 越南文原文（對方說的）
    private let viTranslationColor = NSColor(calibratedRed: 0.55, green: 0.92, blue: 0.70, alpha: 1)  // 越南文譯文（我說的中文翻過去）

    /// 逐字上色：把帶 tone 的文字組成 NSAttributedString（原文一色、譯文一色）
    /// — 已移進 `CaptionColumnView.render`（顯示層自己負責上色與上推）

    func applicationDidFinishLaunching(_ notification: Notification) {
        sonioxLog("launch: applicationDidFinishLaunching (v6: 平滑上推 + 中越同 22pt + 延遲量測)")
        try? FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)
        installEngine()
        share = CaptionShare()   // 沒有 ~/.config/zh-vi-captions/caption-share.env 就是 nil（功能關閉）
        setupPanel()
        updateWrapWidth()
        setupMenuBar()
        setCapturing(false)
        sonioxLog("ready: 等使用者在選單列按「開始字幕」")
        // 驗證用（2026-11-04）：QWEN_TEST_PCM 指向 raw s16le 24k 檔時自動開始收音，
        // 由 LocalASREngine 直接送檔內容，不開麥克風，供無麥克風的端到端測試。
        if ProcessInfo.processInfo.environment["QWEN_TEST_PCM"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.startCapture()
            }
        }
    }

    // MARK: - 引擎選擇（Soniox / MAI + DeepSeek）

    /// 把兩顆 callback 接到引擎（切換引擎時重新呼叫）
    private func wire(_ e: CaptionEngine) {
        e.onPartial = { [weak self] zh, vi in
            DispatchQueue.main.async {
                guard let self, self.isCapturing || (self.latePartialsUntil.map { Date() < $0 } ?? false) else { return }   // 停止後最多再收 3 秒（等 final）
                self.lastFullOrigChars = zh.text.count
                self.lastFullTransChars = vi.text.count
                // 整場累積的文字直接交給行式排版：畫面沒佔滿就不動，滿了才整行推掉
                let shownZh = self.origColumn.update(zh)
                let shownVi = self.transColumn.update(vi)
                self.lastOrig = shownZh.text
                self.lastTrans = shownVi.text
                // 逐字上色；整行被推掉時整行平滑上推（不是瞬間跳上去）
                let extra = Int(self.displayLines) + 1
                self.origView.show(shownZh, overflow: self.origColumn.overflowLines,
                                   overflowContent: self.origColumn.displayed(maxLines: extra))
                self.transView.show(shownVi, overflow: self.transColumn.overflowLines,
                                    overflowContent: self.transColumn.displayed(maxLines: extra))
                // 分享：把「畫面上看到的兩欄」推出去（最多每秒 4 次；失敗不影響字幕）
                self.share?.update(zh: shownZh.text, vi: shownVi.text)
                self.writeSnapshot(reason: "text")
            }
        }
        e.onStatus = { [weak self] text in
            sonioxLog("status: \(text)")
            DispatchQueue.main.async { self?.statusLabel.stringValue = text }
        }
        e.onIdle = { [weak self] in
            DispatchQueue.main.async { self?.idleStop() }
        }
    }

    /// 建立並裝上目前選的引擎；設定不完整就退回另一條路
    private func installEngine() {
        engineKind = chosenEngineKind()
        engine = makeEngine(engineKind)
        if engine == nil, engineKind == .soniox {
            sonioxLog("engine: Soniox 建不起來 → 退回 MAI")
            engineKind = .mai
            engine = makeEngine(.mai)
        }
        if engine == nil {
            sonioxLog("engine: 兩條路都建不起來（缺 secrets 檔）")
        }
        for item in engineItems {
            item.state = ((item.representedObject as? String) == engineKind.rawValue) ? .on : .off
        }
        // Soniox 自己就翻了：這一列直接 disable 並改字，不要讓人以為可以選（2026-11-03 使用者定調）
        let sio = (engineKind == .soniox)
        mtRootItem?.title = sio ? "翻譯模型（Soniox 自己翻，不用選）" : "翻譯模型"
        mtRootItem?.isEnabled = !sio
        sonioxLog("engine: 使用 \(engineKind.rawValue) mt_menu=\(sio ? "disabled" : "enabled")")
        if let e = engine { wire(e) }
    }

    /// 記住使用者選的引擎（~/.config/zh-vi-captions/caption-engine.txt，沒寫就預設 Soniox）
    private func chosenEngineKind() -> EngineKind {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zh-vi-captions/caption-engine.txt")
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return .soniox }
        let v = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // 存的是 rawValue（含中文說明），所以用前綴判斷；順序要先 gpt 再 mai，
        // 否則「GPT realtime…」會被當成不是 mai 而退回 soniox（存了等於沒存）。
        if v.hasPrefix("gpt") { return .gpt }
        if v.hasPrefix("mai") { return .mai }
        if v.hasPrefix("qwen") { return .local }   // "Qwen3-ASR 1.7B（本機）"
        return .soniox
    }

    private func rememberEngine(_ kind: EngineKind) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zh-vi-captions/caption-engine.txt")
        try? (kind.rawValue + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @objc private func switchEngine(_ sender: NSMenuItem) {
        guard !isCapturing else { return }
        guard let raw = sender.representedObject as? String,
              let kind = EngineKind(rawValue: raw) else { return }
        engine?.stop()
        engineKind = kind
        rememberEngine(kind)
        installEngine()
        statusLabel?.stringValue = "引擎：\(engineKind.rawValue)"
    }

    /// 目前選的翻譯模型。優先序：caption-mt-model.txt > deepinfra.env 的 DEEPINFRA_MODEL > 第一顆。
    private func currentMTModel() -> MTModel {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zh-vi-captions/caption-mt-model.txt")
        if let s = try? String(contentsOf: url, encoding: .utf8) {
            let id = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let m = Self.mtModels.first(where: { $0.id == id }) { return m }
        }
        let env = AppDelegate.loadEnv("deepinfra.env")
        if let id = env["DEEPINFRA_MODEL"], !id.isEmpty {
            // 2026-11-03：env 指到的模型若已被移除（例如舊的 Qwen3／Gemma），直接退回第一顆，
            // 不要像以前那樣「照那個 id 造一個 MTModel」——那等於從側門把已移除的模型放回來。
            return Self.mtModels.first(where: { $0.id == id }) ?? Self.mtModels[0]
        }
        return Self.mtModels[0]
    }

    private func rememberMTModel(_ id: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zh-vi-captions/caption-mt-model.txt")
        try? (id + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @objc private func switchMTModel(_ sender: NSMenuItem) {
        guard !isCapturing else { return }
        guard let id = sender.representedObject as? String else { return }
        rememberMTModel(id)
        for item in mtItems {
            item.state = ((item.representedObject as? String) == id) ? .on : .off
        }
        installEngine()
        let short = Self.mtModels.first(where: { $0.id == id })?.label ?? id
        statusLabel?.stringValue = "翻譯模型：\(short)"
    }

    private func makeEngine(_ kind: EngineKind) -> CaptionEngine? {
        switch kind {
        case .soniox:
            let key = loadKey()
            sonioxLog("engine: soniox key len=\(key.count)")
            guard !key.isEmpty else { return nil }
            return SonioxEngine(apiKey: key)
        case .mai, .gpt:
            let mai = AppDelegate.loadEnv("mai-transcribe.env")
            guard let endpoint = mai["MAI_ENDPOINT"], let key = mai["MAI_KEY"], !key.isEmpty,
                  let deployment = mai["MAI_DEPLOYMENT"] else {
                sonioxLog("engine: mai-transcribe.env 缺 MAI_ENDPOINT / MAI_KEY / MAI_DEPLOYMENT")
                return nil
            }
            let mt = currentMTModel()
            // GPT realtime 走同一個 Azure AIServices 資源（同一把 MAI_KEY），
            // 差別只有路徑與 deployment：/openai/v1/realtime?deployment=…&intent=transcription
            let oaiDeployment = mai["OAI_DEPLOYMENT"] ?? "gpt-live-transcribe"
            sonioxLog("engine: \(kind.rawValue) endpoint=\(endpoint) deployment=\(kind == .gpt ? oaiDeployment : deployment) mt=\(mt.id) provider=\(mt.provider.rawValue)")
            guard let translator = makeTranslator(mt) else { return nil }
            if kind == .gpt {
                sonioxLog("engine: gpt realtime deployment=\(oaiDeployment)（Azure OpenAI 相容路徑）")
                return MAIEngine(endpoint: endpoint, apiKey: key, deployment: oaiDeployment,
                                 translator: translator,
                                 realtimePath: "/openai/v1/realtime",
                                 realtimeQuery: "deployment=\(oaiDeployment)&intent=transcription",
                                 asrLabel: "gpt")
            }
            return MAIEngine(endpoint: endpoint, apiKey: key, deployment: deployment,
                             translator: translator,
                             asrLabel: "mai")
        case .local:
            // 本機 1.7B：辨識在地端服務，翻譯仍走「翻譯模型」那一顆。
            let mt = currentMTModel()
            guard let translator = makeTranslator(mt) else { return nil }
            sonioxLog("engine: local 1.7B url=ws://127.0.0.1:8791/asr mt=\(mt.id) provider=\(mt.provider.rawValue)")
            return LocalASREngine(translator: translator)
        }
    }

    /// 依「翻譯模型」選單建立翻譯器（MAI／GPT／本機三條路共用同一套挑選規則）。
    private func makeTranslator(_ mt: MTModel) -> MTTranslator? {
        switch mt.provider {
        case .deepinfra:
            let df = AppDelegate.loadEnv("deepinfra.env")
            guard let dfKey = df["DEEPINFRA_API_KEY"], !dfKey.isEmpty else {
                sonioxLog("engine: deepinfra.env 缺 DEEPINFRA_API_KEY")
                return nil
            }
            return DeepInfraTranslator(apiKey: dfKey, model: mt.id, noThinking: mt.noThinking)
        case .qwenMT:
            let ds = AppDelegate.loadEnv("dashscope.env")
            guard let dsKey = ds["DASHSCOPE_API_KEY"], !dsKey.isEmpty else {
                sonioxLog("engine: dashscope.env 缺 DASHSCOPE_API_KEY")
                return nil
            }
            return QwenMTTranslator(apiKey: dsKey, model: mt.id, label: mt.label)
        }
    }

    /// 讀 KEY=VALUE 形式的 secrets 檔（缺檔回空字典）
    static func loadEnv(_ file: String) -> [String: String] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zh-vi-captions/\(file)")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for line in content.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { continue }
            out[String(t[..<eq])] = String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        }
        return out
    }


    // MARK: - 選單列開關

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "字"
        let menu = NSMenu()
        startItem = NSMenuItem(title: "開始字幕", action: #selector(startCapture), keyEquivalent: "s")
        startItem.target = self
        stopItem = NSMenuItem(title: "停止字幕", action: #selector(stopCapture), keyEquivalent: ".")
        stopItem.target = self
        let shotsItem = NSMenuItem(title: "打開截圖資料夾", action: #selector(revealShots), keyEquivalent: "")
        shotsItem.target = self
        let quitItem = NSMenuItem(title: "結束", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(startItem)
        menu.addItem(stopItem)
        muteItem = NSMenuItem(title: "靜音麥克風", action: #selector(toggleMute), keyEquivalent: "m")
        muteItem.isEnabled = false
        menu.addItem(muteItem)
        menu.addItem(.separator())
        // 引擎：收音中不能換（換了會斷線），停止後才可切
        let engineMenu = NSMenu()
        engineItems = EngineKind.allCases.map { kind in
            let item = NSMenuItem(title: kind.rawValue, action: #selector(switchEngine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            item.state = (kind == engineKind) ? .on : .off
            engineMenu.addItem(item)
            return item
        }
        let engineRoot = NSMenuItem(title: "引擎", action: nil, keyEquivalent: "")
        engineRoot.submenu = engineMenu
        menu.addItem(engineRoot)
        // 翻譯模型（只影響 MAI 這條路）；收音中不能換，停止後才可按
        let mtMenu = NSMenu()
        let cur = currentMTModel()
        mtItems = Self.mtModels.map { m in
            let item = NSMenuItem(title: m.label, action: #selector(switchMTModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = m.id
            item.state = (m.id == cur.id) ? .on : .off
            mtMenu.addItem(item)
            return item
        }
        let mtRoot = NSMenuItem(title: "翻譯模型", action: nil, keyEquivalent: "")
        mtRoot.submenu = mtMenu
        mtRootItem = mtRoot
        // 開機時就套一次（選單可能在 installEngine 之後才建）
        mtRoot.title = (engineKind == .soniox) ? "翻譯模型（Soniox 自己翻，不用選）" : "翻譯模型"
        mtRoot.isEnabled = (engineKind != .soniox)
        menu.addItem(mtRoot)
        // 收音距離：音量沒過門檻的聲音換成靜音，旁人的人聲不送辨識（收音中也能切）
        let micMenu = NSMenu()
        micLevelItems = MicLevel.allCases.map { lv in
            let item = NSMenuItem(title: lv.label, action: #selector(switchMicLevel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = lv.rawValue
            item.state = (lv == MicControl.shared.level) ? .on : .off
            micMenu.addItem(item)
            return item
        }
        let micRoot = NSMenuItem(title: "收音距離", action: nil, keyEquivalent: "")
        micRoot.submenu = micMenu
        menu.addItem(micRoot)
        menu.addItem(.separator())
        menu.addItem(shotsItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    @objc private func startCapture() {
        guard !isCapturing else { return }
        guard let engine else {
            sonioxLog("start: 沒有可用引擎（secrets 檔不完整）")
            statusLabel.stringValue = "沒有可用引擎（看 log）"
            return
        }
        sonioxLog("user: 開始字幕（engine=\(engineKind.rawValue)）")
        setCapturing(true)
        Task {
            do { try await engine.start() } catch {
                sonioxLog("start failed: \(error)")
                await MainActor.run {
                    self.statusLabel.stringValue = "start failed: \(error)"
                    self.setCapturing(false)
                }
            }
        }
    }

    @objc private func switchMicLevel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let lv = MicLevel(rawValue: raw) else { return }
        MicControl.shared.level = lv
        for item in micLevelItems { item.state = (item === sender) ? .on : .off }
        sonioxLog("user: 收音距離 → \(lv.rawValue)")
    }

    @objc private func toggleMute() {
        guard isCapturing else { return }
        MicControl.shared.muted.toggle()
        applyMuteUI()
        sonioxLog("user: \(MicControl.shared.muted ? "靜音" : "取消靜音")")
    }

    private func applyMuteUI() {
        let m = MicControl.shared.muted
        muteItem.state = m ? .on : .off
        muteItem.title = m ? "取消靜音" : "靜音麥克風"
        statusItem.button?.title = isCapturing ? (m ? "字🔇" : "字●") : "字"
    }

    @objc private func stopCapture() {
        guard isCapturing else { return }
        guard let engine else { isCapturing = false; return }
        sonioxLog("user: 停止字幕")
        engine.stop()                       // 停止收音＋停止計數
        latePartialsUntil = Date().addingTimeInterval(3.0)   // 等本機 final（最多 3 秒）
        isCapturing = false                 // 一般情況不再接受 partial，但上面這個窗口例外
        share?.end()                        // 告訴分享頁「已停止」
        writeSnapshot(reason: "stop")       // 先寫最後一張（面板還顯示著）
        let s = engine.statsSnapshot()
        statusLabel.stringValue = "已停止（\(engineKind.rawValue)：\(s.3) 段 / 已翻 \(s.4) 字）"
        sonioxLog("停止後統計：sent_bytes=\(s.0) msgs=\(s.2) zh_tokens=\(s.3) vi_tokens=\(s.4)")
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        startItem.isEnabled = true
        stopItem.isEnabled = false
        statusItem.button?.title = "字"
        if engineKind == .local {
            // 本機 1.7B：final 與最後一句的譯文在停止後 1–2 秒才到，馬上收面板就永遠看不到譯文
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                guard let self, !self.isCapturing else { return }
                self.panel.orderOut(nil)
            }
        } else {
            panel.orderOut(nil)
        }
    }

    /// 閒置太久自動停止（Soniox 對「開著不講話」照收整段時間，所以空檔超過上限就斷線）。
    /// 和手動停止的差別：**面板不關**，讓使用者還看得到最後幾句。
    private func idleStop() {
        guard isCapturing, let engine else { return }
        sonioxLog("idle: UI 收到自動停止")
        engine.stop()
        isCapturing = false
        share?.end()
        writeSnapshot(reason: "idle")
        snapshotTimer?.invalidate()
        snapshotTimer = nil
        startItem.isEnabled = true
        stopItem.isEnabled = false
        statusItem.button?.title = "字"
        let minutes = Int(SonioxEngine.idleLimitFromDisk() / 60)
        statusLabel.stringValue = "閒置 \(minutes) 分鐘自動停止（已停止計費；面板留著可看）"
    }

    @objc private func revealShots() {
        NSWorkspace.shared.activateFileViewerSelecting([shotsDir])
    }
    @objc private func quit() {
        sonioxLog("user: 結束")
        engine.stop()
        if isCapturing { writeSnapshot(reason: "quit") }
        isCapturing = false
        snapshotTimer?.invalidate()
        NSApp.terminate(nil)
    }

    private func setCapturing(_ on: Bool) {
        isCapturing = on
        startItem.isEnabled = !on
        stopItem.isEnabled = on
        muteItem.isEnabled = on
        MicControl.shared.muted = false      // 每場都從沒靜音開始
        applyMuteUI()
        for item in engineItems { item.isEnabled = !on }   // 收音中不能換引擎
        for item in mtItems { item.isEnabled = !on }       // 同上：收音中不能換翻譯模型
        statusItem.button?.title = on ? "字●" : "字"
        if on {
            updateWrapWidth()
            // 每次開始都是全新一場：版面與文字歸零
            origColumn?.reset(); transColumn?.reset()
            origView?.reset(); transView?.reset()
            lastOrig = ""; lastTrans = ""; lastFullOrigChars = 0; lastFullTransChars = 0
            origLabel.stringValue = ""
            transLabel.stringValue = ""
            pruneStateFile(force: true)   // 每次開始時清掉超過保留時數的舊紀錄
            panel.orderFrontRegardless()
            statusLabel.stringValue = "啟動中…"
            snapshotTimer?.invalidate()
            snapshotTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.writeSnapshot(reason: "tick")
            }
        } else {
            snapshotTimer?.invalidate()
            snapshotTimer = nil
            // 本機 1.7B 的 final 比「停止」晚約 1 秒；太早收面板就看不到整句（實測只留半句）。
            if engineKind == .local {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                    guard let self, !self.isCapturing else { return }
                    self.panel.orderOut(nil)
                }
            } else {
                panel.orderOut(nil)
            }
        }
    }

    // MARK: - 文字區幾何（靠左、固定比例寬）

    private func updateWrapWidth() {
        guard let container = panel?.contentView, origLabel != nil else { return }
        let g = textGeometry(for: panel.frame.width)
        origLeading?.constant = g.lead
        origTrailing?.constant = g.trail
        transLeading?.constant = g.lead
        transTrailing?.constant = g.trail
        statusLeading?.constant = g.lead
        statusTrailing?.constant = g.trail
        origLabel.preferredMaxLayoutWidth = g.wrap
        transLabel.preferredMaxLayoutWidth = g.wrap
        origColumn?.updateWrapWidth(g.wrap)
        transColumn?.updateWrapWidth(g.wrap)
        let pad = charPad()
        barLeading?.constant = g.lead - pad
        barWidth?.constant = g.wrap + pad * 2
        container.layoutSubtreeIfNeeded()
    }

    private func neededLines(_ text: String, font: NSFont, mode: NSLineBreakMode, width: CGFloat) -> Double {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = mode
        let attr = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: para])
        let r = attr.boundingRect(with: NSSize(width: max(50, width), height: 100000),
                                  options: [.usesLineFragmentOrigin, .usesFontLeading])
        let lh = font.ascender - font.descender + font.leading
        return Double(r.height / lh)
    }

    // MARK: - 快照（給外部 watcher 看畫面，不需螢幕錄製權限）

    private func writeSnapshot(reason: String) {
        guard let container = panel.contentView else { return }
        // 上推動畫進行中拍到的會是滑到一半的畫面（而且 3 行內容會讓 needed_lines 顯示 3）
        // → 等動畫結束（onFinish）再拍
        if origView?.isAnimating == true || transView?.isAnimating == true { return }
        updateWrapWidth()
        container.layoutSubtreeIfNeeded()

        let origNeeded = neededLines(origLabel.stringValue, font: origLabel.font!, mode: origLabel.lineBreakMode, width: origLabel.preferredMaxLayoutWidth)
        let transNeeded = neededLines(transLabel.stringValue, font: transLabel.font!, mode: transLabel.lineBreakMode, width: transLabel.preferredMaxLayoutWidth)

        var pngPath = ""
        if let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) {
            container.cacheDisplay(in: container.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                panelSeq += 1
                let name = String(format: "panel-%06d.png", panelSeq)
                try? png.write(to: shotsDir.appendingPathComponent(name))
                pngPath = name
            }
        }

        let stats = engine?.statsSnapshot() ?? (0, 0, 0, 0, 0)
        let entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "reason": reason,
            "capturing": isCapturing,
            "panel_w": Double(container.bounds.width),
            "wrap_w": Double(origLabel.preferredMaxLayoutWidth),
            "orig": lastOrig,
            "trans": lastTrans,
            "orig_shown_chars": lastOrig.count,
            "trans_shown_chars": lastTrans.count,
            "orig_full_chars": lastFullOrigChars,
            "trans_full_chars": lastFullTransChars,
            "orig_lines": origColumn?.displayedLineCount ?? 0,
            "trans_lines": transColumn?.displayedLineCount ?? 0,
            "orig_pushes": origColumn?.pushCount ?? 0,
            "trans_pushes": transColumn?.pushCount ?? 0,
            "dwell_violations": (origColumn?.dwellViolations ?? 0) + (transColumn?.dwellViolations ?? 0),
            "inplace_corrections": (origColumn?.inPlaceCorrections ?? 0) + (transColumn?.inPlaceCorrections ?? 0),
            "skipped_revisions": (origColumn?.skippedRevisions ?? 0) + (transColumn?.skippedRevisions ?? 0),
            "utt_zh_chars": engine?.lastUttZhChars ?? 0,
            "utt_vi_chars": engine?.lastUttViChars ?? 0,
            "sentences": engine?.sentenceCount ?? 0,
            "orig_needed_lines": origNeeded,
            "orig_box_lines": 2.0,
            "trans_needed_lines": transNeeded,
            "trans_box_lines": 2.0,
            "sent_bytes": stats.0,
            "sent_seconds": Double(stats.1) / 24000.0,
            "msgs": stats.2,
            "zh_tokens": stats.3,
            "vi_tokens": stats.4,
            "trans_lang_errors": engine?.mistranslatedTransTokens ?? 0,
            "png": pngPath
        ]
        if let data = try? JSONSerialization.data(withJSONObject: entry),
           let line = String(data: data, encoding: .utf8) {
            if let handle = try? FileHandle(forWritingTo: stateFile) {
                handle.seekToEndOfFile()
                handle.write(Data((line + "\n").utf8))
                try? handle.close()
            } else {
                FileManager.default.createFile(atPath: stateFile.path, contents: Data((line + "\n").utf8))
            }
        }
        pruneShots()
        pruneStateFile()
    }

    /// panel 與 screen 分開、各自按修改時間保留（修正舊版依檔名排序導致 panel 被先刪光的 bug）
    private func pruneShots() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: shotsDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        func modDate(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        for (prefix, keep) in [("panel-", 40)] {
            let group = files.filter { $0.lastPathComponent.hasPrefix(prefix) }
                .sorted { modDate($0) < modDate($1) }
            if group.count > keep {
                for url in group.prefix(group.count - keep) { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    private func captureScreenIfAllowed() {
        // 已停用：不再碰螢幕錄製
    }

    /// state.jsonl 只保留最近 8 小時；每 10 分鐘檢查一次，開始時強制一次。
    private func pruneStateFile(force: Bool = false) {
        let now = Date()
        if !force, now.timeIntervalSince(lastStatePrune) < 600 { return }
        lastStatePrune = now
        guard let content = try? String(contentsOf: stateFile, encoding: .utf8) else { return }
        let cutoff = now.addingTimeInterval(-stateRetentionHours * 3600)
        let iso = ISO8601DateFormatter()
        var kept: [String] = []
        var dropped = 0
        for line in content.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ts = obj["ts"] as? String,
                  let t = iso.date(from: ts) else { continue }
            if t >= cutoff { kept.append(String(line)) } else { dropped += 1 }
        }
        if dropped > 0 {
            try? (kept.joined(separator: "\n") + "\n").write(to: stateFile, atomically: true, encoding: .utf8)
            sonioxLog("state.jsonl 修剪：移除 \(dropped) 筆超過 \(Int(stateRetentionHours)) 小時的紀錄，保留 \(kept.count) 筆")
        }
    }

    // MARK: - 金鑰 / 面板

    private func loadKey() -> String {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/zh-vi-captions/soniox.env")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        for line in content.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 && parts[0] == "SONIOX_API_KEY" {
                return String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }

    private func setupPanel() {
        let screen = NSScreen.main
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // 面板不要壓到 Dock：底部對齊 visibleFrame.minY
        let visible = screen?.visibleFrame ?? screenFrame
        let frame = NSRect(x: screenFrame.minX, y: visible.minY, width: screenFrame.width, height: panelHeight)
        panel = NSPanel(contentRect: frame,
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        let container = NSView(frame: NSRect(x: 0, y: 0, width: frame.width, height: panelHeight))
        container.autoresizingMask = [.width, .height]
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor   // 黑底改由下方橫條負責（不再滿版）
        panel.contentView = container

        // 黑底橫條：寬度 = 文字區 + 左右各一個字，靠左對齊（滿版看起來不協調）
        barView = NSView()
        barView.wantsLayer = true
        barView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.74).cgColor
        barView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(barView)

        // 顯示層：每欄一個裁切框 + 3 行高的 label；整行被推掉時平滑上推
        origView = CaptionColumnView(font: NSFont.systemFont(ofSize: 22, weight: .semibold),
                                     original: zhOriginalColor, translation: zhTranslationColor,
                                     visibleLines: Int(displayLines))
        transView = CaptionColumnView(font: NSFont.systemFont(ofSize: 22, weight: .semibold),   // 越南文原本 36pt（比中文大），與中文同大小
                                      original: viOriginalColor, translation: viTranslationColor,
                                      visibleLines: Int(displayLines))
        // 動畫結束才拍快照（滑到一半的畫面沒有診斷價值）
        origView.onFinish = { [weak self] in self?.writeSnapshot(reason: "push") }
        transView.onFinish = { [weak self] in self?.writeSnapshot(reason: "push") }
        origLabel = origView.label
        transLabel = transView.label
        statusLabel = makeLabel(size: 11, color: NSColor(calibratedWhite: 0.75, alpha: 1.0))

        // 文字區幾何：靠左、寬度固定比例（先給寬度，避免 Auto Layout 依內容把面板撐寬）
        let geo = textGeometry(for: frame.width)
        let lead = geo.lead, trail = geo.trail, wrap = geo.wrap
        origLabel.preferredMaxLayoutWidth = wrap
        transLabel.preferredMaxLayoutWidth = wrap
        // 行式排版：中越各兩行；左起逐字往右長、行滿整行上推、已顯示的行不再重排
        origColumn = LineColumn(font: origLabel.font!, wrapWidth: wrap, maxLines: Int(displayLines))
        transColumn = LineColumn(font: transLabel.font!, wrapWidth: wrap, maxLines: Int(displayLines))
        transColumn.holdLastPartialWord = true    // 越南文：等整個詞到齊才顯示
        transColumn.wordWrap = true               // 越南文：斷行不切開單字

        for v in [origView.clip, transView.clip, statusLabel!] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        origLeading = origView.clip.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: lead)
        origTrailing = origView.clip.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: trail)
        transLeading = transView.clip.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: lead)
        transTrailing = transView.clip.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: trail)
        statusLeading = statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: lead)
        statusTrailing = statusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: trail)
        // 黑底橫條：置中、寬度 = 文字區 + 左右各一個字（文字區幾何改變時一起更新）
        let pad = charPad()
        barLeading = barView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: lead - pad)
        barWidth = barView.widthAnchor.constraint(equalToConstant: wrap + pad * 2)
        NSLayoutConstraint.activate([
            barLeading, barWidth,
            barView.topAnchor.constraint(equalTo: container.topAnchor),
            barView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        // 裁切框高度＝可見行數 × 行高（剛好兩行）；文字垂直位置沿用原值，不要跟著盒子變
        NSLayoutConstraint.activate([
            origLeading, origTrailing,
            origView.clip.topAnchor.constraint(equalTo: container.topAnchor, constant: origTextTop),
            origView.clip.heightAnchor.constraint(equalToConstant: origView.clipHeight),

            transLeading, transTrailing,
            transView.clip.topAnchor.constraint(equalTo: container.topAnchor, constant: transTextTop),
            transView.clip.heightAnchor.constraint(equalToConstant: transView.clipHeight),

            statusLeading, statusTrailing,
            statusLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            statusLabel.heightAnchor.constraint(equalToConstant: 14),
        ])
        origLabel.stringValue = ""
        transLabel.stringValue = ""
        statusLabel.stringValue = "待機（選單列「字」→ 開始字幕）"
        panel.setFrame(frame, display: false)
        sonioxLog("panel 幾何: 螢幕=\(Int(screenFrame.width))x\(Int(screenFrame.height)) visibleFrame=\(Int(visible.minX)),\(Int(visible.minY)),\(Int(visible.width)),\(Int(visible.height)) → 面板 origin=(\(Int(frame.minX)),\(Int(frame.minY))) size=\(Int(frame.width))x\(Int(frame.height)) 文字區 left=\(Int(lead)) width=\(Int(wrap)) 黑底橫條 left=\(Int(lead - pad)) width=\(Int(wrap + pad * 2))（靠左對齊、每欄 \(Int(displayLines)) 行；裁切框 中\(Int(origView.clipHeight))pt/越\(Int(transView.clipHeight))pt、行高 中\(origView.lineHeight)/越\(transView.lineHeight)、上推 \(Int(origView.animationDuration * 1000))ms）")
    }

    private func makeLabel(size: CGFloat, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = NSFont.systemFont(ofSize: size, weight: .semibold)
        l.textColor = color
        l.alignment = .left
        l.usesSingleLineMode = false
        l.maximumNumberOfLines = 2
        // 斷行由 LineColumn 決定（已凍結），不讓 AppKit 再自己重排
        l.lineBreakMode = .byClipping
        l.cell?.wraps = false
        l.cell?.isScrollable = false
        return l
    }
}
