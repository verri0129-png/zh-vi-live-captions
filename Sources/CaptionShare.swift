import Foundation

/// 把畫面上的字幕推到 Cloudflare Worker，讓別人用一個網址就能看到（可選功能）。
///
/// 設定檔：`~/.config/zh-vi-captions/caption-share.env`
/// ```
/// CAPTION_SHARE_URL=https://…/push
/// CAPTION_SHARE_TOKEN=…
/// ```
/// 檔案不存在或內容不全 → 整個功能停用，行為與原本完全相同（不影響錄音、不影響畫面）。
/// 送失敗一律靜默（只在 log 記一次，最多 30 秒一次），因為分享不該影響字幕本身。
final class CaptionShare {
    private let url: URL
    private let token: String
    private var pending: (zh: String, vi: String)?
    private var inFlight = false
    private var lastSentAt = Date.distantPast
    private var lastErrorLogAt = Date.distantPast
    /// 最多每秒送 4 次（Soniox 一秒可能更新 3 次，再多也只是浪費）
    private let minGap: TimeInterval = 0.25

    init?() {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/zh-vi-captions/caption-share.env")
        guard let text = try? String(contentsOf: path, encoding: .utf8) else { return nil }
        var urlString = "", token = ""
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if key == "CAPTION_SHARE_URL" { urlString = value }
            if key == "CAPTION_SHARE_TOKEN" { token = value }
        }
        guard let u = URL(string: urlString), u.scheme == "https", !token.isEmpty else { return nil }
        self.url = u
        self.token = token
        sonioxLog("share: 已啟用，推送目標 \(urlString)")
    }

    /// 更新要分享的內容（會節流；送不出去就等下一次，畫面不受影響）
    func update(zh: String, vi: String) {
        pending = (zh, vi)
        pump()
    }

    /// 停止字幕時告訴對方「已停止」，讓網頁顯示狀態而不是一直停在最後一句
    func end() {
        let last = pending ?? (zh: "", vi: "")
        pending = nil
        send(zh: last.zh, vi: last.vi, ended: true)
    }

    private func pump() {
        guard !inFlight, let p = pending else { return }
        let now = Date()
        if now.timeIntervalSince(lastSentAt) < minGap {
            DispatchQueue.main.asyncAfter(deadline: .now() + minGap) { [weak self] in self?.pump() }
            return
        }
        pending = nil
        send(zh: p.zh, vi: p.vi, ended: false)
    }

    private func send(zh: String, vi: String, ended: Bool) {
        inFlight = true
        lastSentAt = Date()
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: "X-Caption-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["zh": zh, "vi": vi, "ended": ended])
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                var problem: String?
                if let err { problem = err.localizedDescription }
                else if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { problem = "HTTP \(http.statusCode)" }
                if let problem, Date().timeIntervalSince(self.lastErrorLogAt) > 30 {
                    self.lastErrorLogAt = Date()
                    sonioxLog("share push 失敗：\(problem)")
                }
                self.pump()
            }
        }.resume()
    }
}
