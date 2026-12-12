import Foundation
import CoreBluetooth
import os

/// ATVV（Android TV Voice）私有 GATT 服务的 CoreBluetooth 桥。
///
/// 负责连接遥控器的 ATVV 服务、执行握手状态机、把音频帧切好后经 delegate 上报。
/// 与系统的 HID 连接共存于同一条 BLE 链路，互不干扰。
///
/// 线程模型：CBCentralManager 使用专用串行 queue，所有 delegate 回调直接在该 queue 上
/// 触发（由 main 侧负责后续调度）。
///
/// 并发标注：所有可变状态只在专用串行 `queue` 上读写（CBCentralManager 的回调也落在该
/// queue），因此对外满足 `Sendable` 但需 `@unchecked` —— 由串行 queue 而非编译器保证隔离。
final class ATVVBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {

    weak var delegate: ATVVBridgeDelegate?

    /// 纯协议值对象与解析入口。运行时和 `--self-test` 共用同一条路径，避免真机协议
    /// 修复只落在测试替身上。
    struct Capabilities: Equatable {
        let version: UInt16
        let codecMask: UInt16
        let frameSize: Int
    }

    static func preferredWriteType(for properties: CBCharacteristicProperties) -> CBCharacteristicWriteType {
        properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
    }

    static func parseCapabilities(_ bytes: [UInt8]) -> Capabilities? {
        guard bytes.count >= 7, bytes[0] == 0x0B else { return nil }
        let version = be16(bytes, 1)
        var codecMask = UInt16(bytes[3])
        // 旧布局把 codec 掩码放在低字节 byte[4]；仅在 byte[3] 没有 16kHz 位时回退，
        // 避免把固件 2671 的保留字节误并入掩码，也不回归已支持的遥控器。
        if codecMask & 0x02 == 0, bytes[4] & 0x02 != 0 {
            codecMask = UInt16(bytes[4])
        }
        guard codecMask & 0x02 != 0 else { return nil }
        let frame = be16(bytes, 5)
        return Capabilities(version: version,
                            codecMask: codecMask,
                            frameSize: frame == 0 ? 120 : Int(frame))
    }

    static func parseStreamSessionID(_ bytes: [UInt8]) -> UInt16 {
        bytes.count >= 4 ? UInt16(bytes[3]) : 0
    }

    static func parseSync(_ bytes: [UInt8]) -> (predictor: Int16, stepIndex: Int)? {
        guard bytes.count >= 7, bytes[0] == 0x0A else { return nil }
        return (Int16(bitPattern: be16(bytes, 4)), Int(bytes[6]))
    }

    static func microphoneOpenCommand(version: UInt16, codec: UInt8) -> [UInt8] {
        version >= 0x0100 ? [0x0C, 0x00] : [0x0C, 0x00, codec]
    }

    static func microphoneCloseCommand(version: UInt16, sessionID: UInt16) -> [UInt8] {
        var payload: [UInt8] = [0x0D]
        if version >= 0x0100 {
            payload.append(UInt8(sessionID & 0xFF))
        }
        return payload
    }

    /// v1.0 MIC_EXTEND resets Audio Transfer Timeout for this stream, without
    /// reopening the microphone. Never use the protocol's broadcast 0xff ID.
    static func microphoneExtendCommand(version: UInt16, sessionID: UInt16?) -> [UInt8]? {
        guard version >= 0x0100, let sessionID, sessionID < 0xff else { return nil }
        return [0x0E, UInt8(sessionID)]
    }

    private static func be16(_ bytes: [UInt8], _ index: Int) -> UInt16 {
        guard index + 1 < bytes.count else { return 0 }
        return (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
    }

    // MARK: - UUID（来自 Contracts，不得改动）

    private let serviceUUID = CBUUID(string: ATVVUUID.service)
    private let txUUID      = CBUUID(string: ATVVUUID.tx)
    private let audioUUID   = CBUUID(string: ATVVUUID.audio)
    private let controlUUID = CBUUID(string: ATVVUUID.control)

    // MARK: - 电池服务（M5 UI 电量显示；与 ATVV 语音状态机完全独立）

    private let batteryServiceUUID = CBUUID(string: "180F")
    private let batteryLevelUUID   = CBUUID(string: "2A19")
    /// 最近读到的电量（0-100）。ATVV 队列写，读方通过 onBatteryLevel 回调获取。
    private(set) var batteryPercent: Int?
    /// 电量更新回调（在 ATVV 队列上触发，消费方自行切主线程）。
    var onBatteryLevel: ((Int) -> Void)?
    private var batteryChar: CBCharacteristic?
    private var batteryRefreshWork: DispatchWorkItem?

    /// Battery Level 是一个无符号百分比；坏值钳到 100，空包忽略。
    static func parseBatteryLevel(_ data: Data) -> Int? {
        data.first.map { Int(min($0, 100)) }
    }

    // MARK: - 命令字节

    static func capabilitiesCommand(onRequest: Bool) -> [UInt8] {
        [0x0A, 0x01, 0x00, 0x00, 0x03, onRequest ? 0x00 : 0x03]
    }

    /// Local, explicit UUID opt-in. Removing this preference restores standard
    /// negotiation on the next connection; a failed trial removes it automatically.
    static let onRequestTrialPeripheralKey = "MiRemote.ATVV.onRequestTrialPeripheralIdentifier"

    // MARK: - 运行时状态

    private let queue = DispatchQueue(label: "com.miremote.atvv", qos: .userInitiated)
    private var central: CBCentralManager!

    /// 用户意图：start() 置真、stop() 置假。断线后据此决定是否自动重连。
    private var shouldRun = false

    /// 代际隔离：每次连接递增，旧代的回调/延迟操作一律丢弃。
    private var generation = 0

    /// 重连退避序列（秒）：1 → 2 → 5，其后钳在 5。
    private static let backoff: [Double] = [1, 2, 5]
    private var reconnectAttempt = 0

    /// Only a locally verified GATT peer UUID is persisted; no address or bond is
    /// created here. CoreBluetooth connection success does not establish HID input.
    private static let rememberedPeripheralKey = "MiRemote.ATVV.lastVerifiedPeripheralIdentifier"
    private let defaults: UserDefaults
    private var reconnectPlan = ATVVReconnectPlan()
    private var reconnectWindowWork: DispatchWorkItem?
    private var pendingConnectWork: DispatchWorkItem?
    private var connectionWindowToken: UInt64?
    /// Retain the current peripheral until its cancellation callback arrives, so
    /// a delayed callback cannot be mistaken for a new attempt on the same object.
    private var pendingConnectionCancellation = false

    private var peripheral: CBPeripheral?
    private var txChar: CBCharacteristic?
    private var audioChar: CBCharacteristic?
    private var controlChar: CBCharacteristic?

    /// 订阅完成计数：audio + control 都就绪后发 GET_CAPS。
    private var audioSubscribed = false
    private var controlSubscribed = false
    private var capsRequested = false

    // MARK: - 握手协商结果

    private var protocolVersion: UInt16 = 0        // 能力帧字节1-2 BE
    private var codecMask: UInt16 = 0              // v1 能力帧 byte[3]
    private var selectedCodec: UInt8 = 0
    private var capsFrameLen = 120                 // 能力帧字节5-6 BE，0 则默认 120
    private var sessionID: UInt16 = 0              // v1 AUDIO_START byte[3]

    /// 能力帧是否已解析成功（用于 S8：0x08 早于 0x0B 时暂存开麦请求）。
    private var capsReady = false
    /// caps 未就绪时到达的开麦请求，caps 完成后补发。
    private var micOpenPending = false

    private var streaming = false
    private var continuation = ATVVVoiceContinuation()
    private var onRequestVoice = ATVVOnRequestVoice()
    private var onRequestTrialChosen = false
    private var onRequestSafetyGuard = false
    private var onRequestRetiredHostGuard = false
    private var onRequestFailedPeers = Set<UUID>()
    private var onRequestLease: (contextToken: UInt64, physicalToken: UInt64, expires: UInt64)?
    private var standardFallbackWork: DispatchWorkItem?
    private var continuationWork: DispatchWorkItem?
    private var continuationEpoch: UInt64 = 0
    private var segmentStartNs: UInt64 = 0
    private var continuationFirstFramePending = false
    private static let continuationLogger = Logger(subsystem: "com.miremote.controller", category: "ATVVContinuity")

    // Explicitly armed diagnostic; every mutable member remains on the ATVV queue.
    private var voiceContinuityProbe: VoiceContinuityProbe?
    private var probeUpdate: (@MainActor @Sendable (String) -> Void)?
    private var probeCompletion: (@MainActor @Sendable (VoiceContinuityProbe.Report) -> Void)?
    private var probePendingReport: VoiceContinuityProbe.Report?
    private var probeWork: DispatchWorkItem?
    private var probeCleanupWork: DispatchWorkItem?
    private var probeGeneration = 0
    private var probeConnectionGeneration = 0

    // MARK: - 音频切帧

    private var accumulator = FrameAccumulator(frameSize: 120)
    /// 收到 0x0A 同步帧后挂起，随下一批音频的第一帧下发，之后清空。
    private var pendingSync: (predictor: Int16, stepIndex: Int)?
    /// 当前会话是否检测到 6 字节帧头（帧长 == 能力帧长+6）。
    private var headerMode = false
    /// 是否已对本会话的音频帧长做过一次头部探测。
    private var frameFormatProbed = false
    /// 帧格式探测缓冲：对累计流探测而非仅首包，容忍分包/粘包/空包。
    private var probeBuffer = Data()
    /// 帧长错乱后置真：丢弃后续音频，直到下一个 0x0A 同步帧重新对齐才恢复。
    private var waitingForResync = false

    // MARK: - 断连原因暂存（C7：避免手动 + didDisconnect 双重回调）

    /// 主动断连前把原因暂存于此，统一由 didDisconnectPeripheral 发一次事件。
    private var pendingDisconnectReason: String?
    private var lastSilentVoiceRecovery: TimeInterval?

    // MARK: - 生命周期

    init(delegate: ATVVBridgeDelegate?, defaults: UserDefaults = .standard) {
        self.delegate = delegate
        self.defaults = defaults
        super.init()
        // 在专用 queue 上创建 central，delegate 回调都落到该 queue。
        central = CBCentralManager(delegate: self, queue: queue)
    }

    /// 开始扫描/连接。可在 central 尚未 poweredOn 时调用——就绪后自动接续。
    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldRun = true
            self.log("START requested")
            if self.central.state == .poweredOn {
                self.attemptConnect()
            } else {
                self.log("waiting for Bluetooth poweredOn (state=\(self.central.state.rawValue))")
            }
        }
    }

    /// Re-establish our GATT subscription after a confirmed, silent hold.
    /// The user's Bluetooth pairing and any in-flight voice session are preserved.
    func recoverIdleVoiceTransport() {
        queue.async { [weak self] in
            guard let self, self.shouldRun, self.central.state == .poweredOn,
                  self.onRequestVoice.heldToken == nil, !self.onRequestVoice.needsTick,
                  self.standardFallbackWork == nil, !self.streaming, !self.continuation.isActive,
                  self.voiceContinuityProbe == nil, self.pendingDisconnectReason == nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let last = self.lastSilentVoiceRecovery, now - last < 30 { return }
            let reason = "遥控器语音长按未收到音频"
            guard let peer = self.peripheral else {
                self.lastSilentVoiceRecovery = now
                self.requestReconnect(reason: reason)
                return
            }
            guard peer.state == .connected else { return }
            self.lastSilentVoiceRecovery = now
            self.pendingDisconnectReason = reason
            self.continuityLog("SILENT_HOLD_RECOVERY renegotiating GATT")
            self.central.cancelPeripheralConnection(peer)
        }
    }

    /// Requests an 18-second BLE reconnect window. Repeated wake/display events
    /// merge; an existing connection or capability negotiation is left untouched.
    /// This never pairs a device, disconnects another host, or asserts HID takeover.
    func requestReconnect(reason: String) {
        queue.async { [weak self] in
            guard let self, self.shouldRun else { return }
            guard self.peripheral == nil else {
                self.log("RECONNECT_REQUEST ignored (connection active or pending) reason=\(reason)")
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard let token = self.reconnectPlan.begin(now: now) else {
                self.log("RECONNECT_REQUEST merged reason=\(reason)")
                return
            }
            self.reconnectWindowWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.shouldRun, self.reconnectPlan.end(token: token) else { return }
                self.reconnectWindowWork = nil
                self.log("RECONNECT_WINDOW ended; returning to passive discovery")
                // Only cancel a still-pending connection owned by this window.
                // A connected peer may still be negotiating ATVV and is preserved.
                if self.connectionWindowToken == token {
                    self.cancelPendingConnect(reason: "explicit BLE reconnect window ended")
                }
                if self.peripheral == nil { self.attemptConnect() }
            }
            self.reconnectWindowWork = work
            self.queue.asyncAfter(deadline: .now() + ATVVReconnectPlan.windowDuration, execute: work)
            self.log("RECONNECT_WINDOW started (18s; BLE request only) reason=\(reason)")
            self.attemptConnect()
        }
    }

    /// Ends only the explicit reconnect window, preserving ordinary discovery
    /// and any peer that has already connected (including ATVV negotiation).
    func cancelReconnectRequest(reason: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let token = self.reconnectPlan.token
            let hadWindow = self.reconnectWindowWork != nil
            // Advance the token even if the old work has already been queued.
            self.reconnectPlan.stop()
            self.reconnectWindowWork?.cancel()
            self.reconnectWindowWork = nil
            if hadWindow {
                self.log("RECONNECT_WINDOW cancelled reason=\(reason)")
                if self.connectionWindowToken == token {
                    self.cancelPendingConnect(reason: reason)
                }
            }
            if self.shouldRun, self.peripheral == nil { self.attemptConnect() }
        }
    }

    /// 同步停止并断开。调用返回时，stop 之前已排入 ATVV 队列的全部语音回调
    /// 都已处理完，且后续外设回调因 peripheral 已摘除而不会再进入 VoiceBridgeApp。
    /// 仅由 AppServices 生命周期线程调用，不得从 ATVV queue 内调用。
    func stopAndWait() {
        queue.sync {
            shouldRun = false
            log("STOP requested")
            reconnectPlan.stop()
            reconnectWindowWork?.cancel()
            reconnectWindowWork = nil
            interruptVoiceContinuityProbe(.cancelled, detail: "应用停止，诊断已取消。")
            teardownConnection(disconnect: true)
        }
    }

    /// Renewed only by the physical-HID/context owner. Timestamp at the caller so
    /// queue congestion cannot turn an old main-thread decision into a fresh lease.
    func authorizeVoiceContinuation(token: UInt64) {
        let issued = DispatchTime.now().uptimeNanoseconds
        queue.async { [weak self] in
            guard let self, self.voiceContinuityProbe == nil, self.shouldRun,
                  self.peripheral?.state == .connected else { return }
            self.continuation.authorize(token: token, nowNs: issued)
            if let physicalToken = self.onRequestVoice.heldToken {
                self.onRequestLease = (token, physicalToken, issued &+ ATVVVoiceContinuation.leaseNs)
            }
        }
    }

    /// Initial transport keeps its existing tail-drain path; a host-opened segment
    /// or pending recovery closes immediately, without a new OPEN or failure hint.
    func revokeVoiceContinuation(token: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.onRequestLease?.contextToken == token { self.onRequestLease = nil }
            self.applyContinuationEffects(self.continuation.revoke(token: token, nowNs: DispatchTime.now().uptimeNanoseconds))
        }
    }

    /// Raw physical events, including short taps and cancellation, independent of
    /// the speech/context continuation lease. Call UP with the matching DOWN token.
    func setVoiceButtonHeld(_ held: Bool, token: UInt64) {
        let issued = DispatchTime.now().uptimeNanoseconds
        queue.async { [weak self] in
            guard let self else { return }
            self.applyOnRequestEffects(self.onRequestVoice.button(held: held, token: token, nowNs: issued))
            if !held, self.onRequestLease?.physicalToken == token { self.onRequestLease = nil }
            if !held, self.onRequestSafetyGuard, self.onRequestVoice.heldToken == nil {
                // Also retire any standard-mode deferred OPEN left by a fallback.
                self.micOpenPending = false
            }
            self.scheduleContinuationTick()
        }
    }

    private func scheduleContinuationTick() {
        continuationWork?.cancel()
        continuationEpoch &+= 1
        guard continuation.isActive || onRequestVoice.needsTick else { continuationWork = nil; return }
        let epoch = continuationEpoch
        let connection = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == connection, self.continuationEpoch == epoch else { return }
            self.applyContinuationEffects(self.continuation.advance(nowNs: DispatchTime.now().uptimeNanoseconds))
            let now = DispatchTime.now().uptimeNanoseconds
            self.applyOnRequestEffects(self.onRequestVoice.advance(nowNs: now,
                extensionAuthorized: self.onRequestLease.map {
                    $0.physicalToken == self.onRequestVoice.heldToken && $0.expires > now
                } ?? false))
            self.scheduleContinuationTick()
        }
        continuationWork = work
        queue.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }

    private func applyOnRequestEffects(_ effects: [ATVVOnRequestVoice.Effect]) {
        for effect in effects {
            switch effect {
            case .open:
                guard shouldRun, capsReady, audioSubscribed, controlSubscribed,
                      peripheral?.state == .connected, txChar != nil,
                      onRequestVoice.heldToken != nil else { continue }
                continuityLog("ON_REQUEST MIC_OPEN physical-held=true")
                sendMicOpen()
            case .begin:
                sessionID = 0
                resetAudioSegment()
                continuityLog("ON_REQUEST START_CONFIRMED reason=0x00 streamID=0x00")
                delegate?.atvvVoiceStarted()
            case .end:
                clearVoiceFrameState()
                continuityLog("ON_REQUEST logical-end segmentMs=\(segmentElapsedMs())")
                delegate?.atvvVoiceStopped()
            case .close(let streamID):
                continuityLog("ON_REQUEST MIC_CLOSE streamID=\(hex16(streamID)) physical-held=\(onRequestVoice.heldToken != nil)")
                writeCommand(Self.microphoneCloseCommand(version: protocolVersion, sessionID: streamID))
            case .extend(let streamID):
                guard streaming, onRequestVoice.heldToken != nil,
                      let payload = Self.microphoneExtendCommand(version: protocolVersion, sessionID: streamID) else { continue }
                continuityLog("ON_REQUEST extend streamID=\(hex16(streamID)) segmentMs=\(segmentElapsedMs())")
                writeCommand(payload)
            case .fallback(let reason):
                fallbackFromOnRequest(reason: reason)
            }
        }
    }

    private func fallbackFromOnRequest(reason: String) {
        onRequestRetiredHostGuard = true
        onRequestLease = nil
        if let id = peripheral?.identifier {
            onRequestFailedPeers.insert(id)
            if defaults.string(forKey: Self.onRequestTrialPeripheralKey).flatMap(UUID.init(uuidString:)) == id {
                defaults.removeObject(forKey: Self.onRequestTrialPeripheralKey)
            }
        }
        micOpenPending = false
        capsReady = false
        continuityLog("ON_REQUEST FALLBACK standard-model=0x03 opt-in-cleared reason=\(reason)")
        guard shouldRun, peripheral?.state == .connected, txChar != nil else { return }
        // One standard re-negotiation, never another trial or speculative OPEN.
        writeCommand(Self.capabilitiesCommand(onRequest: false))
        let connection = generation
        standardFallbackWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == connection, !self.capsReady, let p = self.peripheral else { return }
            self.pendingDisconnectReason = "standard CAPS fallback timed out"
            self.central.cancelPeripheralConnection(p)
        }
        standardFallbackWork = work
        queue.asyncAfter(deadline: .now() + .seconds(3), execute: work)
    }

    private func applyContinuationEffects(_ effects: [ATVVVoiceContinuation.Effect]) {
        for effect in effects {
            switch effect {
            case .begin:
                resetAudioSegment()
                continuationFirstFramePending = false
                continuityLog("logical-start version=\(hex16(protocolVersion)) session=\(hex16(sessionID))")
                delegate?.atvvVoiceStarted()
            case .segment:
                resetAudioSegment()
                continuationFirstFramePending = true
                continuityLog("reopen-start version=\(hex16(protocolVersion)) session=\(hex16(sessionID))")
                delegate?.atvvVoiceSegmentStarted()
            case .open:
                guard shouldRun, capsReady, audioSubscribed, controlSubscribed,
                      peripheral?.state == .connected, txChar != nil else {
                    // A connection teardown owns cancellation; never emit a speculative OPEN.
                    continuation = ATVVVoiceContinuation()
                    clearVoiceFrameState()
                    delegate?.atvvVoiceStopped()
                    return
                }
                continuityLog("reopen-request version=\(hex16(protocolVersion)) oldSession=\(hex16(sessionID))")
                sendMicOpen()
            case .extend(let streamID):
                guard streaming, capsReady, peripheral?.state == .connected,
                      let payload = Self.microphoneExtendCommand(version: protocolVersion, sessionID: streamID) else { continue }
                continuityLog("extend version=\(hex16(protocolVersion)) session=\(hex16(streamID)) segmentMs=\(segmentElapsedMs())")
                writeCommand(payload)
            case .failed(let reason):
                continuityLog("reopen-failed reason=\(reason)")
                delegate?.atvvVoiceContinuationFailed(reason: reason)
            case .end:
                continuityLog("logical-end session=\(hex16(sessionID)) segmentMs=\(segmentElapsedMs())")
                continuationFirstFramePending = false
                clearVoiceFrameState()
                log("AUDIO_STOP")
                delegate?.atvvVoiceStopped()
            case .close:
                sendMicClose()
            }
        }
    }

    private func resetAudioSegment() {
        clearVoiceFrameState()
        streaming = true
        segmentStartNs = DispatchTime.now().uptimeNanoseconds
    }

    private func segmentElapsedMs() -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= segmentStartNs ? (now - segmentStartNs) / 1_000_000 : 0
    }

    private func continuityLog(_ message: String) {
        Self.continuationLogger.notice("\(message, privacy: .public)")
        log(message)
    }

    /// Arms a bounded experiment; it never starts a microphone until the physical
    /// remote requests it. Callbacks run on MainActor; no voice delegate is invoked.
    func startVoiceContinuityProbe(
        onUpdate: @escaping @MainActor @Sendable (String) -> Void,
        completion: @escaping @MainActor @Sendable (VoiceContinuityProbe.Report) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.voiceContinuityProbe == nil, !self.streaming, !self.continuation.isActive,
                  !self.onRequestSafetyGuard else {
                let report = VoiceContinuityProbe.Report.unavailable(.busy, "请先结束当前会话，再开始诊断。")
                DispatchQueue.main.async { completion(report) }
                return
            }
            guard self.shouldRun, self.central.state == .poweredOn,
                  self.peripheral?.state == .connected, self.capsReady,
                  self.audioSubscribed, self.controlSubscribed,
                  self.audioChar != nil, self.controlChar != nil,
                  let tx = self.txChar,
                  tx.properties.contains(.write) || tx.properties.contains(.writeWithoutResponse),
                  self.selectedCodec == 0x02, (1...4096).contains(self.capsFrameLen) else {
                let report = VoiceContinuityProbe.Report.unavailable(.notReady,
                    "需要能力协商成功、双路通知与可写ATVV TX；本次没有开始试验。")
                DispatchQueue.main.async { completion(report) }
                return
            }
            self.probeGeneration += 1
            self.probeConnectionGeneration = self.generation
            self.probeUpdate = onUpdate
            self.probeCompletion = completion
            self.probePendingReport = nil
            self.clearVoiceFrameState()
            self.voiceContinuityProbe = VoiceContinuityProbe(version: self.protocolVersion,
                frameSize: self.capsFrameLen, nowNs: DispatchTime.now().uptimeNanoseconds)
            self.publishProbeUpdate("诊断已等待：请在15秒内按住语音键说话约2秒，再松手。松手1秒后继续说话；请等待结果，期间不要再次按键。")
            self.scheduleVoiceProbeTick()
        }
    }

    /// Cancellation closes the current ATVV session before restoring normal delivery.
    /// Completion may arrive after a short close-notification quarantine; callers must
    /// wait for it before treating ordinary voice input as available again.
    func cancelVoiceContinuityProbe() {
        queue.async { [weak self] in
            guard let self, let probe = self.voiceContinuityProbe else { return }
            self.applyVoiceProbeEffects(probe.stop(.cancelled, detail: "用户取消诊断。"))
        }
    }

    private func publishProbeUpdate(_ message: String) {
        guard let update = probeUpdate else { return }
        DispatchQueue.main.async { update(message) }
    }

    private func scheduleVoiceProbeTick() {
        probeWork?.cancel()
        guard let probe = voiceContinuityProbe, !probe.isFinished else { return }
        let token = probeGeneration
        let connection = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.probeGeneration == token,
                  self.generation == connection, self.probeConnectionGeneration == connection,
                  let probe = self.voiceContinuityProbe, !probe.isFinished else { return }
            self.applyVoiceProbeEffects(probe.advance(nowNs: DispatchTime.now().uptimeNanoseconds))
            if self.voiceContinuityProbe?.isFinished == false { self.scheduleVoiceProbeTick() }
        }
        probeWork = work
        queue.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
    }

    private func applyVoiceProbeEffects(_ effects: [VoiceContinuityProbe.Effect]) {
        for effect in effects {
            guard voiceContinuityProbe != nil, probeConnectionGeneration == generation else { return }
            switch effect {
            case .update(let message): publishProbeUpdate(message)
            case .openMicrophone:
                guard peripheral?.state == .connected, capsReady, audioSubscribed,
                      controlSubscribed, txChar != nil else {
                    stopVoiceContinuityProbe(.disconnected, detail: "开麦前链路已失效，未继续试验。")
                    return
                }
                // Known negotiated OPEN only. Its success is never signal evidence.
                sendMicOpen()
            case .closeMicrophone:
                guard attemptProbeMicClose() else {
                    interruptVoiceContinuityProbe(.disconnected, detail: "关闭旧流时链路已失效，未主动重开。")
                    return
                }
            case .finished(let report): beginVoiceProbeCleanup(report)
            }
        }
    }

    @discardableResult private func attemptProbeMicClose() -> Bool {
        guard central.state == .poweredOn, peripheral?.state == .connected, txChar != nil else {
            log("PROBE MIC_CLOSE not delivered (link unavailable)")
            return false
        }
        sendMicClose()
        return true
    }

    private func beginVoiceProbeCleanup(_ report: VoiceContinuityProbe.Report) {
        guard probePendingReport == nil else { return }
        probeWork?.cancel()
        probeWork = nil
        // Exactly one final close attempt, in addition to B's optional old-flow close.
        let closeAttempted = attemptProbeMicClose()
        probePendingReport = VoiceContinuityProbe.Report(outcome: report.outcome,
            phaseA: report.phaseA, phaseB: report.phaseB,
            baseline: report.baseline, duplicateStarts: report.duplicateStarts,
            hostOpenAttempted: report.hostOpenAttempted,
            detail: report.detail + (closeAttempted ? " 已请求关闭麦克风。" : " 断连导致关闭命令无法送达。"),
            decoderSummary: report.decoderSummary)
        clearVoiceFrameState()
        publishProbeUpdate("诊断采样已结束，正在关闭麦克风并恢复普通语音。")
        let token = probeGeneration
        let connection = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.probeGeneration == token, self.generation == connection else { return }
            self.completeVoiceProbeCleanup()
        }
        probeCleanupWork = work
        // Consume STOP echoes and already-queued audio without re-entering VoiceBridge.
        queue.asyncAfter(deadline: .now() + .milliseconds(500), execute: work)
    }

    private func completeVoiceProbeCleanup() {
        guard let report = probePendingReport else { return }
        let completion = probeCompletion
        probeGeneration += 1 // invalidates every scheduled action from this experiment
        probeWork?.cancel()
        probeCleanupWork?.cancel()
        probeWork = nil
        probeCleanupWork = nil
        voiceContinuityProbe = nil
        probePendingReport = nil
        probeUpdate = nil
        probeCompletion = nil
        clearVoiceFrameState()
        if let completion { DispatchQueue.main.async { completion(report) } }
    }

    private func interruptVoiceContinuityProbe(_ outcome: VoiceContinuityProbe.Report.Outcome,
                                               detail: String) {
        guard let probe = voiceContinuityProbe else { return }
        applyVoiceProbeEffects(probe.stop(outcome, detail: detail))
        // Connection/app teardown cannot leave a timer waiting for a dead generation.
        completeVoiceProbeCleanup()
    }

    /// A recoverable notification/value error does not detach the peripheral.
    /// Keep the CLOSE echo quarantine so late events cannot trigger normal voice.
    private func stopVoiceContinuityProbe(_ outcome: VoiceContinuityProbe.Report.Outcome,
                                          detail: String) {
        guard let probe = voiceContinuityProbe else { return }
        applyVoiceProbeEffects(probe.stop(outcome, detail: detail))
    }

    private func clearVoiceFrameState() {
        streaming = false
        micOpenPending = false
        pendingSync = nil
        headerMode = false
        frameFormatProbed = false
        probeBuffer.removeAll(keepingCapacity: false)
        waitingForResync = false
        accumulator = FrameAccumulator(frameSize: capsFrameLen)
    }

    // MARK: - 连接策略

    private func attemptConnect() {
        guard shouldRun, central.state == .poweredOn, peripheral == nil else { return }

        // Explicit display/wake windows may request one known peer directly.
        // Outside that window preserve the original connected-list/scan behavior.
        let now = ProcessInfo.processInfo.systemUptime
        if reconnectPlan.takeKnownAttempt(now: now),
           let rawID = defaults.string(forKey: Self.rememberedPeripheralKey),
           let id = UUID(uuidString: rawID) {
            if let known = central.retrievePeripherals(withIdentifiers: [id]).first {
                log("ATVV_FOUND_KNOWN (locally verified UUID)")
                connect(to: known)
                return
            }
            log("ATVV_KNOWN unavailable in CoreBluetooth cache; falling back")
        }

        // 首选：系统已因 HID 保持连接，直接取回已连接外设（最常见路径）。
        let connected = central.retrieveConnectedPeripherals(withServices: [serviceUUID])
        if let p = connected.first {
            log("ATVV_FOUND_CONNECTED name=\(p.name ?? "?")")
            connect(to: p)
            return
        }

        // 否则扫描该 service。
        if !central.isScanning {
            log("ATVV_SCAN_START service=\(serviceUUID.uuidString)")
            central.scanForPeripherals(withServices: [serviceUUID], options: nil)
        }
    }

    private func connect(to p: CBPeripheral) {
        guard shouldRun, central.state == .poweredOn, peripheral == nil else { return }
        interruptVoiceContinuityProbe(.disconnected, detail: "蓝牙连接代次改变，诊断已终止。")
        central.stopScan()
        // 新连接开一代，旧代闭包全部作废。
        generation += 1
        resetSessionState()
        peripheral = p
        p.delegate = self
        pendingDisconnectReason = nil
        connectionWindowToken = reconnectPlan.activeToken(now: ProcessInfo.processInfo.systemUptime)
        log("CONNECTING gen=\(generation)")
        central.connect(p, options: nil)
        schedulePendingConnectTimeout()
    }

    private func schedulePendingConnectTimeout() {
        pendingConnectWork?.cancel()
        let g = generation
        let delay = reconnectPlan.pendingTimeout(now: ProcessInfo.processInfo.systemUptime)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.shouldRun, self.generation == g else { return }
            self.pendingConnectWork = nil
            self.cancelPendingConnect(reason: "BLE connection attempt timed out")
        }
        pendingConnectWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Cancellation is completed by didFail/didDisconnect, then the usual backoff
    /// resumes discovery. Keeping peripheral attached prevents same-object reuse
    /// before a terminal callback and preserves existing callback cleanup semantics.
    private func cancelPendingConnect(reason: String) {
        guard let p = peripheral, p.state == .connecting,
              !pendingConnectionCancellation else { return }
        pendingConnectionCancellation = true
        pendingConnectWork?.cancel()
        pendingConnectWork = nil
        pendingDisconnectReason = reason
        log("CONNECT_CANCEL_PENDING reason=\(reason)")
        central.cancelPeripheralConnection(p)
    }

    private func rememberVerifiedPeripheral() {
        guard capsReady, capsRequested, audioSubscribed, controlSubscribed,
              let p = peripheral, p.state == .connected else { return }
        let value = p.identifier.uuidString
        if defaults.string(forKey: Self.rememberedPeripheralKey) != value {
            defaults.set(value, forKey: Self.rememberedPeripheralKey)
            log("ATVV_KNOWN saved after valid capability handshake")
        }
    }

    private func resetSessionState() {
        onRequestVoice = ATVVOnRequestVoice()
        onRequestTrialChosen = false
        onRequestSafetyGuard = false
        onRequestRetiredHostGuard = false
        onRequestLease = nil
        standardFallbackWork?.cancel()
        standardFallbackWork = nil
        pendingConnectWork?.cancel()
        pendingConnectWork = nil
        connectionWindowToken = nil
        pendingConnectionCancellation = false
        batteryRefreshWork?.cancel()
        batteryRefreshWork = nil
        batteryChar = nil
        txChar = nil
        audioChar = nil
        controlChar = nil
        audioSubscribed = false
        controlSubscribed = false
        capsRequested = false
        capsReady = false
        micOpenPending = false
        streaming = false
        continuation = ATVVVoiceContinuation()
        continuationEpoch &+= 1
        continuationWork?.cancel()
        continuationWork = nil
        pendingSync = nil
        headerMode = false
        frameFormatProbed = false
        probeBuffer.removeAll(keepingCapacity: true)
        waitingForResync = false
        accumulator = FrameAccumulator(frameSize: capsFrameLen)
    }

    /// 标准 Battery Service 支持 notify，但部分固件只在电量跨档时通知。
    /// 首读之外每 60 秒轻量补读一次，也能覆盖首次回调/界面订阅竞态。
    private func scheduleBatteryRefresh() {
        batteryRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.shouldRun,
                  let peripheral = self.peripheral,
                  let characteristic = self.batteryChar else { return }
            peripheral.readValue(for: characteristic)
            self.scheduleBatteryRefresh()
        }
        batteryRefreshWork = work
        queue.asyncAfter(deadline: .now() + 60, execute: work)
    }

    private func teardownConnection(disconnect: Bool) {
        interruptVoiceContinuityProbe(.disconnected, detail: "蓝牙连接结束，诊断已终止。")
        // Invalidate reconnect work even if stop/start happens within its delay.
        generation += 1
        if let p = peripheral {
            // 代际隔离：摘掉旧外设的 delegate，杜绝跨代的 peripheral 级回调回流。
            p.delegate = nil
            if disconnect {
                central.cancelPeripheralConnection(p)
            }
        }
        central.stopScan()
        peripheral = nil
        pendingDisconnectReason = nil
        resetSessionState()
    }

    private func scheduleReconnect() {
        guard shouldRun else { return }
        let delay = ATVVBridge.backoff[min(reconnectAttempt, ATVVBridge.backoff.count - 1)]
        reconnectAttempt += 1
        let g = generation
        log("RECONNECT scheduled in \(delay)s (attempt \(reconnectAttempt))")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // 期间若已发起新连接（generation 变动）或被 stop，放弃本次重连。
            guard self.shouldRun, self.generation == g, self.peripheral == nil else { return }
            self.attemptConnect()
        }
    }

    // MARK: - 代际隔离

    /// 回调入口统一校验：该外设必须是当前代正在跟踪的活动外设。
    ///
    /// 纯 `peripheral === self.peripheral` 身份检查不足以应对同一 CBPeripheral 对象跨代复用，
    /// 因此叠加两道防线：(1) teardown 时摘除旧外设 delegate；(2) 此处要求 peripheral 非 nil
    /// 且身份相等。connect() 每次递增 generation 并把新外设设为唯一活动对象，从而任何旧代
    /// 遗留的、身份不符或在 teardown 后到达的回调都会被此守卫丢弃。
    private func isCurrent(_ p: CBPeripheral) -> Bool {
        return peripheral != nil && p === peripheral
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("BT_POWERED_ON")
            if shouldRun { attemptConnect() }
        case .poweredOff:
            log("BT_POWERED_OFF")
            delegate?.atvvDisconnected(error: "Bluetooth powered off")
            teardownConnection(disconnect: false)
        case .unauthorized:
            log("BT_UNAUTHORIZED")
            stopVoiceContinuityProbe(.disconnected, detail: "蓝牙授权失效。")
            delegate?.atvvDisconnected(error: "Bluetooth unauthorized")
        case .unsupported:
            log("BT_UNSUPPORTED")
            stopVoiceContinuityProbe(.disconnected, detail: "蓝牙不可用。")
            delegate?.atvvDisconnected(error: "Bluetooth unsupported")
        default:
            log("BT_STATE=\(central.state.rawValue)")
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        // S6：已在连接/已连接（self.peripheral 非 nil）时忽略新广播，避免重复 connect。
        guard shouldRun, self.peripheral == nil else {
            log("ATVV_DISCOVERED ignored (already connecting/connected)")
            return
        }
        log("ATVV_DISCOVERED name=\(peripheral.name ?? "?") rssi=\(RSSI)")
        connect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // C3：连接成功回调也需代际校验，丢弃旧代/非活动外设的迟到回调。
        guard isCurrent(peripheral) else {
            log("CONNECTED ignored (stale peripheral)")
            return
        }
        // A timeout may have requested cancellation just before this callback was
        // queued. Do not promote that cancelled attempt into an active session.
        guard !pendingConnectionCancellation else {
            log("CONNECTED after pending cancellation; cancelling local attempt")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        pendingConnectWork?.cancel()
        pendingConnectWork = nil
        reconnectAttempt = 0
        log("CONNECTED name=\(peripheral.name ?? "?")")
        // 同时发现 ATVV 与标准电池服务；电池纯只读旁路，不参与握手状态机。
        peripheral.discoverServices([serviceUUID, batteryServiceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        // C3：非当前活动外设的失败回调不得清掉正在跟踪的 peripheral。
        guard isCurrent(peripheral) else {
            log("CONNECT_FAILED ignored (stale peripheral)")
            return
        }
        log("CONNECT_FAILED error=\(error?.localizedDescription ?? "nil")")
        interruptVoiceContinuityProbe(.disconnected, detail: "蓝牙连接失败。")
        self.peripheral?.delegate = nil
        self.peripheral = nil
        pendingDisconnectReason = nil
        resetSessionState()
        scheduleReconnect()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        // C3：仅处理当前活动外设的断连。
        guard isCurrent(peripheral) else {
            log("DISCONNECTED ignored (stale peripheral)")
            return
        }
        // C7：优先用系统错误，否则用主动断连时暂存的原因；两者都无则 nil。
        let msg = error?.localizedDescription ?? pendingDisconnectReason
        pendingDisconnectReason = nil
        log("DISCONNECTED error=\(msg ?? "nil")")
        interruptVoiceContinuityProbe(.disconnected, detail: "诊断期间蓝牙断连；未自动续测。")
        delegate?.atvvDisconnected(error: msg)
        peripheral.delegate = nil
        self.peripheral = nil
        resetSessionState()
        scheduleReconnect()
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(peripheral) else { return }
        if let error {
            log("SERVICE_DISCOVERY_ERROR \(error.localizedDescription)")
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
            // C7：只暂存原因并 cancel，由 didDisconnectPeripheral 统一发一次断连事件。
            log("ATVV_SERVICE_MISSING")
            pendingDisconnectReason = "ATVV service not found"
            central.cancelPeripheralConnection(peripheral)
            return
        }
        log("ATVV_SERVICE_FOUND")
        peripheral.discoverCharacteristics([txUUID, audioUUID, controlUUID], for: service)
        // 电池服务（可选，缺失不影响语音链路）。
        if let batt = peripheral.services?.first(where: { $0.uuid == batteryServiceUUID }) {
            peripheral.discoverCharacteristics([batteryLevelUUID], for: batt)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard isCurrent(peripheral) else { return }
        if let error {
            log("CHAR_DISCOVERY_ERROR \(error.localizedDescription)")
            return
        }
        // 电池服务分支：读一次 + 订阅 notify 后即返回，绝不进入下方 ATVV 特征齐备校验。
        if service.uuid == batteryServiceUUID {
            if let c = service.characteristics?.first(where: { $0.uuid == batteryLevelUUID }) {
                batteryChar = c
                peripheral.readValue(for: c)
                if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: c)
                }
                scheduleBatteryRefresh()
                log("BATTERY_CHAR_FOUND")
            }
            return
        }
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case txUUID:      txChar = c
            case audioUUID:   audioChar = c
            case controlUUID: controlChar = c
            default: break
            }
        }
        guard let audioChar, let controlChar, txChar != nil else {
            // C7：同上，只暂存原因并 cancel，避免双重断连回调。
            log("CHAR_MISSING tx=\(txChar != nil) audio=\(audioChar != nil) control=\(controlChar != nil)")
            pendingDisconnectReason = "ATVV characteristics incomplete"
            central.cancelPeripheralConnection(peripheral)
            return
        }
        log("ATVV_CHARS_FOUND")
        peripheral.setNotifyValue(true, for: audioChar)
        peripheral.setNotifyValue(true, for: controlChar)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral) else { return }
        if let error {
            log("NOTIFY_ERROR \(characteristic.uuid) \(error.localizedDescription)")
            stopVoiceContinuityProbe(.disconnected, detail: "蓝牙通知失效，诊断已终止。")
            return
        }
        if characteristic.uuid == audioUUID { audioSubscribed = characteristic.isNotifying }
        if characteristic.uuid == controlUUID { controlSubscribed = characteristic.isNotifying }
        if voiceContinuityProbe != nil && (!audioSubscribed || !controlSubscribed) {
            stopVoiceContinuityProbe(.disconnected, detail: "语音通知订阅失效，诊断已终止。")
        }

        // audio + control 都订阅完成后发 GET_CAPS 启动握手。
        if audioSubscribed && controlSubscribed && !capsRequested {
            capsRequested = true
            sendGetCaps()
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral) else { return }
        if let error {
            log("VALUE_ERROR \(characteristic.uuid) \(error.localizedDescription)")
            applyOnRequestEffects(onRequestVoice.error("On-request蓝牙通知读取失败"))
            stopVoiceContinuityProbe(.interrupted, detail: "蓝牙数据读取出错，本次不判定支持。")
            return
        }
        guard let data = characteristic.value else { return }
        switch characteristic.uuid {
        case controlUUID: handleControl(data)
        case audioUUID:   handleAudio(data)
        case batteryLevelUUID:
            if let pct = Self.parseBatteryLevel(data) {
                batteryPercent = pct
                log("BATTERY \(pct)%")
                onBatteryLevel?(pct)
            }
        default: break
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral), characteristic.uuid == txUUID, error != nil else { return }
        applyOnRequestEffects(onRequestVoice.error("On-request命令写入失败"))
        guard let probe = voiceContinuityProbe, !probe.isFinished,
              probeConnectionGeneration == generation else { return }
        applyVoiceProbeEffects(probe.stop(.interrupted,
            detail: "ATVV命令写入报告错误，本次不判定支持。"))
    }

    // MARK: - 握手状态机（严格按 DESIGN.md §1.3 时序）

    private func sendGetCaps() {
        if !onRequestTrialChosen {
            onRequestTrialChosen = true
            if let id = peripheral?.identifier,
               !onRequestFailedPeers.contains(id),
               defaults.string(forKey: Self.onRequestTrialPeripheralKey).flatMap(UUID.init(uuidString:)) == id,
               defaults.string(forKey: Self.rememberedPeripheralKey).flatMap(UUID.init(uuidString:)) == id {
                onRequestSafetyGuard = true
                onRequestVoice.negotiate(nowNs: DispatchTime.now().uptimeNanoseconds)
            }
        }
        continuityLog("GET_CAPS requested-model=\(onRequestVoice.isEnabled ? "0x00 on-request trial" : "0x03 standard")")
        writeCommand(Self.capabilitiesCommand(onRequest: onRequestVoice.isEnabled))
        scheduleContinuationTick()
    }

    private func writeCommand(_ payload: [UInt8]) {
        guard let tx = txChar, let p = peripheral else { return }
        p.writeValue(Data(payload), for: tx,
                     type: ATVVBridge.preferredWriteType(for: tx.properties))
    }

    private func handleControl(_ data: Data) {
        guard let op = data.first else { return }
        let b = [UInt8](data)
        if let probe = voiceContinuityProbe {
            // Finished probes remain installed briefly to absorb CLOSE/STOP echoes.
            guard !probe.isFinished, probeConnectionGeneration == generation else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            switch op {
            case 0x08: applyVoiceProbeEffects(probe.physicalRequest(nowNs: now))
            case 0x04:
                sessionID = Self.parseStreamSessionID(b)
                applyVoiceProbeEffects(probe.streamStarted(nowNs: now,
                    sessionID: b.count >= 4 ? sessionID : nil))
            case 0x00: applyVoiceProbeEffects(probe.streamStopped(nowNs: now))
            case 0x0A:
                if let sync = Self.parseSync(b) {
                    probe.sync(predictor: sync.predictor, stepIndex: sync.stepIndex)
                } else { probe.malformedSync() }
            case 0x0B:
                if Self.parseCapabilities(b) != Capabilities(version: protocolVersion,
                    codecMask: codecMask, frameSize: capsFrameLen) {
                    applyVoiceProbeEffects(probe.stop(.interrupted, detail: "诊断期间能力协商发生变化。"))
                }
            default: break
            }
            return
        }
        switch op {

        case 0x0B: // 能力帧
            handleCaps(b)

        case 0x08: // 用户按下语音键，请求开麦
            if onRequestVoice.isEnabled {
                continuityLog("ON_REQUEST MIC_REQUEST observed; physical HID owns OPEN")
                onRequestVoice.remoteRequest(nowNs: DispatchTime.now().uptimeNanoseconds)
                scheduleContinuationTick()
                return
            }
            if onRequestSafetyGuard, onRequestVoice.heldToken == nil {
                log("MIC_REQUEST ignored after trial (physical key released)")
                return
            }
            guard continuation.physicalRequest() else { return }
            log("MIC_REQUEST (0x08)")
            // S8：能力帧尚未就绪时暂存请求，caps 完成后补发 MIC_OPEN。
            if capsReady {
                sendMicOpen()
            } else {
                micOpenPending = true
                log("MIC_REQUEST deferred (caps not ready)")
            }

        case 0x04: // 流开始
            handleStreamStart(b)

        case 0x0A: // 同步帧
            handleSyncFrame(b)

        case 0x00: // 流结束（v1 第二字节明确区分 timeout / HTT release 等）
            handleStreamStop(reason: protocolVersion >= 0x0100 ? b.dropFirst().first : nil)

        case 0x0C: // MIC_OPEN_ERROR: no retry loop on a rejected host reopen.
            if onRequestVoice.isEnabled {
                applyOnRequestEffects(onRequestVoice.error("遥控器拒绝On-request MIC_OPEN"))
                scheduleContinuationTick()
                return
            }
            applyContinuationEffects(continuation.transportError("遥控器拒绝MIC_OPEN"))
            scheduleContinuationTick()

        default:
            log("CTL_UNKNOWN op=\(hex(op))")
        }
    }

    private func handleCaps(_ b: [UInt8]) {
        guard let caps = ATVVBridge.parseCapabilities(b) else {
            if onRequestVoice.isEnabled {
                applyOnRequestEffects(onRequestVoice.error("On-request CAP_RESP无有效16kHz能力"))
                scheduleContinuationTick()
                return
            }
            log("CAPS_REJECTED len=\(b.count) (malformed or no 16kHz codec)")
            pendingDisconnectReason = "invalid capabilities or remote does not support 16kHz codec"
            if let p = peripheral { central.cancelPeripheralConnection(p) }
            return
        }

        protocolVersion = caps.version
        codecMask = caps.codecMask
        capsFrameLen = caps.frameSize
        accumulator = FrameAccumulator(frameSize: capsFrameLen)

        let interactionModel: UInt8? = caps.version >= 0x0100 && b.count >= 5 ? b[4] : nil
        continuityLog("CAP_RESP version=\(hex16(protocolVersion)) codecs=\(hex16(codecMask)) frame=\(capsFrameLen) interaction-model=\(interactionModel.map { hex($0) } ?? "absent") requested=\(onRequestVoice.isEnabled ? "on-request" : "standard") raw=\(hexBytes(b))")
        selectedCodec = 0x02
        let wasReady = capsReady
        capsReady = true
        let acceptedStandardFallback = standardFallbackWork != nil
        standardFallbackWork?.cancel()
        standardFallbackWork = nil
        if acceptedStandardFallback {
            onRequestSafetyGuard = false
            continuityLog("ON_REQUEST STANDARD_RESTORED; ordinary MIC_REQUEST/physical START handling resumed")
        }
        if onRequestVoice.isEnabled {
            applyOnRequestEffects(onRequestVoice.capabilities(version: caps.version,
                interactionModel: interactionModel, nowNs: DispatchTime.now().uptimeNanoseconds))
            scheduleContinuationTick()
            guard capsReady else { return } // Failed trial is now negotiating standard CAPS.
            continuityLog("ON_REQUEST CAPS_ACCEPTED (awaiting actual host START validation)")
        }
        rememberVerifiedPeripheral()
        log("CAPS_OK selectedCodec=0x02, awaiting mic key")
        // UI 的“遥控器已连接”必须代表 ATVV 能力协商完成，而不只是 BLE 链路建成。
        if !wasReady {
            delegate?.atvvConnected(deviceName: peripheral?.name ?? "MI RC")
        }

        // S8：若开麦请求早于能力帧到达，此刻补发 MIC_OPEN。
        if micOpenPending {
            micOpenPending = false
            guard !onRequestSafetyGuard || onRequestVoice.heldToken != nil else { return }
            log("MIC_OPEN (deferred, caps now ready)")
            sendMicOpen()
        }
    }

    private func sendMicOpen() {
        guard !onRequestSafetyGuard || onRequestVoice.heldToken != nil else {
            log("MIC_OPEN suppressed (physical key released after trial)")
            return
        }
        let payload = ATVVBridge.microphoneOpenCommand(version: protocolVersion,
                                                       codec: selectedCodec)
        log("MIC_OPEN \(hexBytes(payload))")
        writeCommand(payload)
    }

    private func handleStreamStart(_ b: [UInt8]) {
        let parsedID = b.count >= 4 ? ATVVBridge.parseStreamSessionID(b) : nil
        let reason: UInt8? = protocolVersion >= 0x0100 && b.count >= 2 ? b[1] : nil
        continuityLog("AUDIO_START reason=\(reason.map { hex($0) } ?? "absent") streamID=\(parsedID.map { hex16($0) } ?? "absent") raw=\(hexBytes(b))")
        if onRequestVoice.isEnabled {
            // A START before CAP_RESP is not proof that the trial was accepted.
            if !onRequestVoice.isOnRequest {
                applyOnRequestEffects(onRequestVoice.error("On-request能力确认前收到START"))
                if reason != 1 && reason != 3 {
                    writeCommand(Self.microphoneCloseCommand(version: protocolVersion, sessionID: parsedID ?? 0))
                }
            } else {
                applyOnRequestEffects(onRequestVoice.started(reason: reason, streamID: parsedID,
                    nowNs: DispatchTime.now().uptimeNanoseconds))
            }
            scheduleContinuationTick()
            // A physical START is already the remote's live stream. Preserve this
            // press even if its HID DOWN trails the BLE notification slightly.
            if reason != 1 && reason != 3 { return }
        }
        if onRequestSafetyGuard || onRequestRetiredHostGuard, reason != 1 && reason != 3,
           onRequestVoice.heldToken == nil || !capsReady {
            // A delayed response to the retired trial must not start listening.
            writeCommand(Self.microphoneCloseCommand(version: protocolVersion, sessionID: parsedID ?? 0))
            continuityLog("AUDIO_START rejected after trial (released or CAPS pending)")
            return
        }
        let effects = continuation.started(sessionID: parsedID, supportsExtension: protocolVersion >= 0x0100 && parsedID != 0xff, physicalStart: protocolVersion >= 0x0100 && b.count >= 2 && (b[1] == 0x01 || b[1] == 0x03), nowNs: DispatchTime.now().uptimeNanoseconds)
        if effects.contains(.begin) || effects.contains(.segment) {
            sessionID = parsedID ?? 0
            log("AUDIO_START sessionID=\(hex16(sessionID))")
        }
        applyContinuationEffects(effects)
        scheduleContinuationTick()
    }

    private func handleSyncFrame(_ b: [UInt8]) {
        guard streaming else { return }
        guard let sync = ATVVBridge.parseSync(b) else { return }
        let predictor = sync.predictor
        let step = sync.stepIndex

        // S11：同步帧标志一个干净的帧边界。先丢弃 accumulator/probe 中的残余半帧，
        // 避免把错位的旧字节拼进新帧。
        accumulator.reset()
        probeBuffer.removeAll(keepingCapacity: true)

        // C5：帧长错乱进入 waitingForResync 后，0x0A 是唯一恢复点——重新探测帧格式并恢复接收。
        if waitingForResync {
            waitingForResync = false
            frameFormatProbed = false
            log("RESYNC on 0x0A")
        }

        pendingSync = (predictor: predictor, stepIndex: step)
        log("SYNC predictor=\(predictor) step=\(step)")
    }

    private func handleStreamStop(reason: UInt8?) {
        continuityLog("remote-stop version=\(hex16(protocolVersion)) session=\(hex16(sessionID)) reason=\(reason.map { hex($0) } ?? "absent") segmentMs=\(segmentElapsedMs())")
        // The policy consumes the first STOP and absorbs every CLOSE echo. A
        // firmware boundary pauses audio while HID release gets 200ms to arrive.
        streaming = false
        if onRequestVoice.isEnabled {
            applyOnRequestEffects(onRequestVoice.stopped())
            scheduleContinuationTick()
            return
        }
        applyContinuationEffects(continuation.stopped(reason: .init(byte: reason), nowNs: DispatchTime.now().uptimeNanoseconds))
        scheduleContinuationTick()
    }

    private func sendMicClose() {
        let payload = ATVVBridge.microphoneCloseCommand(version: protocolVersion,
                                                        sessionID: sessionID)
        log("MIC_CLOSE \(hexBytes(payload))")
        writeCommand(payload)
    }

    // MARK: - 音频帧

    private func handleAudio(_ data: Data) {
        // Raw observer is intentionally before the production streaming guard. During
        // A, logical streaming stays false after STOP; no audio/voice delegate escapes.
        if let probe = voiceContinuityProbe {
            guard probeConnectionGeneration == generation, !probe.isFinished else { return }
            applyVoiceProbeEffects(probe.audio(data, nowNs: DispatchTime.now().uptimeNanoseconds))
            return
        }
        // C2：0x04 之前 / 0x00 之后到达的音频帧一律丢弃（非流内数据）。
        guard streaming else { return }

        // C5：帧长错乱后进入等待重同步——丢弃所有音频，直到 0x0A 重新对齐。
        if waitingForResync {
            return
        }

        // 空包不消耗探测机会，直接忽略。
        guard !data.isEmpty else { return }

        // 帧头探测（C5）：对累计缓冲探测而非仅首包，容忍分包/粘包。
        if !frameFormatProbed {
            probeBuffer.append(data)
            // 尚未累计到一个能力帧长，继续等更多分包（探测窗口内允许分包）。
            guard probeBuffer.count >= capsFrameLen else { return }

            let plain = capsFrameLen
            let headered = capsFrameLen + 6
            if probeBuffer.count == headered || (probeBuffer.count % headered == 0 && probeBuffer.count % plain != 0) {
                // 含 6 字节帧头版本。
                headerMode = true
                accumulator = FrameAccumulator(frameSize: headered)
                log("AUDIO_HEADER_MODE on-wire frame=\(headered) (payload \(plain))")
            } else if probeBuffer.count % plain == 0 {
                // 裸能力帧版本。
                headerMode = false
                accumulator = FrameAccumulator(frameSize: plain)
                log("AUDIO_PLAIN_MODE frame=\(plain)")
            } else {
                // 长度对不上任何整数倍：不硬切。丢弃缓冲并等待下一个 0x0A 同步帧再恢复。
                log("AUDIO_FRAME_SIZE_MISMATCH got=\(probeBuffer.count) caps=\(plain), discarding + await resync")
                probeBuffer.removeAll(keepingCapacity: true)
                waitingForResync = true
                return
            }

            frameFormatProbed = true
            // 把探测期间累计的数据交给帧累加器切帧。
            let seed = probeBuffer
            probeBuffer.removeAll(keepingCapacity: true)
            emitFrames(accumulator.append(seed))
            return
        }

        emitFrames(accumulator.append(data))
    }

    private func emitFrames(_ frames: [Data]) {
        for raw in frames {
            if headerMode && raw.count == capsFrameLen + 6 {
                emitHeaderedFrame(raw)
            } else {
                emit(raw, sync: takePendingSync())
            }
        }
    }

    /// 剥离 remote-bridge-hub 6 字节帧头 [序列号2B + pad1B + predictor2B + stepIndex1B]，
    /// 其中 predictor/stepIndex 作为该帧 sync。
    // ponytail: S1 —— 6 字节帧头的字段布局（序列号/pad/predictor/step 偏移）来自参考实现推断，
    // 尚未在本型号实机抓包验证。风险：布局不符会导致每帧 sync 错位、音质异常。
    // 升级路径：实机抓一段 headerMode 音频，对齐偏移；必要时把 be16(b,3)/b[5] 的取值做成可配置。
    private func emitHeaderedFrame(_ raw: Data) {
        let b = [UInt8](raw)
        let predictor = Int16(bitPattern: be16(b, 3))
        let step = Int(b[5])
        let payload = raw.subdata(in: (raw.startIndex + 6)..<raw.endIndex)
        // 头部自带 sync 优先；同时消费任何挂起的 0x0A sync 以免陈旧。
        _ = takePendingSync()
        emit(payload, sync: (predictor: predictor, stepIndex: step))
    }

    /// 取出并清空挂起的同步帧（只随第一帧发出一次）。
    private func takePendingSync() -> (predictor: Int16, stepIndex: Int)? {
        defer { pendingSync = nil }
        return pendingSync
    }

    private func emit(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?) {
        // Only complete, decodable-size payloads confirm a host-opened segment.
        guard streaming, frame.count == capsFrameLen,
              sync.map({ (0...88).contains($0.stepIndex) }) ?? true else { return }
        onRequestVoice.audioFrame(nowNs: DispatchTime.now().uptimeNanoseconds)
        applyContinuationEffects(continuation.audioFrame(nowNs: DispatchTime.now().uptimeNanoseconds))
        guard streaming else { return }
        if continuationFirstFramePending {
            continuationFirstFramePending = false
            continuityLog("reopen-first-frame session=\(hex16(sessionID)) segmentMs=\(segmentElapsedMs()) bytes=\(frame.count)")
        }
        delegate?.atvvAudioFrame(frame, sync: sync)
    }

    // MARK: - 工具

    private func log(_ msg: String) {
        delegate?.atvvLog("ATVV \(msg)")
    }

    /// 从字节数组安全读取大端 16-bit（越界返回 0）。
    private func be16(_ b: [UInt8], _ i: Int) -> UInt16 {
        guard i + 1 < b.count else { return 0 }
        return (UInt16(b[i]) << 8) | UInt16(b[i + 1])
    }

    private func hex(_ v: UInt8) -> String { String(format: "0x%02X", v) }
    private func hex16(_ v: UInt16) -> String { String(format: "0x%04X", v) }
    private func hexBytes(_ b: [UInt8]) -> String {
        b.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
