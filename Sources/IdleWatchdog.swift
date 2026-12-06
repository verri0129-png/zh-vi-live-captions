import Foundation

/// 閒置看門狗：一段時間沒有「活動訊號」就回呼一次。
///
/// 為什麼要獨立成一個類別：判時邏輯要能離屏測試（不需要麥克風、不需要真的連 Soniox）。
/// 這裡只做計時與判定，實際要停止什麼由呼叫端決定（字幕 App 是停止收音）。
final class IdleWatchdog {
    private let lock = NSLock()
    private var lastActivity = Date()
    private var timer: DispatchSourceTimer?
    private let tick: TimeInterval
    /// 閒置上限（秒）。0 或負數＝停用。
    private(set) var limit: TimeInterval = 0
    private let onFire: () -> Void

    init(tick: TimeInterval = 5, onFire: @escaping () -> Void) {
        self.tick = tick
        self.onFire = onFire
    }

    deinit { stop() }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return timer != nil
    }

    /// 開始計時；limit <= 0 直接不啟用（回傳 false）。
    @discardableResult
    func start(limit: TimeInterval) -> Bool {
        stop()
        guard limit > 0 else { return false }
        lock.lock()
        self.limit = limit
        lastActivity = Date()
        lock.unlock()

        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + tick, repeating: tick)
        t.setEventHandler { [weak self] in self?.tickOnce() }
        t.resume()
        lock.lock(); timer = t; lock.unlock()
        return true
    }

    func stop() {
        lock.lock()
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    /// 標記「剛剛有活動」：閒置計時歸零。
    func touch() {
        lock.lock(); lastActivity = Date(); lock.unlock()
    }

    /// 距離最後一次活動幾秒（測試與 log 用）
    func idleSeconds(now: Date = Date()) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return now.timeIntervalSince(lastActivity)
    }

    /// 到了沒（純判定，給測試用）
    static func shouldFire(now: Date, lastActivity: Date, limit: TimeInterval) -> Bool {
        limit > 0 && now.timeIntervalSince(lastActivity) >= limit
    }

    private func tickOnce() {
        lock.lock()
        let last = lastActivity
        let lim = limit
        lock.unlock()
        guard Self.shouldFire(now: Date(), lastActivity: last, limit: lim) else { return }
        stop()
        onFire()
    }
}
