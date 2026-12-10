import CoreImage
import Foundation
import ImageIO
import VideoToolbox

/// Runs codecs and UDP writes off the CarPlay receive queue.
final class NinebotOutput {
    static let width = 848
    static let height = 480
    static let fps = 30
    static let sevenInchFormat = (width: 1024, height: 600, fps: 25)
    static let fourThreeFormat = (width: 480, height: 272, fps: 10)

    private static let reportKey = "ninebot43LastProjectionReport"
    static var lastProjectionReport: String? { UserDefaults.standard.string(forKey: reportKey) }

    enum Mode {
        case fiveInch, sevenInch, fourThreeInch
    }

    /// Use the same source port, packet and reply parser as a running session.
    static func verifyInstrument(localIP: String, targetIP: String, mode: Mode) -> Bool {
        do {
            let port = NinebotH264Packetizer.controlPort
            let socket = try NinebotUDPSocket(localIP: localIP, localPort: port, remoteIP: targetIP, remotePort: port)
            defer { socket.close() }
            let counter = UInt32.random(in: 1...UInt32.max)
            let packet = mode == .fourThreeInch ? NinebotJPEGPacketizer.heartbeat(counter: counter)
                                               : NinebotH264Packetizer.heartbeat(counter: counter)
            try socket.send(packet, retryOnBackpressure: false)
            let deadline = ProcessInfo.processInfo.systemUptime + 0.6
            while ProcessInfo.processInfo.systemUptime < deadline {
                if let response = try socket.receive() {
                    let reply = mode == .sevenInch ? NinebotH264Packetizer.sevenInchHeartbeatReply(response)?.counter
                                                  : NinebotH264Packetizer.heartbeatReplyCounter(response)
                    if reply == counter { return true }
                } else {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
        } catch { return false }
        return false
    }

    private let queue = DispatchQueue(label: "CarWithin.ninebot", qos: .userInitiated)
    private var session: Session?

    private var bmsImage: CGImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsImage = image; bmsConfiguration = configuration
        let current = session
        queue.async { current?.setBMSOverlay(image, configuration: configuration) }
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, mode: Mode, onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void, requestKeyframe: @escaping () -> Void,
               currentWiFiAddress: (() -> String?)? = nil, waitsForNavigationAfterLoss: Bool = false, requestNavigation: (() -> Void)? = nil, onTransportRecovered: ((String) -> Void)? = nil) {
        stop()
        let next = Session(queue: queue, mode: mode, targetAddress: targetAddress, onState: onState, onLog: onLog,
                           requestKeyframe: requestKeyframe, currentWiFiAddress: currentWiFiAddress,
                           waitsForNavigationAfterLoss: waitsForNavigationAfterLoss, requestNavigation: requestNavigation,
                           onTransportRecovered: onTransportRecovered)
        session = next
        let overlay = bmsImage, configuration = bmsConfiguration
        queue.async {
            next.setBMSOverlay(overlay, configuration: configuration)
            next.start(localAddress)
        }
    }

    func navigationConfirmed() {
        let current = session
        queue.async { current?.navigationConfirmed() }
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let mode: Mode
        var sevenInch: Bool { mode == .sevenInch }
        var usesJPEG: Bool { mode == .fourThreeInch }
        private var kcp: NinebotKCPVideo?
        /// 当前 KCP 会话号。NinebotKCPVideo 本身不保存，用它判断仪表是否换了会话。
        private var kcpConversation: UInt32?
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let targetAddress: String
        private let currentWiFiAddress: (() -> String?)?
        private let waitsForNavigationAfterLoss: Bool
        private let requestNavigation: (() -> Void)?
        private let onTransportRecovered: ((String) -> Void)?
        private var lastNavigationConfirmation = -Double.infinity
        private var recoveryAt: Double?
        private var recoveryNeedsNavigation = false
        private var waitingForRecoveryReply = false
        private var boundAddress: String?
        private var recoveryAttempt = 0
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private var timer: DispatchSourceTimer?
        private var video: NinebotUDPSocket?
        private var control: NinebotUDPSocket?
        private let packetizer = NinebotH264Packetizer()
        private lazy var jpegPacketizer = NinebotJPEGPacketizer()
        private var jpegTimestamp: UInt32 = 0
        private var jpegFramesSent = 0
        private var jpegFramesDropped = 0
        private var pendingJPEGInputTime: TimeInterval?
        private var lastJPEGDeliveryMS: Int?
        private var lastJPEGReport = 0.0
        // JPEG 与 KCP 接收端都必须先回应「当前 socket 上刚发出的」探测，视频才开始。
        private static let replyTimeout: TimeInterval = 4
        /// 恢复重试的退避阶梯（秒）。车不在附近时会一直重试，固定 2 秒会把电耗光：
        /// 实测一小时 581 次、141 次蓝牙连接。逐级拉长到 30 秒封顶，收到回应后立刻重置。
        private static let recoveryDelays: [TimeInterval] = [1.5, 3, 5, 10, 20, 30]
        private var pendingHeartbeats: [UInt32: TimeInterval] = [:]
        private var startupRetries = 0
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private let canvas = InstrumentVideoCanvas()
        private var fresh = false
        private var origin = ProcessInfo.processInfo.systemUptime
        private var lastFrame = -Double.infinity
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        /// 连续解码失败次数。第一次失败时立刻重建解码器（关键帧通常 80 ms 内就到），
        /// 只有连续失败（例如锁屏过渡期 VideoToolbox 真的不可用）才启用 0.5 秒节流。
        private var codecFailureStreak = 0
        /// 上次成功解出画面的时间，用于统计"卡了多久、多久卡一次"。
        private var lastDecodedAt = 0.0
        private var nextHeartbeat = 0.0
        private var counter: UInt32 = 0
        private var lastReply: Double?
        private var sentPicture = false
        private var acknowledgedVideo = false
        private var nextVideoFrame = 0.0
        private var jpegSendScheduled = false
        private var status = ""

        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            canvas.setBMSOverlay(image, configuration: configuration)
            fresh = true
            scheduleFreshJPEG()
        }

        init(queue: DispatchQueue, mode: Mode, targetAddress: String,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void, currentWiFiAddress: (() -> String?)?,
             waitsForNavigationAfterLoss: Bool, requestNavigation: (() -> Void)?, onTransportRecovered: ((String) -> Void)?) {
            self.queue = queue
            self.mode = mode
            self.targetAddress = targetAddress
            self.currentWiFiAddress = currentWiFiAddress
            self.waitsForNavigationAfterLoss = waitsForNavigationAfterLoss
            self.requestNavigation = requestNavigation
            self.onTransportRecovered = onTransportRecovered
            if mode == .fourThreeInch { counter = .max }
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func start(_ local: String) {
            guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
            do {
                try openTransport(local)
                report(sevenInch ? CWL("等待九号 7 寸仪表回应…") : CWL("等待九号仪表回应…"))
                switch mode {
                case .fourThreeInch: onLog(CWL("九号 4.3 寸：JPEG/RTP UDP 5012 · RTCP UDP 5013 · 480×272 · 最高 10 FPS"))
                case .sevenInch: onLog(CWL("九号 7 寸：KCP/UDP 5012 · RTCP/UDP 5013 · 1024×600 · H.264 Baseline 3.1 · 25 FPS"))
                case .fiveInch: onLog(CWL("九号 5 寸：UDP 5012/5013 · 848×480 · H.264 Baseline · 30 FPS"))
                }
                scheduleTicks()
            } catch let error as NinebotSocketError where startupRetries < 8 &&
                    ((mode == .fiveInch && error.isAddressInUse) || (usesJPEG && (error.isTransient || error.isRoutingError))) {
                startupRetries += 1
                if startupRetries == 1 {
                    onLog(error.localizedDescription)
                }
                report(error.isAddressInUse ? CWL("投屏端口正在使用，正在等待释放…") : CWL("未收到仪表回应，请检查 Wi-Fi 和仪表 IP。"))
                queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self else { return }
                    if self.mode == .fiveInch, let currentWiFiAddress = self.currentWiFiAddress {
                        guard let address = currentWiFiAddress() else {
                            self.beginTransportRecovery("等待仪表 Wi-Fi 恢复")
                            self.scheduleTicks()
                            return
                        }
                        self.start(address)
                    } else {
                        self.start(local)
                    }
                }
            } catch let error as NinebotSocketError where mode == .fiveInch && error.isRoutingError && currentWiFiAddress != nil {
                beginTransportRecovery(error.localizedDescription)
                scheduleTicks()
            } catch { fail(error) }
        }

        private func openTransport(_ local: String) throws {
            let videoPort = NinebotH264Packetizer.videoPort
            let controlPort = NinebotH264Packetizer.controlPort
            let videoSocket = try NinebotUDPSocket(localIP: local, localPort: videoPort, remoteIP: targetAddress, remotePort: videoPort)
            control = try NinebotUDPSocket(localIP: local, localPort: controlPort, remoteIP: targetAddress, remotePort: controlPort)
            video = videoSocket
            boundAddress = local
        }

        private func scheduleTicks() {
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(),
                           repeating: .milliseconds(sevenInch ? 10 : usesJPEG ? 20 : 1000 / TuningSettings.fps),
                           leeway: .milliseconds(3))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }

        func navigationConfirmed() {
            lastNavigationAckAt = ProcessInfo.processInfo.systemUptime
            lastNavigationConfirmation = ProcessInfo.processInfo.systemUptime
            recoveryNeedsNavigation = false
        }

        private func beginTransportRecovery(_ reason: String, needsNavigation: Bool = false,
                                            resetBackoff: Bool = false) {
            kcp = nil            // 释放旧 UDP socket 与重传队列，避免继续往旧会话号发
            kcpConversation = nil
            acknowledgedVideo = false
            video = nil
            control = nil
            recoveryNeedsNavigation = needsNavigation
            // Wi-Fi 地址变化通常意味着车重新上电，应当立刻按最快节奏重试，而不是继续退避。
            if resetBackoff { recoveryAttempt = 0 }
            let delay = Self.recoveryDelays[min(recoveryAttempt, Self.recoveryDelays.count - 1)]
            recoveryAttempt = min(recoveryAttempt + 1, Self.recoveryDelays.count - 1)
            onLog("九号 UDP 暂停：\(reason)，\(delay) 秒后检查连接")
            report(CWL("仪表连接中断，正在等待恢复…"))
            recoveryAt = ProcessInfo.processInfo.systemUptime + delay
        }

        private func recoverTransportIfReady(at now: Double) {
            guard let recoveryAt, now >= recoveryAt else { return }
            // 用同一套阶梯续期，否则每次都会被重置回 2 秒，退避形同虚设。
            self.recoveryAt = now + Self.recoveryDelays[min(recoveryAttempt, Self.recoveryDelays.count - 1)]
            guard let local = currentWiFiAddress?() else { return }
            if recoveryNeedsNavigation {
                requestNavigation?()
                // H.264 档位（5 寸）同一轮继续 openTransport：仪表被叫醒后马上就能收到心跳，
                // 不必再等下一个 2 秒周期。JPEG 档位仍保持先等导航确认。
                if usesJPEG { return }
            }
            do {
                try openTransport(local)
            } catch {
                beginTransportRecovery(error.localizedDescription)
                return
            }
            self.recoveryAt = nil
            origin = now
            waitingForRecoveryReply = true
            if usesJPEG {
                counter = .max
                jpegPacketizer = NinebotJPEGPacketizer()
            }
            recoveryNeedsNavigation = false
            nextHeartbeat = 0
            lastReply = nil
            pendingHeartbeats.removeAll()
            sentPicture = false
            lastFrame = -.infinity
            lastKeyframe = -.infinity
            nextVideoFrame = 0
            onLog("九号 UDP 已重新绑定 5012/5013（本机 Wi-Fi \(local)），等待仪表回应")
            report(CWL("等待九号仪表回应…"))
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() { lock.withLock { cancelled = true } }

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !usesJPEG && !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            let inputTime = usesJPEG ? ProcessInfo.processInfo.systemUptime : nil
            queue.async { [self] in
                defer {
                    let needsKeyframe = lock.withLock {
                        queued -= 1
                        return usesJPEG && queued == 0 && skipping && acceptingFrames && !cancelled
                    }
                    if needsKeyframe { requestKeyframe() }
                }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe, inputTime: inputTime)
            }
        }

        private func decode(_ data: Data, keyframe: Bool, inputTime: TimeInterval?) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { waitingForIDR = true }
                    } else { picture.append(unit) }
                }
                if waitingForIDR {
                    // Throttle rebuilds while VideoToolbox is unavailable during a lock transition.
                    guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                    // 首次失败立刻用刚到手的这个关键帧重建，避免把它丢掉再等一整个 GOP。
                    // 连续失败才说明 VideoToolbox 暂时不可用，此时才节流。
                    if codecFailureStreak > 1,
                       ProcessInfo.processInfo.systemUptime - lastCodecFailure < 0.5 {
                        requestKeyframe()
                        return
                    }
                    let gap = ProcessInfo.processInfo.systemUptime - lastDecodedAt
                    if gap > 0.3 {
                        // 这条能看出"卡"的频率与时长：间隔小说明频繁失效，间隔大说明偶发。
                        onLog("解码器重建：距上次成功画面 \(Int(gap * 1000)) ms，连续失败 \(codecFailureStreak) 次")
                    }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image {
                    codecFailureStreak = 0
                    lastDecodedAt = ProcessInfo.processInfo.systemUptime
                    latest = image
                    fresh = true
                    pendingJPEGInputTime = lastReply == nil ? nil : inputTime
                    scheduleFreshJPEG()
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                codecFailureStreak += 1
                logCodecFailure(CWL("解码"), error)
                requestKeyframe()
            }
        }

        private func tick() {
            guard active else { return }
            let now = ProcessInfo.processInfo.systemUptime
            recoverTransportIfReady(at: now)
            guard let video, let control else { return }
            do {
                if now >= nextHeartbeat {
                    if mode == .fiveInch || waitsForNavigationAfterLoss,
                       let currentWiFiAddress, currentWiFiAddress() != boundAddress {
                        beginTransportRecovery("Wi-Fi 地址已断开或改变",
                                               needsNavigation: needsNavigationForRecovery,
                                               resetBackoff: true)
                        return
                    }
                    nextHeartbeat = now + 1
                    counter &+= 1
                    let heartbeat = usesJPEG ? NinebotJPEGPacketizer.heartbeat(counter: counter)
                                           : NinebotH264Packetizer.heartbeat(counter: counter)
                    do {
                        try control.send(heartbeat)
                        pendingHeartbeats = pendingHeartbeats.filter { now - $0.value < Self.replyTimeout }
                        pendingHeartbeats[counter] = now
                    }
                    catch let error as NinebotSocketError where error.isTransient || (usesJPEG && !waitsForNavigationAfterLoss && error.isRoutingError) {}
                }
                for _ in 0..<8 {
                    guard let response = try control.receive(toleratingRoutingErrors: usesJPEG && !waitsForNavigationAfterLoss) else { break }
                    if sevenInch, let reply = NinebotH264Packetizer.sevenInchHeartbeatReply(response) {
                        guard let sentAt = takeHeartbeat(reply.counter, at: now) else { continue }
                        if kcpConversation != reply.conversation {
                            if kcp != nil { waitingForRecoveryReply = true }
                            kcp = try NinebotKCPVideo(socket: video, conversation: reply.conversation)
                            kcpConversation = reply.conversation
                            acknowledgedVideo = false
                            sentPicture = false
                            lastFrame = -.infinity
                            lastKeyframe = -.infinity
                            onLog(CWL("九号 7 寸已协商 KCP 会话号：{1}", [String(describing: reply.conversation)]))
                        }
                        lastReply = sentAt
                        recoveryAttempt = 0
                        confirmTransportRecovery()
                    } else if !sevenInch, let reply = NinebotH264Packetizer.heartbeatReplyCounter(response) {
                        // 只认「刚发出去的那几个心跳」的回复：仪表重启后回包计数会重置，
                        // 用窗口匹配会丢弃真实回复；用精确匹配既不会丢，也不会被陈旧回包误确认。
                        guard let sentAt = takeHeartbeat(reply, at: now) else { continue }
                        if usesJPEG {
                            if lastReply == nil {
                                onLog(CWL("九号 4.3 寸收到 RTCP 回应 #{1}", [String(describing: reply)]))
                            }
                            confirmTransportRecovery()
                            recoveryAttempt = 0
                            lastReply = sentAt
                        } else {
                            if now - (lastReply ?? -.infinity) >= Self.replyTimeout {
                                // 仪表睡着期间漏掉了之前发的所有帧；即使画面静止，也要从头重发一帧。
                                lastFrame = -.infinity
                                lastKeyframe = -.infinity
                                sentPicture = false
                                onLog("九号 5 寸收到 RTCP 回应 #\(reply)")
                            }
                            confirmTransportRecovery()
                            recoveryAttempt = 0
                            lastReply = sentAt
                        }
                    }
                }
                if usesJPEG {
                    guard let lastReply else {
                        if now - origin >= Self.replyTimeout {
                            if waitsForNavigationAfterLoss && waitingForRecoveryReply {
                                beginTransportRecovery("4.3 寸重绑后未收到 RTCP", needsNavigation: true)
                            } else {
                                report(CWL("未收到仪表回应，请检查 Wi-Fi 和仪表 IP。"))
                            }
                        }
                        return
                    }
                    guard now - lastReply < Self.replyTimeout else {
                        if waitsForNavigationAfterLoss {
                            beginTransportRecovery("4.3 寸 RTCP 超时", needsNavigation: needsNavigationForRecovery)
                            return
                        }
                        let message = CWL("仪表已停止回应，4.3 寸投屏已结束。")
                        onLog(message)
                        report(message)
                        close()
                        return
                    }
                    if !jpegSendScheduled { try sendJPEGFrame(to: video, at: now) }
                    report(sentPicture ? CWL("仪表已回应。手机已发送画面，仪表显示状态未知。") : CWL("仪表已回应，等待发送画面…"))
                    return
                }
                // 兜底：仪表 ACK 了「开启导航」，却迟迟没有 RTCP 回应（或回应早于这次 ACK），
                // 说明它没真正进入投屏。此时 lastReply 可能是 nil，上面的超时分支进不去，会永远等。
                // 阈值必须大于仪表的真实启动耗时：实测 ACK 到首个 RTCP 最长 35 秒
                // （12-10 08:21:29 → 08:22:04）。设 15 秒会在仪表还没准备好时就打断它，
                // 重新 ACK 后又从头等，永远等不到画面。
                if mode == .fiveInch, lastNavigationAckAt > 0, now - lastNavigationAckAt >= 60,
                   (lastReply ?? -.infinity) < lastNavigationAckAt {
                    beginTransportRecovery("5 寸开启导航后未收到视频回应", needsNavigation: true)
                    return
                }
                if mode == .fiveInch, currentWiFiAddress != nil, let lastReply, now - lastReply >= 4 {
                    // 必须带上 needsNavigation：仪表断电重启后会停在主界面，
                    // 不去请求开启导航就不会回应 RTCP，光重绑 UDP 等于空转。
                    beginTransportRecovery("5 寸 RTCP 超时", needsNavigation: needsNavigationForRecovery)
                    return
                }
                if let lastReply, now - lastReply < 4 {
                    if sevenInch, !acknowledgedVideo {
                        report(sentPicture ? CWL("等待仪表确认视频数据…") : CWL("仪表已回应，等待发送画面…"))
                    } else {
                        report(sevenInch ? CWL("仪表已确认收到数据，正在发送画面") :
                               sentPicture ? CWL("仪表已回应，正在发送画面") : CWL("仪表已回应，等待发送画面…"))
                    }
                } else if now - origin > 4 {
                    report(CWL("未收到仪表回应，请检查 Wi-Fi 和仪表 IP。"))
                }
                if sevenInch {
                    guard let kcp else { return }
                    if try kcp.poll(at: now), !acknowledgedVideo {
                        acknowledgedVideo = true
                        onLog(CWL("九号 7 寸仪表已确认收到 KCP 视频数据"))
                    }
                    guard kcp.canAcceptFrame, now >= nextVideoFrame else { return }
                }
                guard let latest else { return }
                // 仪表固件里有「[navi] 3s timeout」与「%ds后导航退出」：收不到数据超过数秒就会
                // 倒计时退出导航。原先在「等待重绑回应」期间完全不发帧，仪表干等几秒到几十秒
                // （实测最久 35 秒）后就自己退出，我们再去重连，形成"亮一下又没了"的循环。
                // 恢复期改为每秒补发一帧，让仪表始终有数据可收。
                if waitingForRecoveryReply {
                    guard now - lastFrame >= 1.0 else { return }
                } else {
                    guard fresh || now - lastFrame >= 0.5 else { return }
                }
                if sevenInch {
                    let interval = 1 / Double(NinebotOutput.sevenInchFormat.fps)
                    nextVideoFrame = max(nextVideoFrame, now - interval / 2) + interval
                }
                lastFrame = now
                fresh = false
                let encodeStarted = ProcessInfo.processInfo.systemUptime
                guard let frame = encode(latest, at: now) else { return }
                let encodedAt = ProcessInfo.processInfo.systemUptime
                let timestamp = UInt32(truncatingIfNeeded: Int64(now * 1_000))
                let packets = packetizer.packets(for: frame.data, timestampMilliseconds: timestamp,
                                                isKeyframe: frame.isKeyframe, repeatKeyframe: false)
                do {
                    if sevenInch {
                        guard let kcp, try kcp.enqueueFrame(packets) else { lastKeyframe = -.infinity; return }
                        sentPicture = true
                        if frame.isKeyframe { lastKeyframe = now }
                        return
                    }
                    let tuning = TuningSettings.preset
                    for (index, packet) in packets.enumerated() {
                        guard active else { return }
                        // 流畅档不重试背压：让 send 直接抛错，放弃本帧。
                        // 原地等待只会把延迟越拖越长，而 latest 里已经有更新的画面。
                        try video.send(packet, retryOnBackpressure: tuning.retriesOnBackpressure)
                        if tuning.throttlesSend, packets.count > 12, index + 1 < packets.count, (index + 1).isMultiple(of: 8) {
                            usleep(750)
                        }
                    }
                    sentPicture = true
                    if frame.isKeyframe { lastKeyframe = now }
                    // 帧间隔探针：25 fps 的正常间隔是 40 ms，超过 120 ms 就会被用户感知为"卡一下"。
                    let sentAt = ProcessInfo.processInfo.systemUptime
                    if lastSentAt > 0, sentAt - lastSentAt > 0.12 {
                        onLog("发送间隔异常 \(Int((sentAt - lastSentAt) * 1000)) ms：上帧 \(lastSentBytes) 字节\(lastSentWasKeyframe ? "（关键帧）" : "")")
                    }
                    lastSentAt = sentAt
                    lastSentBytes = frame.data.count
                    lastSentWasKeyframe = frame.isKeyframe
                    recordFrameCost(encode: encodedAt - encodeStarted,
                                    send: ProcessInfo.processInfo.systemUptime - encodedAt,
                                    bytes: frame.data.count,
                                    keyframe: frame.isKeyframe)
                } catch let error as NinebotSocketError where error.isTransient {
                    perfDroppedFrames += 1
                    // 丢帧后确实需要关键帧来修复，但立刻强制会形成正反馈：
                    // 一帧 60–100 KB 的关键帧要占 3–5 个发送周期，丢得更多，又强制更多关键帧。
                    // 实测连续出现 14 个 60 KB 帧、间隔 200–300 ms，把链路彻底堵死，画面再也回不来。
                    // 这里加 0.5 秒冷却：宁可先花屏，也不让码率雪崩。
                    let forcedAt = ProcessInfo.processInfo.systemUptime
                    if forcedAt - lastForcedKeyframeAt >= 0.5 {
                        lastForcedKeyframeAt = forcedAt
                        lastKeyframe = -.infinity
                    }
                }
            } catch { handleTransportError(error) }
        }

        private var perfFrames = 0
        private var perfEncodeSum = 0.0
        private var perfSendSum = 0.0
        private var perfEncodeMax = 0.0
        private var perfSendMax = 0.0
        private var perfMaxFrameBytes = 0
        private var perfMaxFrameWasKeyframe = false
        private var perfDroppedFrames = 0
        private var perfWindowStart = 0.0
        /// 帧间隔探针：记录上一帧的发送时刻与大小，用于定位"卡一下"究竟发生在哪一帧之后。
        private var lastSentAt = 0.0
        private var lastSentBytes = 0
        private var lastSentWasKeyframe = false
        /// 上次因丢帧而强制关键帧的时刻，用于打断"大帧雪崩"。
        private var lastForcedKeyframeAt = -Double.infinity
        /// 最近一次仪表确认「开启导航」的时刻。用于兜底：ACK 了却迟迟没有视频回应时重走恢复。
        private var lastNavigationAckAt = 0.0

        /// 每 60 帧输出一次编码与发送耗时，用来判断延迟压在软件侧还是仪表侧。
        /// 编码段高 → 缩放/编码是瓶颈；发送段高 → 链路或发包策略是瓶颈；两段都低 → 瓶颈在仪表端解码。
        private func recordFrameCost(encode: Double, send: Double, bytes: Int, keyframe: Bool) {
            let now = ProcessInfo.processInfo.systemUptime
            if perfWindowStart == 0 { perfWindowStart = now }
            perfFrames += 1
            perfEncodeSum += encode
            perfSendSum += send
            perfEncodeMax = max(perfEncodeMax, encode)
            perfSendMax = max(perfSendMax, send)
            if bytes > perfMaxFrameBytes {
                perfMaxFrameBytes = bytes
                perfMaxFrameWasKeyframe = keyframe
            }
            guard perfFrames >= 60 else { return }
            let count = Double(perfFrames)
            let elapsed = max(0.001, now - perfWindowStart)
            func ms(_ value: Double) -> String { String(format: "%.1f", value * 1000) }
            // 补三样之前缺的数据：真实帧率（帧数÷实际耗时）、窗口最大帧、背压丢帧次数。
            // 判断"卡"要同时看：最大帧是否关键帧、丢帧是否发生、实际 fps 是否低于设置值。
            onLog("投屏性能（60 帧 / \(String(format: "%.1f", elapsed)) s ≈ \(Int((count / elapsed).rounded())) fps）："
                  + "编码 均 \(ms(perfEncodeSum / count)) / 峰 \(ms(perfEncodeMax)) ms，"
                  + "发送 均 \(ms(perfSendSum / count)) / 峰 \(ms(perfSendMax)) ms，"
                  + "最大帧 \(perfMaxFrameBytes) 字节\(perfMaxFrameWasKeyframe ? "（关键帧）" : "")，"
                  + "丢帧 \(perfDroppedFrames) · \(TuningSettings.summary)")
            perfFrames = 0
            perfEncodeSum = 0
            perfSendSum = 0
            perfEncodeMax = 0
            perfSendMax = 0
            perfMaxFrameBytes = 0
            perfMaxFrameWasKeyframe = false
            perfDroppedFrames = 0
            perfWindowStart = now
        }

        /// 取回对应心跳的发送时间；只有「最近发出、且比上次回应更新」的回复才算有效。
        private func takeHeartbeat(_ counter: UInt32, at now: TimeInterval) -> TimeInterval? {
            guard let sentAt = pendingHeartbeats.removeValue(forKey: counter),
                  sentAt > (lastReply ?? -.infinity), now - sentAt < Self.replyTimeout else { return nil }
            return sentAt
        }

        private func confirmTransportRecovery() {
            guard waitingForRecoveryReply, let boundAddress else { return }
            waitingForRecoveryReply = false
            onLog("九号 UDP 传输已恢复（\(boundAddress)），开始重新发送画面")
            requestKeyframe()
            onTransportRecovered?(boundAddress)
        }

        private var needsNavigationForRecovery: Bool {
            guard waitsForNavigationAfterLoss else { return false }
            // 仪表完全不应答时 lastReply 为 nil。旧写法 (lastReply ?? -.infinity) 会让
            // lastNavigationConfirmation <= -infinity 恒为 false，于是"完全没回应"反而不去叫醒仪表。
            // 恰恰这种场景最需要主动请求开启导航。
            guard let lastReply else { return true }
            return lastNavigationConfirmation <= lastReply
        }

        private func handleTransportError(_ error: Error) {
            if (mode == .fiveInch || waitsForNavigationAfterLoss), currentWiFiAddress != nil,
               let socketError = error as? NinebotSocketError, socketError.isRoutingError {
                beginTransportRecovery(error.localizedDescription, needsNavigation: needsNavigationForRecovery)
            } else {
                fail(error)
            }
        }

        // A map update can arrive just after a control tick. Schedule one encode
        // at the first eligible video deadline and use the newest decoded image
        // available then. The control timer still drives heartbeats and idle repeats.
        private func scheduleFreshJPEG() {
            guard usesJPEG, !jpegSendScheduled, latest != nil, let lastReply else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastReply < Self.replyTimeout else { return }
            jpegSendScheduled = true
            queue.asyncAfter(deadline: .now() + max(0, nextVideoFrame - now)) { [weak self] in
                guard let self else { return }
                self.jpegSendScheduled = false
                guard self.active, self.fresh, let video = self.video else { return }
                do { try self.sendJPEGFrame(to: video, at: ProcessInfo.processInfo.systemUptime) }
                catch { self.handleTransportError(error) }
            }
        }

        private func sendJPEGFrame(to video: NinebotUDPSocket, at now: Double) throws {
            let format = NinebotOutput.fourThreeFormat
            guard let lastReply, now - lastReply < Self.replyTimeout,
                  let latest, now >= nextVideoFrame, fresh || now - lastFrame >= 0.5 else { return }
            let interval = 1 / Double(format.fps)
            nextVideoFrame = now + interval
            lastFrame = now
            let bounds = CGRect(x: 0, y: 0, width: format.width, height: format.height)
            let refresh = fresh
            fresh = false
            let inputTime = pendingJPEGInputTime
            pendingJPEGInputTime = nil
            guard let jpeg = canvas.jpeg(latest, in: bounds, refresh: refresh) else {
                logCodecFailure(CWL(" JPEG 编码"), ConfigurationError(CWL("无法生成九号 4.3 寸画面")))
                return
            }
            jpegTimestamp = UInt32(truncatingIfNeeded: Self.unixMilliseconds)
            let packets = try jpegPacketizer.packets(for: jpeg, timestamp: jpegTimestamp)
            do {
                for packet in packets {
                    guard active else { return }
                    try video.send(packet)
                }
                sentPicture = true
                jpegFramesSent += 1
                if let inputTime {
                    lastJPEGDeliveryMS = Int(((ProcessInfo.processInfo.systemUptime - inputTime) * 1_000).rounded())
                }
            } catch let error as NinebotSocketError where error.isTransient {
                jpegFramesDropped += 1
            }
            if now - lastJPEGReport >= 5 {
                lastJPEGReport = now
                saveJPEGReport(status)
                onLog(CWL("九号 4.3 寸 JPEG：已发送 {1} 帧，发送丢弃 {2} 帧，当前 {3} 字节", [String(describing: jpegFramesSent), String(describing: jpegFramesDropped), String(describing: jpeg.count)]))
            }
        }

        private func saveJPEGReport(_ state: String) {
            let time = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
            let counts = CWL("手机已发送 {1} 帧，丢弃 {2} 帧。", [String(jpegFramesSent), String(jpegFramesDropped)])
            var lines = [time, state, counts]
            if let lastJPEGDeliveryMS {
                lines.append(CWL("最近新画面：手机收到至发出 {1} ms", [String(lastJPEGDeliveryMS)]))
            }
            UserDefaults.standard.set(lines.joined(separator: "\n"), forKey: NinebotOutput.reportKey)
        }

        private static var unixMilliseconds: UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000) }

        private func encode(_ image: CVPixelBuffer, at now: Double) -> H264EncodedFrame? {
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    let tuning = TuningSettings.preset
                    let format = sevenInch ? NinebotOutput.sevenInchFormat : (NinebotOutput.width, NinebotOutput.height, TuningSettings.fps)
                    encoder = try H264Encoder(width: format.0, height: format.1, fps: format.2, bitrate: sevenInch ? 2_000_000 : tuning.bitrate,
                                              profileLevel: sevenInch ? kVTProfileLevel_H264_Baseline_3_1 : kVTProfileLevel_H264_Baseline_AutoLevel) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                try encoder.encode(try fittedImage(image), presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                   forceKeyframe: now - lastKeyframe >= TuningSettings.preset.keyframeInterval)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                return try result?.get()
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lock.withLock { encoded = nil }
                logCodecFailure(CWL("编码"), error)
                return nil
            }
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = sevenInch ? NinebotOutput.sevenInchFormat.width : NinebotOutput.width
            let height = sevenInch ? NinebotOutput.sevenInchFormat.height : NinebotOutput.height
            return try canvas.fittedImage(image, width: width, height: height)
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog(CWL("九号{1}恢复：{2}", [String(describing: stage), String(describing: error.localizedDescription)])) }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            if usesJPEG { saveJPEGReport(message) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        private func fail(_ error: Error) {
            let message = CWL("九号输出失败：{1}", [String(describing: error.localizedDescription)])
            onLog(message)
            report(message)
            close()
        }

        func close() {
            guard lock.withLock({
                let wasOpen = acceptingFrames
                acceptingFrames = false
                return wasOpen
            }) else { return }
            timer?.cancel()
            timer = nil
            if usesJPEG {
                if !status.isEmpty { saveJPEGReport(status) }
                if let lastReply, ProcessInfo.processInfo.systemUptime - lastReply < Self.replyTimeout {
                    try? control?.send(jpegPacketizer.bye(timestamp: jpegTimestamp, unixMilliseconds: Self.unixMilliseconds))
                }
            } else {
                try? control?.send(NinebotH264Packetizer.bye)
            }
            control = nil
            kcp = nil
            video = nil
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            canvas.setBMSOverlay(nil, configuration: ANTBMSCardConfiguration())
            canvas.reset()
        }
    }
}
