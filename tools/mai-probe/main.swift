import Foundation
import AppKit

/// 離屏探針：用檔案當麥克風，跑真正的 MAIEngine（MAI 辨識 + DeepInfra 翻譯）。
/// 用法：mai-probe <raw-pcm16-24k-mono 檔> [等待秒數]
/// 驗的是「同一條管線」，不是另一支示範程式。

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: mai-probe <pcm16 24k mono raw> [timeout_s]")
    exit(2)
}
let path = args[1]
let timeout = args.count > 2 ? Double(args[2]) ?? 60 : 60

let env = AppDelegate_secrets()
guard let endpoint = env["MAI_ENDPOINT"], let key = env["MAI_KEY"],
      let deployment = env["MAI_DEPLOYMENT"],
      let dfKey = env["DEEPINFRA_API_KEY"] else {
    print("missing secrets (mai-transcribe.env / deepinfra.env)")
    exit(2)
}
let model = env["DEEPINFRA_MODEL"] ?? "deepseek-ai/DeepSeek-V4-Flash"

let source: FilePCM16Source
do { source = try FilePCM16Source(path: path) } catch {
    print("cannot read \(path): \(error)"); exit(2)
}

let translator = DeepInfraTranslator(apiKey: dfKey, model: model)
let engine = MAIEngine(endpoint: endpoint, apiKey: key, deployment: deployment,
                       translator: translator, source: source)

var lastZh = ""
var lastVi = ""
var firstZhAt: Double?
var firstViAt: Double?
let started = Date()
engine.onStatus = { s in
    print(String(format: "[%5.2fs] STATUS %@", Date().timeIntervalSince(started), s))
}
engine.onPartial = { zh, vi in
    let t = Date().timeIntervalSince(started)
    if firstZhAt == nil, !zh.text.isEmpty { firstZhAt = t; print(String(format: "[%5.2fs] 中文欄首字", t)) }
    if firstViAt == nil, !vi.text.isEmpty { firstViAt = t; print(String(format: "[%5.2fs] 越南文欄首字", t)) }
    // 只印有變化的那幾次，避免洗版
    if zh.text != lastZh || vi.text != lastVi {
        lastZh = zh.text
        lastVi = vi.text
        print(String(format: "\n[%5.2fs] ---- 畫面 ----", Date().timeIntervalSince(started)))
        print("  ZH 原文/譯文: \(zh.text)")
        print("  VI 原文/譯文: \(vi.text)")
    }
}

Task {
    do { try await engine.start() } catch {
        print("start failed: \(error)"); exit(1)
    }
}

// 跑固定時間後收工（比檔案長度多留時間給翻譯）
DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
    engine.stop()
    let s = engine.statsSnapshot()
    print("\n==== 結束 ====")
    print("sent \(s.0) bytes / \(String(format: "%.1f", Double(s.1) / 24000))s, msgs \(s.2), segments \(s.3), translated chars \(s.4)")
    print("translator: calls=\(translator.callCount) fails=\(translator.failCount) avg=\(Int(translator.totalMillis / Double(max(1, translator.callCount))))ms tokens in/out=\(translator.totalPromptTokens)/\(translator.totalCompletionTokens)")
    print("最後 ZH: \(lastZh)")
    print("最後 VI: \(lastVi)")
    print(String(format: "時間：中文欄首字 %@、越南文欄首字 %@", firstZhAt.map { String(format: "%.2fs", $0) } ?? "—",
                 firstViAt.map { String(format: "%.2fs", $0) } ?? "—"))
    exit(0)
}

RunLoop.main.run()

func AppDelegate_secrets() -> [String: String] {
    var out: [String: String] = [:]
    for file in ["mai-transcribe.env", "deepinfra.env"] {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/zh-vi-captions/\(file)")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
        for line in content.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { continue }
            out[String(t[..<eq])] = String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        }
    }
    return out
}
