import AVFoundation

/// Keeps CarWithin running after the user leaves the app or locks the phone.
///
/// iOS suspends a backgrounded app about 10 seconds after it stops doing declared background
/// work, which kills the CarPlay session, the browser receiver and every socket. CarPlay audio
/// only runs while the iPhone actually plays sound, and Picture in Picture is not shown on the
/// lock screen. Looping silent audio counts as playback for the `audio` background mode.
///
/// It starts in the foreground before requesting CarPlay and stays active for the session.
/// Waiting for the app to resign active can fail once the virtual CarAudio route is selected.
/// It uses `AVAudioPlayer` rather than a second
/// `AVAudioEngine`: an extra engine that restarted on configuration changes stalled every CarPlay
/// audio stream SETUP for ~8 s and broke the connection. It never changes an audio session
/// category that CarPlay audio or PiP has already chosen.
///
/// The shared audio session is the weak point: when the last CarPlay audio stream ends (a
/// navigation prompt, paused music) `CarPlayAudio` used to deactivate the session, which also
/// stopped this player, and the app was suspended ~10 s later. `CarPlayAudio` now checks
/// `holdsAudioSession` before deactivating, and a watchdog restarts the player if anything
/// else stops it.
final class BackgroundKeepAlive {
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var restarts = 0
    private(set) var isRunning = false
    var onLog: ((String) -> Void)?

    private static let lock = NSLock()
    private static var holding = false
    /// True while the keep-alive needs the shared audio session active. Read from any queue.
    static var holdsAudioSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return holding
    }
    private static func setHolding(_ value: Bool) { lock.lock(); holding = value; lock.unlock() }

    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return true }
        Self.setHolding(true)
        // build 61：失败不能一次就放弃。熊猫 1.0.7 真机日志里 33 次保活有 7 次失败
        // （「无法与帮助程序通信」「OSStatus -50、类别/路由为空」），都是音频服务瞬时不可用。
        // 原来一次失败就返回 false，上层 backgrounded() 会据此判定「不能后台运行」并 stop() 整个投屏。
        isRunning = true; restarts = 0
        let ok = play(reason: nil)
        installObservers()
        if !ok { scheduleRetry() }
        return ok
    }

    /// 音频服务抖动时的非阻塞重试：0.5 秒一次，与看门狗互补。
    private func scheduleRetry() {
        guard isRunning else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isRunning, self.player?.isPlaying != true else { return }
            self.revive(reason: CWL("启动失败后重试"))
        }
    }


    private func installObservers() {
        guard observers.isEmpty, watchdog == nil else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                // Resume whether or not iOS sets shouldResume: staying silent means being suspended.
                self?.revive(reason: CWL("音频中断结束"))
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                // Every player is invalid after a media services reset; build a new one.
                self?.player = nil
                self?.revive(reason: CWL("系统媒体服务重置"))
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isRunning else { return }
                if self.carPlayHoldsRoute { self.player?.stop(); self.player = nil; return }
                guard self.player?.isPlaying != true else { return }
                self.revive(reason: CWL("音频路由变化"))
            }
        ]
        // Catches every other way the player can be stopped (session deactivated, category change).
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.isRunning else { return }
            if self.carPlayHoldsRoute { self.player?.stop(); self.player = nil; return }
            guard self.player?.isPlaying != true else { return }
            self.revive(reason: CWL("检测到静音播放已停止"))
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        if player?.isPlaying == true { onLog?(CWL("后台保持已开启")) }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        Self.setHolding(false)
        watchdog?.invalidate(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        CarPlayAudio.endMediaSession()
        onLog?(CWL("后台保持已关闭"))
    }

    private func revive(reason: String) {
        guard isRunning else { return }
        restarts += 1
        let ok = play(reason: reason)
        // Log the first few and then every 10th so a flapping session cannot flood the log.
        if restarts <= 3 || restarts % 10 == 0 {
            onLog?(ok ? CWL("后台保持已恢复（{1}，第 {2} 次）", [String(describing: reason), String(describing: restarts)]) : CWL("后台保持恢复失败（{1}）", [String(describing: reason)]))
        }
    }

    /// CarPlay 接管音频路由时，静音保活既抢不到播放权，又会把 CarPlay 的会话打断：
    /// 真机日志里就是「系统拒绝播放（路由 CarAudio）」连刷，随后整场投屏被重启。
    /// 这种情况本身已经说明 App 有音频会话在跑，保活目的达到了，直接跳过。
    private var carPlayHoldsRoute: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType.rawValue == "CarAudio" }
    }

    private func play(reason: String?) -> Bool {
        if carPlayHoldsRoute {
            // build 95：路由被 CarPlay 占着时，绝不能什么都不做就返回。
            // build 94 就是这么干的，结果 AVAudioSession 从头到尾没被激活过一次，
            // CarPlay 在 SETUP 之后就不肯再发音频流 SETUP / RECORD（真机日志：20:39:55 之后
            // 只剩 408，没有 RECORD、没有一帧视频），画面全黑、车机 6 秒后回收。
            // 正确做法：会话照旧建好激活（CarPlay 要看到它有音频会话），只是不去调 play() 抢播放。
            player?.stop(); player = nil
            do {
                let session = AVAudioSession.sharedInstance()
                if session.category != .playback && session.category != .playAndRecord {
                    try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                }
                try session.setActive(true)
            } catch {
                if reason == nil { onLog?(CWL("后台保持开启失败（CarPlay 占路由）：{1}", [String(describing: error.localizedDescription)])) }
                return false
            }
            if reason == nil || restarts <= 3 {
                onLog?(CWL("CarPlay 已占用音频路由：会话保持激活，静音播放交给 CarPlay"))
            }
            return true
        }
        do {
            let session = AVAudioSession.sharedInstance()
            if reason == nil {
                onLog?(CWL("后台保持准备：类别 {1}，模式 {2}，选项 {3}，路由 {4}", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
            }
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                // CarPlay playback may have selected this category without mixing. Silent
                // keep-alive must not request exclusive audio focus from the source iPhone.
                try session.setCategory(.playback, mode: session.mode,
                                        options: session.categoryOptions.union(.mixWithOthers))
            }
            try session.setActive(true)
            let player = try player ?? AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.volume = 0
            self.player = player
            guard player.play() else {
                self.player = nil
                if reason == nil {
                    onLog?(CWL("后台保持开启失败：系统拒绝播放（类别 {1}，模式 {2}，选项 {3}，路由 {4}）", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
                }
                return false
            }
            return true
        } catch {
            if reason == nil { onLog?(CWL("后台保持开启失败：{1}", [String(describing: error.localizedDescription)])) }
            return false
        }
    }

    /// One second of 8 kHz mono 16-bit silence.
    private static let silentWAV: Data = {
        let rate: UInt32 = 8_000, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }()

    deinit { stop() }
}
