import Foundation
import os

/// TapEngine 回调线程同步读取的原子分流快照（M3 方向键三态分流）。
/// 写方在引擎串行 queue 内整体替换，读方（CGEventTap runloop 线程）无阻塞读；
/// 允许毫秒级陈旧（见 MappingEngine.publishTapRoute 的竞争窗口注释），但保证不撕裂。
struct TapRoute: Sendable {
    /// 生效层（0=基础层）。非 0 时方向键必须走引擎（层覆盖可能改语义）。
    var effectiveLayer: Int = 0
    /// ok 键是否物理按住（手势前置条件，按住期间方向键走引擎）。
    /// 注意：TapEngine 分流时用自身在 tap 回调里同步锁存的 OK 物理态覆盖此字段
    /// （本字段经引擎 queue 异步更新、可能滞后毫秒级），此处仅作兜底/调试参考。
    var okDown: Bool = false
    /// 「纯原生 tap」的方向键集合：tap=对应原生方向键 keyStroke 且无 hold/double。
    /// layers 允许存在——层激活与否由 effectiveLayer 单独把关。
    var nativeDirections: Set<RemoteKey> = []
    /// M5 v2 浮层捕获态：true=有浮层打开，遥控键（含方向键）必须全部吞给引擎，
    /// 由引擎转发给浮层的 OverlayKeyHandler，绝不透传原生方向键。
    var uiCapture: Bool = false
    /// 鼠标模式捕获态：true=方向键吞给引擎（MouseMode.handle 消费为光标移动）。
    /// 引擎快照不维护此位——TapEngine 分流时实时读 MouseMode.shared.isActive 填充。
    var mouseCapture: Bool = false
    /// 调度中心模式捕获态：true=方向键吞给引擎，用左右切换 Space。
    /// 与 mouseCapture 一样由 TapEngine 在事件回调时实时填充。
    var systemUICapture: Bool = false
}

/// 按键映射状态机（DESIGN.md §3.1-§3.3）。
///
/// 职责：把 `HIDEngine` 产出的原始 `ButtonEvent` 流，按每个物理键的触发模型
/// （tap / hold / double / gesture / layer）解析成 `Action`，交给 `ActionRunning` 执行。
/// 不碰硬件、不碰 UI，纯逻辑 + 定时器。
///
/// 触发模型（逐键、互相独立的小状态机）：
/// - tap：按下后在 holdMs 内松开 = 短按。若该键配了 `double` 且 `doubleMs>0`，松开后进入
///   `waitingDouble`，等满 doubleMs 窗口确认没有第二次按下才发 tap；否则（无 double 或
///   doubleMs==0）松开即零延迟发 tap。
/// - hold：按住超过 holdMs 未松开 = 长按（串行 queue 上 asyncAfter 定时）。触发后打
///   `holdFired` 标记，松开时不再补发 tap。
/// - double：`doubleMs>0` 时，`waitingDouble` 期间的第二次按下即判定双击，立即发 `double`
///   动作并吞掉这次按下的 tap/hold。
/// - gesture（仅 ok 键）：ok 物理按住期间若有方向键按下，发 `ok.gesture[方向]`，
///   并同时抑制本次 ok 的 tap 和该方向键自身动作。即使已越过 hold 阈值仍可触发，
///   符合用户“先按住、再选方向”的自然操作节奏。
/// - layer：hold 动作为 `.layerMomentary(n)` 时，按住期间生效层 n，松开回落；`.layerToggle(n)`
///   点击锁定/解锁。生效层变化调 `delegate.layerChanged`。层激活时，其他键的短按优先查
///   `binding.layers["\(层)"]`，缺失再退回 `tap`。
///
/// 绑定解析：per-app overlay 按动作槽覆盖；同一键未声明的 tap/hold/double/手势/模式动作
/// 继续继承 global，避免 App Profile 覆盖短按后意外丢掉全局手势或功能模式。
///
/// 线程模型：对外方法（`setConfig`/`setActiveProfile`/`handle`）都把工作投递到同一条串行
/// queue，所有可变状态与定时器回调都只在该 queue 上读写。定时器不用 DispatchWorkItem 取消，
/// 而是每个键持一个自增 `seq` 令牌，回调进来先校验令牌是否仍是最新——按下/松开/被抢占都会
/// 递增令牌，从而作废在途的旧定时器（等价于取消，且对重入更稳）。
///
/// 并发标注：隔离由串行 queue 而非编译器保证，故 `@unchecked Sendable`（同 `ATVVBridge`）。
final class MappingEngine: @unchecked Sendable {

    // MARK: - 逐键状态

    private enum Phase {
        case idle           // 空闲
        case down           // 物理按下中，hold 定时器在途
        case waitingDouble  // 已松开一次，等 doubleMs 窗口确认是否双击
        case consumed       // 本次按压已决断（双击/被手势吞），等物理松开，松开时不产出
    }

    private struct KeyState {
        var phase: Phase = .idle
        var seq: Int = 0            // 定时器令牌：任何状态迁移都自增以作废在途回调
        var holdFired = false       // 本次按压的 hold 是否已触发
        var suppressTap = false     // 手势吞掉了本键（ok）的 tap，松开时不产出
    }

    // MARK: - 依赖与配置

    private let runner: ActionRunning
    private weak var delegate: MappingEngineDelegate?

    private var config: MappingConfig
    private var globalProfile: [String: KeyBinding]
    private var activeOverlay: [String: KeyBinding]?   // 当前前台 app 的覆盖层（nil=纯 global）
    private var activeBundleID: String?

    // MARK: - 运行时状态

    private var states: [RemoteKey: KeyState] = [:]

    /// 锁定层（layerToggle 设置，0=基础层）。
    private var lockedLayer = 0
    /// 瞬时层（layerMomentary 设置，按住期间覆盖 lockedLayer）。
    private var momentaryLayer: Int?
    /// 瞬时层的持有键，松开时清除。
    private var momentaryOwner: RemoteKey?
    /// 上次通知过的生效层，去重 layerChanged。
    private var lastNotifiedLayer = 0
    /// 锁定层长时无遥控操作自动回到基础层，防止用户忘记退出后按键语义一直改变。
    static let lockedLayerIdleMs = 20_000
    /// 自增令牌作废旧的空闲回调，与按键定时器使用同一模式。
    private var lockedLayerIdleSeq = 0

    /// 生效层 = 瞬时层优先，否则锁定层。
    private var effectiveLayer: Int { momentaryLayer ?? lockedLayer }

    /// ok 键物理按住标记（快照用，独立于 states 的相位机）。
    private var okPhysicallyDown = false

    /// 浮层键捕获（M5 v2「UI 模态路由」）：非 nil 时按键事件不走动作分发，
    /// 经 mainDispatch 投递到主线程交给浮层处理；浮层关闭（置 nil）即恢复。
    private var overlayHandler: ((ButtonEvent) -> Void)?
    private var systemDialogCapture: SystemDialogCapture?
    private var systemDialogPressed: Set<RemoteKey> = []
    var onSystemDialogKey: ((RemoteKey, UInt64) -> Void)?
    private var codexUpdateDialogActive = false
    private var updateDialogPressed: Set<RemoteKey> = []
    var onCodexUpdateKey: ((RemoteKey) -> Void)?
    private var capturesCodexUpdateKeys: Bool {
        codexUpdateDialogActive && activeBundleID == "com.openai.codex" && overlayHandler == nil
    }

    func setCodexUpdateDialogActive(_ active: Bool) {
        dispatch { [weak self] in
            guard let self, self.codexUpdateDialogActive != active else { return }
            self.codexUpdateDialogActive = active
            self._resetInputState(active ? "更新弹窗打开" : "更新弹窗关闭")
        }
    }

    func setSystemDialogCapture(_ capture: SystemDialogCapture?) {
        dispatch { [weak self] in
            guard let self, self.systemDialogCapture != capture else { return }
            self.systemDialogCapture = capture
            // A late AX refresh must not reset a panel's held key or confirmation.
            guard self.overlayHandler == nil else { return }
            self._resetInputState(capture == nil ? "系统弹窗关闭" : "系统弹窗出现")
        }
    }

    private var immediateOverlayDirections = false
    private var prioritizeOverlayNavigationTaps = false
    /// Main-thread app-specific tap hook. False preserves the normal tap action
    /// when the foreground Douyin action is unavailable.
    var onDouyinShortTap: ((RemoteKey) -> Bool)?
    /// Main-thread foreground Douyin direction/OK hook. Returning false emits
    /// the native arrow/Return. Modal capture, mouse and global holds still win.
    var onDouyinNavigationTap: ((RemoteKey) -> Bool)? {
        didSet { dispatch { [weak self] in self?.publishTapRoute() } }
    }
    private var douyinNavigationPressed: Set<RemoteKey> = []
    private var douyinNavigationSuppressed: Set<RemoteKey> = []
    private lazy var douyinNavigationGestures: IndependentGestures = {
        let gestures = IndependentGestures(schedule: scheduleAfter)
        gestures.onGesture = { [weak self] key, _ in self?.fireDouyinNavigationTap(key) }
        return gestures
    }()
    private var douyinNavigationActive: Bool {
        activeBundleID == "com.bytedance.douyin.desktop" && onDouyinNavigationTap != nil
    }
    private func isDouyinNavigationKey(_ key: RemoteKey) -> Bool {
        isDirection(key) || key == .ok
    }

    private func usesDouyinHorizontalTap(_ key: RemoteKey) -> Bool {
        (key == .left || key == .right) && douyinNavigationActive && effectiveLayer == 0
            && overlayDeclared(key)?.overrideBase != true && !TransientSystemUI.isMissionControlActive()
    }
    private var douyinTapContexts: [RemoteKey: (generation: UInt64, mouseActive: Bool)] = [:]
    private var applicationNavigationEnabled = false
    /// Snapshot the real editor on physical down; release must never pick a new one.
    var prepareCodexBackspace: () -> CodexBackspace.Press? = { nil }
    private var codexBackPress: CodexBackspace.Press?
    private var codexEditingBackPress = false
    /// A saved profile opts into context navigation through its explicit actions.
    /// Existing Codex/custom profiles retain their configured behavior.
    private var codexContextActive: Bool {
        ChatDesktop.supports(activeBundleID) && effectiveLayer == 0
            && Presets.codexContextActions.contains { key, action in overlayDeclared(key)?.tap == action }
    }
    private var chatBackActive: Bool {
        activeBundleID == ChatDesktop.codex.rawValue ||
            (activeBundleID == ChatDesktop.t3.rawValue && baseBackOverride?.tap == .system("codex_context_back"))
    }
    private var applicationNavigationActive: Bool { applicationNavigationEnabled && !codexContextActive }
    private func codexContextKey(_ key: RemoteKey) -> Bool {
        guard codexContextActive,
              overlayDeclared(key)?.tap == Presets.codexContextActions[key] else { return false }
        if key == .ok { return overlayDeclared(key)?.hold == .system("codex_context_submit") }
        if key == .voice { return overlayDeclared(key)?.hold == .system("codex_context_voice_start") }
        return isDirection(key)
    }
    private var codexVoiceContextAvailable: Bool {
        codexContextKey(.voice) && overlayHandler == nil && !MouseMode.shared.isActive
            && !TransientSystemUI.isMissionControlActive()
    }
    private lazy var codexContextGestures: CodexContextGestures = {
        let gestures = CodexContextGestures(schedule: scheduleAfter)
        gestures.onDirection = { [weak self] key in
            guard let self, self.codexContextActive, self.overlayHandler == nil,
                  !MouseMode.shared.isActive, !TransientSystemUI.isMissionControlActive() else { return }
            self.runIndependentLocal(self.overlayDeclared(key)?.tap)
        }
        gestures.onConfirm = { [weak self] hold in
            guard let self, self.codexContextActive, self.overlayHandler == nil,
                  !MouseMode.shared.isActive, !TransientSystemUI.isMissionControlActive() else { return }
            let binding = self.overlayDeclared(.ok)
            self.runIndependentLocal(hold ? binding?.hold : binding?.tap)
        }
        gestures.onVoiceTap = { [weak self] in
            guard let self, self.codexVoiceContextAvailable else { return }
            self.runIndependentLocal(.system("codex_context_focus"))
        }
        gestures.onVoiceStart = { [weak self] in
            guard let self, self.codexVoiceContextAvailable else { return false }
            self.runIndependentLocal(.system("codex_context_voice_start"))
            return true
        }
        gestures.onVoiceEnd = { [weak self] in
            self?.runIndependentLocal(.system("codex_context_voice_end"))
        }
        // Revocation discards recognition rather than committing a late result.
        gestures.onVoiceCancel = { [weak self] in
            self?.runIndependentLocal(.system("codex_context_voice_cancel"))
        }
        return gestures
    }()
    /// Eligibility is reserved on the main thread at physical down. A generic
    /// Douyin foreground profile alone never takes ownership of voice presses.
    private var douyinVoiceContextAvailable: Bool {
        activeBundleID == "com.bytedance.douyin.desktop" && effectiveLayer == 0
            && overlayHandler == nil && !reservedMouseIsActive()
            && !TransientSystemUI.isMissionControlActive()
    }
    private lazy var douyinVoiceGestures: CodexContextGestures = {
        let gestures = CodexContextGestures(schedule: scheduleAfter)
        gestures.onVoiceTap = { [weak self] in
            guard let self, self.douyinVoiceContextAvailable else { return }
            self.runIndependentLocal(.system("douyin_live_voice_focus"))
        }
        gestures.onVoiceStart = { [weak self] in
            guard let self, self.douyinVoiceContextAvailable else { return false }
            self.runIndependentLocal(.system("douyin_live_voice_start"))
            return true
        }
        gestures.onVoiceEnd = { [weak self] in
            self?.runIndependentLocal(.system("douyin_live_voice_end"))
        }
        gestures.onVoiceCancel = { [weak self] in
            self?.runIndependentLocal(.system("douyin_live_voice_cancel"))
        }
        return gestures
    }()
    var onApplicationNavigation: ((RemoteKey, Bool) -> Void)?
    var onApplicationNavigationReservedDirection: ((RemoteKey, ApplicationNavigationReservedPhase) -> Void)?
    private lazy var applicationNavigationGestures: ApplicationNavigationGestures = {
        let gestures = ApplicationNavigationGestures(schedule: scheduleAfter)
        gestures.onNavigate = { [weak self] key, down in self?.forwardApplicationNavigation(key, down) }
        gestures.onReservedDirection = { [weak self] key, phase in
            guard let self, let handler = self.onApplicationNavigationReservedDirection else { return }
            self.mainDispatch { handler(key, phase) }
        }
        gestures.onHold = { [weak self] key in
            guard let self, let action = self.reservedDirectionAction(key) else { return }
            self.runIndependentGlobal(action)
        }
        return gestures
    }()

    // MARK: - 全局逃生键（P2：模式迷路兜底）

    /// 长按菜单键 1.5s = 逃生：清所有层、退出 App 控制模式、关闭所有浮层，回基础层。
    /// 硬编码、独立于配置——迷路的用户不需要记得自己配过什么。
    private static let escapeHoldMs = 1500
    /// 逃生定时器令牌：菜单键任何按下/松开都自增，作废在途回调（同 KeyState.seq 机制）。
    private var escapeSeq = 0
    /// UI 侧接线钩子（主线程回调）：逃生触发时关闭所有浮层/HUD（OverlayCenter 全收）。
    /// 引擎自身已清捕获态与层，未接线（CLI 模式）也能自愈；接线期设置，之后只读。
    var onEscapeHatch: (() -> Void)?
    /// 保留全局动作在主线程执行，GUI 先收起当前临时面板再切换目标。
    var onGlobalAction: ((Action) -> Void)?

    private var independent: Bool { config.globalShortcuts != nil }
    private var contextGeneration = 0
    private var gestureContexts: [RemoteKey: (Int, Bool)] = [:]
    private var repeatTokens: [RemoteKey: Int] = [:]
    private var independentHeld: Set<RemoteKey> = []
    private var scrollRepeatingKeys: Set<RemoteKey> = []
    private lazy var independentGestures: IndependentGestures = {
        let interpreter = IndependentGestures(schedule: scheduleAfter)
        interpreter.onGesture = { [weak self] key, gesture in self?.independentGesture(key, gesture) }
        return interpreter
    }()
    private lazy var reservedDirectionGestures = ReservedDirectionGestures(schedule: scheduleAfter)

    // MARK: - 暂停遥控（suspend）

    /// 暂停位（跨线程只读查询用锁；变更在引擎执行上下文内完成）。
    private let suspendedLock = OSAllocatedUnfairLock(initialState: false)
    /// 只读：遥控是否处于暂停态（UI toggle 显示用，任意线程可读）。
    var isSuspended: Bool { suspendedLock.withLock { $0 } }
    /// 暂停态变化钩子（引擎执行上下文回调；AppServices 接线：
    /// true → TapEngine 卸载 hidutil 映射（遥控键回系统原生）+ 健康检查豁免重装，
    /// false → 重装映射。接线期设置，之后只读。
    var onSuspendChanged: ((Bool) -> Void)?
    private let inputGenerationLock = OSAllocatedUnfairLock(initialState: UInt64(0))
    var inputGeneration: UInt64 { inputGenerationLock.withLock { $0 } }
    var onInputReset: (() -> Void)?

    private func invalidateInputSession() {
        inputGenerationLock.withLock { $0 &+= 1 }
        if codexBackPress != nil, var state = states[.back], state.phase != .idle {
            state.seq &+= 1
            state.phase = .consumed
            states[.back] = state
        }
        codexBackPress = nil
        codexEditingBackPress = false
        if let handler = onInputReset { mainDispatch { handler() } }
    }

    /// 暂停/恢复遥控。暂停期间所有按键事件（含 IOHID 通道的返回键）在引擎入口丢弃，
    /// 并复位输入运行态（清层/在途定时器，防卡键卡层）；重复设置同值为幂等无副作用。
    func setSuspended(_ suspended: Bool) {
        dispatch { [weak self] in
            guard let self else { return }
            let changed = self.suspendedLock.withLock { current -> Bool in
                guard current != suspended else { return false }
                current = suspended
                return true
            }
            guard changed else { return }
            // 暂停即回到干净基态：锁定层一并清除（_resetInputState 只清瞬时层），
            // 恢复后从基础层开始，不残留看不见的模式态；鼠标模式一并退出。
            if suspended {
                self.lockedLayer = 0
                self.invalidateLockedLayerIdleTimer()
                MouseMode.shared.deactivate()
            }
            self._resetInputState(suspended ? "遥控暂停" : "遥控恢复", preserveReservedPresses: false)
            self.onSuspendChanged?(suspended)
        }
    }

    // MARK: - 分流快照（tap 回调线程读，引擎 queue 写）

    /// okDown 竞争窗口（已消除）：ok 按下与方向键几乎同时到达时，本快照的 okDown
    /// 可能尚未更新（tap 回调 → 引擎 queue 异步投递的毫秒级延迟）。TapEngine 已在
    /// tap 回调里同步锁存 OK 物理态并在方向分流判定时覆盖快照的 okDown（OK 也是
    /// 中转键，tap 回调能同步看到它），手势漏判窗口不复存在；快照 okDown 仅作兜底。
    /// 层/纯原生的分流判定仍读本快照（毫秒级陈旧可接受）。不在 tap 回调里
    /// 同步 dispatch 到引擎 queue（有死锁/输入延迟风险）。
    private let tapRouteLock = OSAllocatedUnfairLock(initialState: TapRoute())

    /// 供 TapEngine 在回调线程同步读取的分流快照。
    var tapRoute: TapRoute { tapRouteLock.withLock { $0 } }

    /// 在引擎 queue 内重算并整体替换快照。调用时机：init、setConfig、setActiveProfile、
    /// 生效层变化、ok 物理按下/松开。
    private func publishTapRoute() {
        // 基础状态是“文字输入态”：Profile 不能接管四方向的短按语义。
        // 只有第二功能/导航模式（layer != 0），或用户明确按住 OK 组成手势时，
        // 方向键才进入映射引擎。保留全局长按的左右也必须进引擎决断；
        // 其余方向继续直接改写，保留系统原生 autorepeat 与零延迟。
        let directions: Set<RemoteKey> = [.up, .down, .left, .right]
        let native = Set(directions.filter { key in
            !capturesCodexUpdateKeys && !(douyinNavigationActive && isDouyinNavigationKey(key))
                && (systemDialogCapture == nil || !SystemDialogCapture.keys.contains(key))
                && !applicationNavigationActive && reservedDirectionAction(key) == nil && customDirectionDouble(key) == nil
                && (!independent || overlayDeclared(key)?.overrideBase != true)
                && !codexContextKey(key)
        })
        let route = TapRoute(effectiveLayer: effectiveLayer,
                             okDown: okPhysicallyDown,
                             nativeDirections: native,
                             uiCapture: overlayHandler != nil)
        tapRouteLock.withLock { $0 = route }
    }

    private static let nativeArrowName: [RemoteKey: String] = [
        .up: "up_arrow", .down: "down_arrow", .left: "left_arrow", .right: "right_arrow",
    ]

    // MARK: - 定时/调度注入（便于 selfCheck 用虚拟时钟做确定性测试）

    /// 把工作投递到执行上下文（生产=串行 queue.async；测试=同步就地执行）。
    private let dispatch: (@escaping () -> Void) -> Void
    /// 延迟 ms 毫秒后在执行上下文回调（生产=queue.asyncAfter；测试=虚拟时钟登记）。
    private let scheduleAfter: (Int, @escaping () -> Void) -> Void
    /// 浮层回调投递到主线程（生产=DispatchQueue.main.async；测试=同步就地执行）。
    private let mainDispatch: (@escaping () -> Void) -> Void
    /// 左右保留手势的鼠标出口；纯逻辑自测注入假实现，不激活或发送真实鼠标输入。
    private let reservedMouseIsActive: () -> Bool
    private let reservedMouseHandle: (RemoteKey, Bool) -> Void
    private let reservedMouseDeactivate: () -> Void

    // MARK: - 初始化

    /// 契约要求的入口初始化：内部自建串行 queue，定时器同落该 queue。
    convenience init(config: MappingConfig, runner: ActionRunning, delegate: MappingEngineDelegate?) {
        let queue = DispatchQueue(label: "com.miremote.mapping", qos: .userInitiated)
        self.init(config: config,
                  runner: runner,
                  delegate: delegate,
                  dispatch: { work in queue.async(execute: work) },
                  scheduleAfter: { ms, work in
                      queue.asyncAfter(deadline: .now() + .milliseconds(max(0, ms)), execute: work)
                  },
                  mainDispatch: { work in DispatchQueue.main.async(execute: work) })
    }

    /// 指定初始化：注入调度闭包，供 selfCheck 用同步/虚拟时钟驱动。
    private init(config: MappingConfig,
                 runner: ActionRunning,
                 delegate: MappingEngineDelegate?,
                 dispatch: @escaping (@escaping () -> Void) -> Void,
                 scheduleAfter: @escaping (Int, @escaping () -> Void) -> Void,
                 mainDispatch: @escaping (@escaping () -> Void) -> Void = { $0() },
                 reservedMouseIsActive: @escaping () -> Bool = { MouseMode.shared.isActive },
                 reservedMouseHandle: @escaping (RemoteKey, Bool) -> Void = { key, down in
                     _ = MouseMode.shared.handle(key: key, isDown: down)
                 },
                 reservedMouseDeactivate: @escaping () -> Void = { MouseMode.shared.deactivate() }) {
        self.config = config
        self.runner = runner
        self.delegate = delegate
        self.dispatch = dispatch
        self.scheduleAfter = scheduleAfter
        self.mainDispatch = mainDispatch
        self.reservedMouseIsActive = reservedMouseIsActive
        self.reservedMouseHandle = reservedMouseHandle
        self.reservedMouseDeactivate = reservedMouseDeactivate
        self.globalProfile = config.profiles["global"] ?? [:]
        if let preparer = runner as? CodexBackspacePreparing {
            prepareCodexBackspace = { [weak preparer] in preparer?.prepareCodexBackspace() }
        } else {
            prepareCodexBackspace = { [weak runner] in
                .init(editorFocused: false, perform: { runner?.run(.system("codex_context_back")) })
            }
        }
        publishTapRoute()
    }

    // MARK: - 对外 API（均切到执行上下文）

    /// 热加载配置。重算 global 与当前 overlay，进行中的按压状态不清（阈值下次按压生效）。
    func setConfig(_ config: MappingConfig) {
        dispatch { [weak self] in self?._setConfig(config) }
    }

    /// 前台 app 变化时调用。解析该 bundle 的 overlay，找不到则纯用 global。
    func setActiveProfile(_ bundleID: String?) {
        dispatch { [weak self] in self?._setActiveProfile(bundleID) }
    }

    /// 喂入原始按键事件。核心入口。
    func handle(_ event: ButtonEvent, douyinLiveVoiceEligible: Bool = false) {
        dispatch { [weak self] in
            self?._handle(event, douyinLiveVoiceEligible: douyinLiveVoiceEligible)
        }
    }

    /// 复位全部输入运行态：作废在途定时器、清按键相位/瞬时层/OK 物理态，重发布快照。
    /// 设备移除、系统睡眠、tap 失效恢复等可能丢 keyUp 的场景调用，防止卡键/卡层。
    func resetInputState(reason: String) {
        dispatch { [weak self] in
            MouseMode.shared.deactivate()
            self?._resetInputState(reason, preserveReservedPresses: false)
        }
    }

    /// M5 v2 浮层键捕获：handler 非 nil 时所有遥控键改喂浮层（主线程回调），
    /// 置 nil 恢复正常动作分发。切换时复位输入运行态（清在途定时器/相位，防卡键）。
    func setOverlayCapture(_ handler: ((ButtonEvent) -> Void)?, immediateDirections: Bool = false,
                           prioritizeNavigationTaps: Bool = false) {
        dispatch { [weak self] in
            guard let self else { return }
            self.overlayHandler = handler
            self.immediateOverlayDirections = handler != nil && immediateDirections
            self.prioritizeOverlayNavigationTaps = handler != nil && prioritizeNavigationTaps
            self._resetInputState(handler != nil ? "浮层打开" : "浮层关闭")
        }
    }

    func setApplicationNavigationEnabled(_ enabled: Bool) {
        dispatch { [weak self] in
            guard let self, self.applicationNavigationEnabled != enabled else { return }
            self.applicationNavigationGestures.reset()
            self.applicationNavigationEnabled = enabled
            self.publishTapRoute()
        }
    }

    private func forwardApplicationNavigation(_ key: RemoteKey, _ down: Bool) {
        guard let handler = onApplicationNavigation else { return }
        mainDispatch { handler(key, down) }
    }

    // MARK: - 对外 API 实现（均在执行上下文内）

    private func _setConfig(_ config: MappingConfig) {
        invalidateInputSession()
        revokeLegacyVoicePress()
        applicationNavigationGestures.reset()
        codexContextGestures.reset()
        douyinVoiceGestures.reset()
        reservedDirectionGestures.reset()
        CodexNavigation.cancelScrolling()
        independentGestures.reset()
        resetDouyinNavigation()
        douyinTapContexts.removeAll()
        gestureContexts.removeAll()
        independentHeld.removeAll()
        scrollRepeatingKeys.removeAll()
        contextGeneration &+= 1
        self.config = config
        if config.globalShortcuts != nil {
            lockedLayer = 0
            momentaryLayer = nil
            momentaryOwner = nil
            invalidateLockedLayerIdleTimer()
            recomputeLayer()
        }
        self.globalProfile = config.profiles["global"] ?? [:]
        // overlay 随新配置重解析（同一 bundle 的绑定可能已改）。
        if let b = activeBundleID, let p = config.profiles[b] {
            activeOverlay = p
        } else {
            activeOverlay = nil
        }
        publishTapRoute()
        log("CONFIG reloaded holdMs=\(config.settings.holdMs) doubleMs=\(config.settings.doubleMs)")
    }

    private func _setActiveProfile(_ bundleID: String?) {
        invalidateInputSession()
        resetDouyinNavigation()
        revokeLegacyVoicePress()
        applicationNavigationGestures.reset()
        codexContextGestures.reset()
        douyinVoiceGestures.reset()
        reservedDirectionGestures.reset()
        CodexNavigation.cancelScrolling()
        contextGeneration &+= 1
        activeBundleID = bundleID
        if let b = bundleID, let p = config.profiles[b] {
            activeOverlay = p
            log("PROFILE overlay=\(b)")
        } else {
            activeOverlay = nil
            log("PROFILE global (bundle=\(bundleID ?? "nil"))")
        }
        publishTapRoute()
    }

    private func _resetInputState(_ reason: String, preserveReservedPresses: Bool = true) {
        if !preserveReservedPresses {
            updateDialogPressed.removeAll()
            systemDialogPressed.removeAll()
        }
        invalidateInputSession()
        applicationNavigationGestures.reset(preservePressed: preserveReservedPresses)
        codexContextGestures.reset(preservePressed: preserveReservedPresses)
        douyinVoiceGestures.reset(preservePressed: preserveReservedPresses)
        reservedDirectionGestures.reset(preservePressed: preserveReservedPresses)
        CodexNavigation.cancelScrolling()
        independentGestures.reset()
        resetDouyinNavigation(preservePressed: preserveReservedPresses)
        douyinTapContexts.removeAll()
        gestureContexts.removeAll()
        contextGeneration &+= 1
        for key in repeatTokens.keys { repeatTokens[key, default: 0] &+= 1 }
        independentHeld.removeAll()
        scrollRepeatingKeys.removeAll()
        // 保留 states 条目、只 bump seq：直接清空会让新按压的 seq 从 0 重计，
        // 可能与在途旧定时器的令牌撞值而误触发。
        for (key, var st) in states {
            st.seq &+= 1
            st.phase = .idle
            st.holdFired = false
            st.suppressTap = false
            states[key] = st
        }
        okPhysicallyDown = false
        momentaryLayer = nil
        momentaryOwner = nil
        recomputeLayer()      // 若在瞬时层则通知回落（内部含快照发布）
        publishTapRoute()     // 层未变化时 recomputeLayer 不发布，这里兜底刷新 okDown
        log("RESET input state (\(reason))")
    }

    /// A press begun under an older/custom profile must not borrow the new
    /// profile's hold action or replay its release into the physical voice path.
    private func revokeLegacyVoicePress() {
        var state = states[.voice] ?? KeyState()
        guard state.phase != .idle || independentGestures.isTracking(.voice) else { return }
        independentGestures.cancel(.voice)
        state.seq &+= 1
        state.phase = .consumed
        states[.voice] = state
    }

    private func _handle(_ event: ButtonEvent, douyinLiveVoiceEligible: Bool) {
        // 暂停态：遥控完全惰性——不进状态机、不追踪逃生、不喂浮层。
        if suspendedLock.withLock({ $0 }) { return }
        if event.key == .voice || event.key == .back, states[event.key]?.phase == .consumed {
            if !event.isDown { handleUp(event.key) }
            return
        }
        // A hold/context change consumes that physical press through release,
        // even if its global action focuses another app or opens a new panel.
        if !codexVoiceContextAvailable { codexContextGestures.cancelVoice() }
        if !douyinVoiceContextAvailable { douyinVoiceGestures.cancelVoice() }
        if douyinNavigationSuppressed.contains(event.key) {
            if !event.isDown { douyinNavigationSuppressed.remove(event.key) }
            return
        }
        if applicationNavigationGestures.consumeSuppressed(event)
            || reservedDirectionGestures.consumeSuppressed(event)
            || codexContextGestures.consumeSuppressed(event)
            || douyinVoiceGestures.consumeSuppressed(event) { return }
        // A button can dismiss its dialog on down. Consume repeats and the matching
        // up even after the window disappears, so the chat never receives that press.
        if updateDialogPressed.contains(event.key) {
            if !event.isDown { updateDialogPressed.remove(event.key) }
            return
        }
        if systemDialogPressed.contains(event.key) {
            if !event.isDown { systemDialogPressed.remove(event.key) }
            return
        }
        if overlayHandler == nil, let capture = systemDialogCapture, SystemDialogCapture.keys.contains(event.key),
           capture.systemOwned || !capturesCodexUpdateKeys {
            if event.isDown {
                systemDialogPressed.insert(event.key)
                let generation = inputGeneration
                mainDispatch { [weak self] in
                    guard let self, self.inputGeneration == generation, !self.isSuspended else { return }
                    self.onSystemDialogKey?(event.key, capture.id)
                }
            }
            return
        }
        if capturesCodexUpdateKeys, event.key == .ok || isDirection(event.key) {
            if event.isDown {
                updateDialogPressed.insert(event.key)
                let generation = inputGeneration
                mainDispatch { [weak self] in
                    guard let self, self.inputGeneration == generation else { return }
                    self.onCodexUpdateKey?(event.key)
                }
            }
            return
        }
        if event.key == .voice,
           douyinVoiceGestures.isTracking(.voice)
            || (event.isDown && douyinLiveVoiceEligible && douyinVoiceContextAvailable
                && (states[.voice]?.phase ?? .idle) == .idle
                && !independentGestures.isTracking(.voice)) {
            douyinVoiceGestures.handle(event, holdMs: overlayDeclared(.voice)?.holdMs ?? config.settings.holdMs)
            return
        }
        if event.isDown, [.home, .menu, .back].contains(event.key) {
            let tracking = independent ? independentGestures.isTracking(event.key)
                : (states[event.key]?.phase ?? .idle) != .idle
            if !tracking {
                douyinTapContexts.removeValue(forKey: event.key)
                if onDouyinShortTap != nil, activeBundleID == "com.bytedance.douyin.desktop",
                   overlayHandler == nil,
                   (event.key != .back || !reservedMouseIsActive()),
                   !TransientSystemUI.isMissionControlActive() {
                    douyinTapContexts[event.key] = (inputGeneration, reservedMouseIsActive())
                }
            }
        }
        if handleDouyinNavigation(event) { return }
        if independent {
            handleIndependent(event)
            return
        }
        // 锁定控制模式中的每次遥控操作都延后空闲退出。
        if lockedLayer != 0 { restartLockedLayerIdleTimer() }
        // 全局逃生键跟踪必须在浮层捕获分支【之前】：浮层打开时事件不进状态机，
        // 但长按菜单 1.5s 的逃生兜底在任何状态（含捕获态）都要生效。
        if event.key == .menu {
            escapeSeq &+= 1
            if event.isDown {
                let token = escapeSeq
                scheduleAfter(Self.escapeHoldMs) { [weak self] in self?.onEscapeTimer(token) }
            }
        }
        // 浮层捕获态：事件不进状态机，直接转交浮层（主线程）。
        if let overlayHandler {
            mainDispatch { overlayHandler(event) }
            return
        }
        // 鼠标模式：方向/OK/菜单/返回由 MouseMode 消费（方向=移动、OK=左键、菜单=右键、
        // 返回=退出模式），消费后不再走普通映射；其余键（电源/音量/语音）照常。
        let douyinMouseTap = activeBundleID == "com.bytedance.douyin.desktop"
            && onDouyinShortTap != nil && (event.key == .home || event.key == .menu)
        if !douyinMouseTap, MouseMode.shared.handle(key: event.key, isDown: event.isDown) { return }
        // Home 打开的调度中心模式：左右直接切 Space，并续期 20 秒状态窗口。
        // 同一次按压的 keyUp 也在此吞掉，避免给普通按键状态机留下孤儿事件。
        if TransientSystemUI.isMissionControlActive(), isDirection(event.key) {
            if event.isDown {
                switch event.key {
                case .left:  runner.run(.system("space_left"))
                case .right: runner.run(.system("space_right"))
                case .up:    runner.run(.keyStroke(key: "up_arrow", mods: []))
                case .down:  runner.run(.keyStroke(key: "down_arrow", mods: []))
                default: break
                }
                TransientSystemUI.markMissionControlEntered()
                log("MISSION CONTROL \(event.key)")
            }
            return
        }
        if !TransientSystemUI.isMissionControlActive(), codexContextKey(event.key) {
            codexContextGestures.handle(event, holdMs: overlayDeclared(event.key)?.holdMs ?? config.settings.holdMs)
            return
        }
        if applicationNavigationActive, !TransientSystemUI.isMissionControlActive(), effectiveLayer == 0,
           isDirection(event.key) || event.key == .ok {
            applicationNavigationGestures.handle(event)
            return
        }
        if event.key == .ok, okPhysicallyDown != event.isDown {
            okPhysicallyDown = event.isDown
            publishTapRoute()
        }
        if event.isDown {
            handleDown(event.key)
        } else {
            handleUp(event.key)
        }
    }

    private func resetDouyinNavigation(preservePressed: Bool = true) {
        if preservePressed { douyinNavigationSuppressed.formUnion(douyinNavigationPressed) }
        else { douyinNavigationSuppressed.removeAll() }
        douyinNavigationPressed.removeAll()
        douyinNavigationGestures.reset()
        for key in [RemoteKey.up, .down, .left, .right, .ok] {
            douyinTapContexts.removeValue(forKey: key)
        }
    }

    private func handleDouyinNavigation(_ event: ButtonEvent) -> Bool {
        let key = event.key
        guard isDouyinNavigationKey(key) else { return false }
        let horizontal = key == .left || key == .right
        guard douyinNavigationActive, overlayHandler == nil, !reservedMouseIsActive(),
              !TransientSystemUI.isMissionControlActive(),
              !horizontal || (usesDouyinHorizontalTap(key) && reservedDirectionAction(key) == nil && customDirectionDouble(key) == nil) else {
            // A mode can change without an input reset (for example mouse mode).
            // The old physical press must not become a tap in the new mode.
            if douyinNavigationGestures.isTracking(key) {
                douyinNavigationGestures.cancel(key)
                douyinTapContexts.removeValue(forKey: key)
                douyinNavigationPressed.remove(key)
                if event.isDown { douyinNavigationSuppressed.insert(key) }
                return true
            }
            return false
        }
        if event.isDown {
            douyinNavigationPressed.insert(key)
            if !douyinNavigationGestures.isTracking(key) {
                douyinTapContexts[key] = (inputGeneration, reservedMouseIsActive())
            }
        } else { douyinNavigationPressed.remove(key) }
        douyinNavigationGestures.handle(event, policy: .init(
            doubleMs: 0, holdMs: 1, hasDouble: false, hasHold: false))
        return true
    }

    private func fireDouyinNavigationTap(_ key: RemoteKey) {
        let fallback: () -> Void = { [weak self] in
            let native = Self.nativeArrowName[key] ?? "return"
            self?.runner.run(.keyStroke(key: native, mods: []))
        }
        if !routeDouyinShortTap(key, fallback: fallback) { fallback() }
    }

    // MARK: 独立全局手势（保留槽 → 临时面板/鼠标 → App 单击/长按）

    /// Home, Menu and Back each act on release in Douyin, including rapid presses.
    private func usesImmediateDouyinTap(_ key: RemoteKey) -> Bool {
        guard key == .home || key == .menu || key == .back else { return false }
        if douyinTapContexts[key] != nil { return true }
        // Without an app-owned press, keep Back's existing mouse/modal gestures.
        if key == .back { return false }
        return prioritizeOverlayNavigationTaps && activeBundleID == "com.bytedance.douyin.desktop"
            && onDouyinShortTap != nil
    }

    private func handleIndependent(_ event: ButtonEvent) {
        let key = event.key
        if immediateOverlayDirections, isDirection(key), let overlayHandler {
            mainDispatch { overlayHandler(event) }
            return
        }
        if applicationNavigationActive, !TransientSystemUI.isMissionControlActive(),
           overlayHandler == nil, !MouseMode.shared.isActive,
           isDirection(key) || key == .ok {
            applicationNavigationGestures.handle(event, holdMs: reservedDirectionAction(key) == nil
                ? nil : reservedDirectionHoldMs(key))
            return
        }
        // 保留左右长按先决断，不能先发原生按键/滚动再切 Space。
        // 菜单/Dock 的 immediateDirections 捕获在此之前，继续即时选择和连发。
        if let action = reservedDirectionAction(key) {
            reservedDirectionGestures.handle(event, holdMs: reservedDirectionHoldMs(key)) {
                reservedDirectionRoute(key, hold: action)
            }
            return
        }
        // Keep an explicitly customized non-Space double outside app navigation.
        // The obsolete Space double is never a navigation gesture.
        if customDirectionDouble(key) != nil {
            if event.isDown, !independentGestures.isTracking(key) {
                gestureContexts[key] = (contextGeneration, reservedMouseIsActive())
                if overlayHandler == nil, !reservedMouseIsActive(), usesDouyinHorizontalTap(key) {
                    douyinTapContexts[key] = (inputGeneration, false)
                }
            }
            independentGestures.handle(event, policy: .init(
                doubleMs: max(0, config.settings.doubleMs), holdMs: 1, hasDouble: true, hasHold: false))
            return
        }
        if key == .volUp || key == .volDown {
            if event.isDown {
                guard independentHeld.insert(key).inserted else { return }
                repeatTokens[key, default: 0] &+= 1
                let token = repeatTokens[key]!
                runIndependentGlobal(config.globalShortcuts?[key.rawValue]?.tap
                    ?? .system(key == .volUp ? "volume_up" : "volume_down"))
                repeatIndependent(key, token: token, after: 350, global: true)
            } else {
                independentHeld.remove(key)
                repeatTokens[key, default: 0] &+= 1
            }
            return
        }
        if isDirection(key) {
            // 短按的一次滚动可以异步完成；只有按住产生的连续滚动在松手时取消。
            if !event.isDown, scrollRepeatingKeys.remove(key) != nil {
                CodexNavigation.cancelScrolling()
            }
            if let handler = overlayHandler { mainDispatch { handler(event) }; return }
            if MouseMode.shared.handle(key: key, isDown: event.isDown) { return }
            if !TransientSystemUI.isMissionControlActive(), codexContextKey(key) {
                codexContextGestures.handle(event, holdMs: config.settings.holdMs)
                return
            }
            if event.isDown {
                guard independentHeld.insert(key).inserted else { return }
                repeatTokens[key, default: 0] &+= 1
                runIndependentLocal(independentTapAction(key))
                if independentTapAction(key) == .system("codex_scroll_up")
                    || independentTapAction(key) == .system("codex_scroll_down") {
                    repeatIndependent(key, token: repeatTokens[key]!, after: 350, global: false)
                }
            } else {
                independentHeld.remove(key)
                repeatTokens[key, default: 0] &+= 1
            }
            return
        }
        // OK 在浮层/鼠标中保留真实按下与松开，支持列表即时确认及锁定拖拽。
        if key == .ok {
            if let handler = overlayHandler { mainDispatch { handler(event) }; return }
            if MouseMode.shared.handle(key: key, isDown: event.isDown) { return }
            // Explicit Codex submit owns OK hold/double locally. Panels and mouse
            // capture above still receive physical down/up before this decision.
            if !TransientSystemUI.isMissionControlActive(), codexContextKey(key) {
                codexContextGestures.handle(event, holdMs: overlayDeclared(event.key)?.holdMs ?? config.settings.holdMs)
                return
            }
        }
        if key == .voice, codexContextKey(.voice), overlayHandler == nil {
            codexContextGestures.handle(event, holdMs: overlayDeclared(.voice)?.holdMs ?? config.settings.holdMs)
            return
        }
        if event.isDown, !independentGestures.isTracking(key) {
            gestureContexts[key] = (contextGeneration, MouseMode.shared.isActive)
            if key == .back {
                captureCodexBackPress()
            }
        }
        let reserved = config.globalShortcuts?[key.rawValue]
        let localHold = overlayHandler == nil && (!MouseMode.shared.isActive || key == .voice)
            ? binding(for: key)?.hold : nil
        let mouseHold = MouseMode.shared.isActive && key == .tv
        independentGestures.handle(event, policy: .init(
            doubleMs: max(0, config.settings.doubleMs),
            holdMs: max(1, reserved?.holdMs ?? config.settings.holdMs),
            hasDouble: reserved?.double != nil && !usesImmediateDouyinTap(key) && !(key == .back && codexEditingBackPress),
            hasHold: reserved?.hold != nil || localHold != nil || mouseHold
                || (key == .back && chatBackActive)))
    }

    private func reservedDirectionAction(_ key: RemoteKey) -> Action? {
        guard key == .left || key == .right else { return nil }
        return config.globalShortcuts?[key.rawValue]?.hold
    }

    private func reservedDirectionHoldMs(_ key: RemoteKey) -> Int {
        max(1, config.globalShortcuts?[key.rawValue]?.holdMs ?? ReservedDirectionGestures.defaultHoldMs)
    }

    private func customDirectionDouble(_ key: RemoteKey) -> Action? {
        guard key == .left || key == .right, reservedDirectionAction(key) == nil,
              let action = config.globalShortcuts?[key.rawValue]?.double else { return nil }
        if action == .system("space_left") || action == .system("space_right") { return nil }
        if case .keyStroke(let arrow, let mods) = action,
           ["left_arrow", "right_arrow"].contains(arrow), mods.count == 1,
           ["left_ctrl", "right_ctrl"].contains(mods[0]) { return nil }
        return action
    }

    private func reservedDirectionRoute(_ key: RemoteKey, hold action: Action) -> ReservedDirectionGestures.Route {
        let generation = contextGeneration
        let mouseActive = reservedMouseIsActive()
        let handler = overlayHandler
        let localAction = independentTapAction(key)
        let douyinTap = usesDouyinHorizontalTap(key)
        let down = ButtonEvent(key: key, isDown: true, timeNs: 0)
        let up = ButtonEvent(key: key, isDown: false, timeNs: 0)
        let valid = { [weak self] in
            guard let self else { return false }
            return self.contextGeneration == generation && self.reservedMouseIsActive() == mouseActive
        }
        return .init(
            tap: { [weak self] in
                guard valid() else { return }
                if let handler {
                    self?.mainDispatch { handler(down); handler(up) }
                } else if mouseActive {
                    self?.reservedMouseHandle(key, true)
                    self?.reservedMouseHandle(key, false)
                } else if let self {
                    let fallback: () -> Void = { [weak self] in self?.runIndependentLocal(localAction) }
                    if douyinTap {
                        self.douyinTapContexts[key] = (self.inputGeneration, mouseActive)
                        if self.routeDouyinShortTap(key, fallback: fallback) { return }
                    }
                    fallback()
                }
            },
            hold: { [weak self] in if valid() { self?.runIndependentGlobal(action) } })
    }

    private func repeatIndependent(_ key: RemoteKey, token: Int, after delay: Int, global: Bool) {
        let generation = contextGeneration
        scheduleAfter(delay) { [weak self] in
            guard let self, self.repeatTokens[key] == token, !self.isSuspended,
                  self.contextGeneration == generation else { return }
            if global {
                self.runIndependentGlobal(self.config.globalShortcuts?[key.rawValue]?.tap
                    ?? .system(key == .volUp ? "volume_up" : "volume_down"))
            } else {
                guard self.overlayHandler == nil, !MouseMode.shared.isActive else { return }
                self.scrollRepeatingKeys.insert(key)
                self.runIndependentLocal(self.independentTapAction(key))
            }
            self.repeatIndependent(key, token: token, after: 110, global: global)
        }
    }

    private func independentGesture(_ key: RemoteKey, _ gesture: IndependentGestures.Gesture) {
        let context = gestureContexts.removeValue(forKey: key)
        let backPress = key == .back ? codexBackPress : nil
        let editingBack = key == .back && codexEditingBackPress
        if key == .back { codexEditingBackPress = false; codexBackPress = nil }
        // A Back hold cannot clear or quit an app that became active mid-press.
        if key == .back, gesture == .hold, context?.0 != contextGeneration { return }
        // Codex Return hold always owns this slot, including old saved profiles,
        // modal panels and mouse mode. A missing editor is a consumed hold.
        if key == .back, gesture == .hold, chatBackActive {
            guard context?.0 == contextGeneration, context?.1 == MouseMode.shared.isActive,
                  overlayHandler == nil, !MouseMode.shared.isActive,
                  !TransientSystemUI.isMissionControlActive() else { return }
            backPress?.clear()
            return
        }
        if gesture == .tap, editingBack {
            guard context?.0 == contextGeneration, context?.1 == MouseMode.shared.isActive,
                  overlayHandler == nil, !MouseMode.shared.isActive,
                  !TransientSystemUI.isMissionControlActive() else { return }
            // Each release owns one edit. Never let a global double combine two
            // deletes, and never reinterpret a late edit as Escape after focus loss.
            backPress?.perform()
            return
        }
        let reserved = config.globalShortcuts?[key.rawValue]
        let globalAction: Action?
        switch gesture {
        case .tap: globalAction = reserved?.tap
        case .double: globalAction = reserved?.double
        case .hold: globalAction = reserved?.hold
        }
        if gesture == .tap {
            // Modal menus own navigation taps, while reserved double/hold
            // gestures continue through the normal global priority below.
            if prioritizeOverlayNavigationTaps, let handler = overlayHandler,
               [.home, .menu, .back].contains(key),
               context?.0 == contextGeneration, context?.1 == MouseMode.shared.isActive {
                mainDispatch {
                    handler(ButtonEvent(key: key, isDown: true, timeNs: 0))
                    handler(ButtonEvent(key: key, isDown: false, timeNs: 0))
                }
                return
            }
            if routeDouyinShortTap(key, fallback: { [weak self] in
                if let globalAction { self?.runIndependentGlobal(globalAction) }
                else if self?.reservedMouseIsActive() == true {
                    self?.reservedMouseHandle(key, true)
                    self?.reservedMouseHandle(key, false)
                }
                else { self?.runIndependentLocal(self?.independentTapAction(key)) }
            }) { return }
        } else { douyinTapContexts.removeValue(forKey: key) }
        if let globalAction {
            runIndependentGlobal(globalAction)
            return
        }
        guard let context, context.0 == contextGeneration,
              context.1 == MouseMode.shared.isActive else { return }
        if gesture == .tap {
            if let handler = overlayHandler {
                mainDispatch {
                    handler(ButtonEvent(key: key, isDown: true, timeNs: 0))
                    handler(ButtonEvent(key: key, isDown: false, timeNs: 0))
                }
            } else if MouseMode.shared.isActive {
                let consumed = MouseMode.shared.handle(key: key, isDown: true)
                _ = MouseMode.shared.handle(key: key, isDown: false)
                if !consumed { runIndependentLocal(independentTapAction(key)) }
            } else if applicationNavigationActive, !TransientSystemUI.isMissionControlActive(), key == .back {
                forwardApplicationNavigation(key, true)
                forwardApplicationNavigation(key, false)
            } else {
                runIndependentLocal(independentTapAction(key), backPress: backPress)
            }
        } else if gesture == .hold {
            if MouseMode.shared.isActive, key == .tv {
                MouseMode.shared.toggleScrollMode()
            } else if overlayHandler == nil, !MouseMode.shared.isActive {
                runIndependentLocal(binding(for: key)?.hold)
            }
        }
    }

    /// A tap may wait for a double window and then for the main thread. Check
    /// its original input session at both boundaries, including fallback, so a
    /// foreground/capture change cannot send an old app action into a new app.
    private func routeDouyinShortTap(_ key: RemoteKey, fallback: @escaping () -> Void) -> Bool {
        guard let context = douyinTapContexts.removeValue(forKey: key) else { return false }
        let generation = context.generation
        guard generation == inputGeneration, activeBundleID == "com.bytedance.douyin.desktop",
              overlayHandler == nil, context.mouseActive == reservedMouseIsActive(),
              !TransientSystemUI.isMissionControlActive() else { return true }
        let handler = isDouyinNavigationKey(key) ? onDouyinNavigationTap : onDouyinShortTap
        guard let handler else { return false }
        mainDispatch { [weak self] in
            guard let self, self.inputGeneration == generation, !self.isSuspended,
                  context.mouseActive == self.reservedMouseIsActive(),
                  !TransientSystemUI.isMissionControlActive() else { return }
            if !handler(key) {
                self.dispatch { [weak self] in
                    guard let self, self.inputGeneration == generation, !self.isSuspended,
                          context.mouseActive == self.reservedMouseIsActive(),
                          !TransientSystemUI.isMissionControlActive() else { return }
                    fallback()
                }
            }
        }
        return true
    }

    private func independentTapAction(_ key: RemoteKey) -> Action? {
        if TransientSystemUI.isMissionControlActive() {
            if let arrow = Self.nativeArrowName[key] { return .keyStroke(key: arrow, mods: []) }
            if key == .ok {
                _ = TransientSystemUI.consumeMissionControlExit()
                return .keyStroke(key: "return", mods: [])
            }
            if key == .back || key == .home || key == .menu {
                _ = TransientSystemUI.consumeMissionControlExit()
                return .keyStroke(key: "escape", mods: [])
            }
        }
        if let arrow = Self.nativeArrowName[key], overlayDeclared(key)?.overrideBase != true {
            return .keyStroke(key: arrow, mods: [])
        }
        if key == .back { return baseBackOverride?.tap ?? .keyStroke(key: "delete", mods: []) }
        if key == .ok { return overlayDeclared(key)?.tap ?? .keyStroke(key: "return", mods: []) }
        return binding(for: key)?.tap
    }

    private func captureCodexBackPress() {
        codexBackPress = nil
        codexEditingBackPress = false
        guard chatBackActive, effectiveLayer == 0,
              overlayHandler == nil, !MouseMode.shared.isActive,
              !TransientSystemUI.isMissionControlActive() else { return }
        // A failed capture is a consumed press, never permission to retry later
        // against an editor that became focused after physical down.
        codexBackPress = prepareCodexBackspace() ?? .init(editorFocused: false, perform: {})
        codexEditingBackPress = baseBackOverride?.tap == .system("codex_context_back")
            && codexBackPress?.editorFocused == true
    }

    private func runIndependentLocal(_ action: Action?, backPress: CodexBackspace.Press? = nil) {
        guard let action else { return }
        if action == .system("codex_context_back"), let backPress {
            backPress.perform()
            return
        }
        switch action {
        case .layerMomentary, .layerToggle, .voice, .none: return
        default: runner.run(action)
        }
    }

    private func runIndependentGlobal(_ action: Action) {
        guard action != .none else { return }
        applicationNavigationGestures.reset()
        codexContextGestures.reset()
        douyinVoiceGestures.reset()
        switch action {
        case .keyStroke, .overlay, .openApp, .mouseMode, .system("remote_reset"), .system("app_mru_back"),
             .system("space_left"), .system("space_right"), .system("show_desktop"), .system("quit_app"):
            reservedDirectionGestures.reset()
            CodexNavigation.cancelScrolling()
        default: break
        }
        switch action {
        case .overlay, .openApp, .system("app_mru_back"):
            MouseMode.shared.deactivate()
        case .keyStroke, .system("space_left"), .system("space_right"), .system("show_desktop"), .system("quit_app"):
            reservedMouseDeactivate()
        default: break
        }
        if action == .system("remote_reset") {
            independentGestures.reset()
            gestureContexts.removeAll()
            fireEscapeHatch()
            return
        }
        if let hook = onGlobalAction {
            // 面板进入主线程前先吞掉后续按键，避免快速 OK 穿透到原应用。
            if case .overlay = action {
                overlayHandler = { _ in }
                contextGeneration &+= 1
                publishTapRoute()
            }
            mainDispatch { hook(action) }
        }
        else { runner.run(action) }
    }

    // MARK: - 按下

    private func handleDown(_ key: RemoteKey) {
        var st = states[key] ?? KeyState()
        if key == .back, st.phase != .down, st.phase != .waitingDouble {
            captureCodexBackPress()
        }

        // 1) 手势：OK 整个物理按住期间都有效。不能把判定窗口卡在 holdMs 内，
        //    否则用户自然地“按稳 OK 再按方向”时，手势会被长按抢走。
        if isDirection(key), let dir = gestureDirection(key) {
            let okState = states[.ok] ?? KeyState()
            if okState.phase == .down,
               let gestureAction = binding(for: .ok)?.gesture?[dir] {
                // 抑制 ok：作废其 hold 定时器 + 标记松开不产出 tap。
                var ok = okState
                ok.seq &+= 1
                ok.suppressTap = true
                states[.ok] = ok
                // 抑制方向键自身：进 consumed，松开时不产出。
                st.phase = .consumed
                st.seq &+= 1
                states[key] = st
                perform(gestureAction, key: .ok, isHold: false)
                log("GESTURE ok+\(dir)")
                return
            }
        }

        // 2) 双击窗口内的第二次按下 → 判定双击。
        if st.phase == .waitingDouble {
            douyinTapContexts.removeValue(forKey: key)
            st.seq &+= 1                 // 作废在途的 double→tap 定时器
            st.phase = .consumed         // 吞掉这次按压的松开
            states[key] = st
            perform(doubleAction(for: key), key: key, isHold: false)
            log("DOUBLE \(key)")
            return
        }

        // 3) 常规按下：进 down，起 hold 定时器。
        st.phase = .down
        st.holdFired = false
        st.suppressTap = false
        st.seq &+= 1
        let token = st.seq
        states[key] = st

        scheduleAfter(config.settings.holdMs) { [weak self] in
            self?.onHoldTimer(key, token)
        }
    }

    private func onEscapeTimer(_ token: Int) {
        guard escapeSeq == token else { return }   // 菜单键已松开/重按，逃生作废
        fireEscapeHatch()
    }

    /// 逃生动作本体：清捕获态 → 清锁定/瞬时层 → 消费掉菜单键本次按压（松开不再产出）
    /// → 强制通知 layerChanged(0)（层本就是 0 时 recomputeLayer 去重不发，这里补发，
    /// UI 依此关 HUD/角标）→ 主线程通知 UI 侧关闭所有浮层。
    private func fireEscapeHatch() {
        // Escape revokes pending Codex navigation/submit immediately, including
        // an OK press that began after the legacy menu hold was already running.
        invalidateInputSession()
        resetDouyinNavigation()
        contextGeneration &+= 1
        codexContextGestures.reset()
        douyinVoiceGestures.reset()
        overlayHandler = nil
        MouseMode.shared.deactivate()   // 迷路兜底：鼠标模式一并退出
        lockedLayer = 0
        invalidateLockedLayerIdleTimer()
        momentaryLayer = nil
        momentaryOwner = nil
        if var st = states[.menu] {
            st.seq &+= 1
            st.phase = .consumed
            st.holdFired = false
            st.suppressTap = false
            states[.menu] = st
        }
        let notified = lastNotifiedLayer
        recomputeLayer()
        if notified == 0 { delegate?.layerChanged(0) }
        publishTapRoute()   // recomputeLayer 层未变时不发布，这里兜底刷新 uiCapture
        log("ESCAPE 长按菜单 \(Self.escapeHoldMs)ms → 回全局层/关浮层")
        if let hook = onEscapeHatch { mainDispatch { hook() } }
    }

    private func onHoldTimer(_ key: RemoteKey, _ token: Int) {
        guard var st = states[key], st.seq == token, st.phase == .down, !st.holdFired else { return }
        douyinTapContexts.removeValue(forKey: key)
        st.holdFired = true
        states[key] = st
        if key == .back, chatBackActive, effectiveLayer == 0 {
            let press = codexBackPress
            codexBackPress = nil
            codexEditingBackPress = false
            guard overlayHandler == nil, !MouseMode.shared.isActive,
                  !TransientSystemUI.isMissionControlActive() else { return }
            press?.clear()
            return
        }
        // 基础文字输入态保护删除键：Profile 的 hold 不能篡改它。用户明确打开开关时，
        // 长按执行“全选 + 删除”；默认关闭时仍只发送普通 Delete。
        if key == .back, effectiveLayer == 0 {
            if let custom = baseBackOverride {
                let fallback = custom.tap == .system("codex_context_back")
                    ? Action.keyStroke(key: "escape", mods: []) : custom.tap
                perform(custom.hold ?? fallback, key: key, isHold: true)
            } else if config.settings.deleteAllOnHold == true {
                runner.run(.macro(steps: [
                    .action(.keyStroke(key: "a", mods: ["left_cmd"])),
                    .action(.keyStroke(key: "delete", mods: [])),
                ]))
            } else {
                // 返回键的原始 HID usage 无法经 hidutil 直通；默认长按至少保持普通 Delete，
                // 绝不执行 Profile 的自定义 hold。
                runner.run(.keyStroke(key: "delete", mods: []))
            }
        } else {
            perform(binding(for: key)?.hold, key: key, isHold: true)
        }
        log("HOLD \(key)")
    }

    // MARK: - 松开

    private func handleUp(_ key: RemoteKey) {
        guard var st = states[key] else { return }

        switch st.phase {
        case .idle:
            return

        case .waitingDouble:
            // 双击窗口里不应出现同键松开（应在按下时已消费）；忽略，保持等待。
            return

        case .consumed:
            // 双击第二次按压 / 被手势吞：松开只复位。
            st.seq &+= 1
            st.phase = .idle
            states[key] = st

        case .down:
            st.seq &+= 1   // 作废在途 hold 定时器

            if st.holdFired {
                // hold 已触发：松开时若持有瞬时层则回落。
                if momentaryOwner == key { clearMomentary() }
                st.phase = .idle
                states[key] = st
            } else if st.suppressTap {
                // 手势已吞掉本键（ok）的 tap。
                if momentaryOwner == key { clearMomentary() }
                st.phase = .idle
                states[key] = st
            } else {
                // 短按候选。配了 double 且 doubleMs>0 → 进等待窗口；否则零延迟发 tap。
                let hasDouble = doubleAction(for: key) != nil && !usesImmediateDouyinTap(key)
                if hasDouble, config.settings.doubleMs > 0 {
                    st.phase = .waitingDouble
                    let token = st.seq
                    states[key] = st
                    scheduleAfter(config.settings.doubleMs) { [weak self] in
                        self?.onDoubleTimer(key, token)
                    }
                } else {
                    st.phase = .idle
                    states[key] = st
                    fireTap(key)
                    log("TAP \(key)")
                }
            }
        }
    }

    private func onDoubleTimer(_ key: RemoteKey, _ token: Int) {
        guard var st = states[key], st.seq == token, st.phase == .waitingDouble else { return }
        st.phase = .idle
        states[key] = st
        fireTap(key)
        log("TAP(after double window) \(key)")
    }

    // MARK: - 动作分发

    /// 短按分发：层激活时优先 `layers["\(层)"]`，缺失退回 `tap`。
    private func fireTap(_ key: RemoteKey) {
        let mouseTap = douyinTapContexts[key]?.mouseActive == true
        if routeDouyinShortTap(key, fallback: { [weak self] in
            if mouseTap {
                self?.reservedMouseHandle(key, true)
                self?.reservedMouseHandle(key, false)
            } else { self?.fireTap(key) }
        }) { return }
        if applicationNavigationActive, !TransientSystemUI.isMissionControlActive(), effectiveLayer == 0, key == .back {
            forwardApplicationNavigation(key, true)
            forwardApplicationNavigation(key, false)
            return
        }
        // 从 MiRemote 打开 Mission Control 后，Home/菜单的首要语义是退出该系统态。
        // 发 Esc 比再次 open Mission Control.app 可靠，并且只消费一次。
        if effectiveLayer == 0, (key == .menu || key == .home || (applicationNavigationActive && key == .back)),
           TransientSystemUI.consumeMissionControlExit() {
            runner.run(.keyStroke(key: "escape", mods: []))
            log("\(key) 退出 Mission Control")
            return
        }
        if effectiveLayer == 0, key == .ok, TransientSystemUI.consumeMissionControlExit() {
            runner.run(.keyStroke(key: "return", mods: []))
            return
        }
        let b = binding(for: key)
        let layer = effectiveLayer
        let action: Action?
        if layer != 0, let layered = b?.layers?["\(layer)"] {
            action = layered
        } else if layer == 0, key == .ok {
            // 基础状态默认是系统确认/换行；仅 per-app profile 的显式覆盖可改写
            //（如飞书设了「Cmd+Enter 发送」）。global 改不动——见 overlayDeclared。
            action = overlayDeclared(.ok)?.tap ?? .keyStroke(key: "return", mods: [])
        } else if layer == 0, key == .back {
            // 旧预设默认仍是 Delete；只有当前 App 明确开启覆盖才认自定义返回动作。
            action = baseBackOverride?.tap ?? .keyStroke(key: "delete", mods: [])
        } else if layer == 0, let arrow = Self.nativeArrowName[key] {
            // 通常由 TapEngine 原生直通；OK 手势未命中等回退路径仍保持光标语义。
            action = .keyStroke(key: arrow, mods: [])
        } else {
            action = b?.tap
        }
        if key == .back, action == .system("codex_context_back"), let press = codexBackPress {
            codexBackPress = nil
            codexEditingBackPress = false
            press.perform()
        } else {
            perform(action, key: key, isHold: false)
        }
    }

    /// 统一动作执行：层动作由引擎内部消化，其余交给 runner。
    private func perform(_ action: Action?, key: RemoteKey, isHold: Bool) {
        guard let action else { return }
        switch action {
        case .layerMomentary(let n):
            if isHold {
                activateMomentary(n, owner: key)
            } else {
                // 瞬时层依赖“按住/松开”语义，短按位无从回落——忽略并记录。
                log("layer_momentary on tap ignored for \(key)")
            }
        case .layerToggle(let n):
            toggleLayer(n)
        default:
            runner.run(action)
        }
    }

    // MARK: - 层管理

    private func toggleLayer(_ n: Int) {
        lockedLayer = (lockedLayer == n) ? 0 : n
        if lockedLayer == 0 {
            invalidateLockedLayerIdleTimer()
        } else {
            restartLockedLayerIdleTimer()
        }
        recomputeLayer()
    }

    private func restartLockedLayerIdleTimer() {
        lockedLayerIdleSeq &+= 1
        let token = lockedLayerIdleSeq
        scheduleAfter(Self.lockedLayerIdleMs) { [weak self] in
            guard let self, self.lockedLayerIdleSeq == token, self.lockedLayer != 0 else { return }
            self.lockedLayer = 0
            self.lockedLayerIdleSeq &+= 1
            self.recomputeLayer()
            log("锁定控制模式空闲 \(Self.lockedLayerIdleMs / 1000)s → 自动回到基础层")
        }
    }

    private func invalidateLockedLayerIdleTimer() {
        lockedLayerIdleSeq &+= 1
    }

    private func activateMomentary(_ n: Int, owner: RemoteKey) {
        momentaryLayer = n
        momentaryOwner = owner
        recomputeLayer()
    }

    private func clearMomentary() {
        momentaryLayer = nil
        momentaryOwner = nil
        recomputeLayer()
    }

    private func recomputeLayer() {
        let eff = effectiveLayer
        guard eff != lastNotifiedLayer else { return }
        lastNotifiedLayer = eff
        codexContextGestures.reset()
        douyinVoiceGestures.reset()
        publishTapRoute()
        delegate?.layerChanged(eff)
        log("LAYER \(eff)")
    }

    // MARK: - 绑定解析与工具

    /// per-app overlay 对某键的【显式】声明（继承自 global 的值不算）。
    ///
    /// 基础文字输入态里 OK 的短按认这种覆盖：OK 的语义恒为「确认/发送」，
    /// per-app 换个发送键（如飞书的 ⌘+Enter）不改变这颗键的心智模型；而 global 改不动，
    /// 一次误设不会污染所有 App。此前连 per-app 的显式设置也整条忽略——GUI 允许设、
    /// config.json 存得下、引擎运行时丢弃，用户只看到「设了没用」。
    ///
    /// 方向键不放行；返回键仅在 App 显式声明 overrideBase=true 时放行，
    /// 而内置预设（Ghostty/浏览器/微信…）的 base 槽里躺着 back=Esc、左右=切标签一类
    /// 的历史绑定，一旦放行会让文字输入态突然删不了字、移不了光标。
    /// 这些 App 专属动作的正确归属是控制模式（layers["2"]）。
    private func overlayDeclared(_ key: RemoteKey) -> KeyBinding? {
        activeOverlay?[key.rawValue]
    }

    private var baseBackOverride: KeyBinding? {
        guard let binding = overlayDeclared(.back), binding.overrideBase == true else { return nil }
        return binding
    }

    /// per-app overlay 只覆盖声明的键，其余继承 global。
    private func binding(for key: RemoteKey) -> KeyBinding? {
        let name = key.rawValue
        guard let overlay = activeOverlay?[name] else { return globalProfile[name] }
        guard var merged = globalProfile[name] else { return overlay }
        if let value = overlay.tap { merged.tap = value }
        if let value = overlay.hold { merged.hold = value }
        if let value = overlay.double { merged.double = value }
        if let value = overlay.overrideBase { merged.overrideBase = value }
        if let values = overlay.gesture {
            var gestures = merged.gesture ?? [:]
            for (direction, action) in values { gestures[direction] = action }
            merged.gesture = gestures
        }
        if let values = overlay.layers {
            var layers = merged.layers ?? [:]
            for (mode, action) in values { layers[mode] = action }
            merged.layers = layers
        }
        return merged
    }

    /// 基础文字输入态不允许 Profile 通过 double 槽绕过方向/确认/删除保护。
    /// OK 的 layerToggle 仍是明确进入第二功能的入口，因此保留。
    /// 注意 OK 的 double 不随 tap 一起放开：给 OK 配双击会让「发送」这颗高频键
    /// 吃满 doubleMs 判定延迟，违反 DESIGN §3.1b「不靠双击做高频操作」。
    private func doubleAction(for key: RemoteKey) -> Action? {
        let action = binding(for: key)?.double
        guard effectiveLayer == 0 else { return action }
        switch key {
        case .up, .down, .left, .right, .back:
            return nil
        case .ok:
            if case .layerToggle = action { return action }
            return nil
        default:
            return action
        }
    }

    private func isDirection(_ k: RemoteKey) -> Bool {
        k == .up || k == .down || k == .left || k == .right
    }

    /// 方向键 → gesture 字典键名；非方向键返回 nil。
    private func gestureDirection(_ k: RemoteKey) -> String? {
        switch k {
        case .up:    return "up"
        case .down:  return "down"
        case .left:  return "left"
        case .right: return "right"
        default:     return nil
        }
    }

    private func log(_ msg: String) {
        delegate?.mappingLog("MAP \(msg)")
    }
}

// MARK: - 纯逻辑自测

extension MappingEngine {

    /// New context actions are opt-in, work with both configuration generations,
    /// and never let autorepeat or a stale press submit twice.
    static func codexContextSelfCheck() -> Bool {
        ChatDesktop.allCases.allSatisfy { contextSelfCheck(client: $0) }
    }

    private static func contextSelfCheck(client: ChatDesktop) -> Bool {
        let preset = client == .codex ? Presets.codexDesktop : Presets.t3Desktop
        var passed = true
        func expect(_ condition: Bool, _ message: String) {
            if !condition { passed = false; print("[MappingEngine.codexContextSelfCheck] FAIL: \(message)") }
        }
        for independentMode in [false, true] {
            let clock = ManualClock()
            let runner = RecordingRunner()
            var config = MappingConfig()
            config.settings.holdMs = 600
            config.settings.doubleMs = 250
            config.profiles["global"] = ["voice": KeyBinding(tap: .voice)]
            config.profiles[client.rawValue] = preset.bindings
            config.profiles[client.rawValue]?["ok"]?.holdMs = 750
            config.profiles[client.rawValue]?["voice"]?.holdMs = 450
            if independentMode {
                config.globalShortcuts = [
                    "left": KeyBinding(hold: .system("space_left"), holdMs: 650),
                    "right": KeyBinding(hold: .system("space_right"), holdMs: 650),
                    "ok": KeyBinding(tap: .system("mute"), hold: .system("quit_app"),
                                     double: .overlay("system_menu"), holdMs: 100),
                    "menu": KeyBinding(hold: .overlay("dock_picker"), double: .overlay("system_menu")),
                ]
            }
            let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) })
            var navigation: [RemoteKey] = []
            engine.onApplicationNavigation = { key, _ in navigation.append(key) }
            engine.setActiveProfile(client.rawValue)
            engine.setApplicationNavigationEnabled(true) // stale saved geometric mode cannot win
            func event(_ key: RemoteKey, _ down: Bool) {
                engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
            }
            func tap(_ key: RemoteKey) { event(key, true); clock.advance(10); event(key, false) }
            func take() -> [Action] { let result = runner.actions; runner.actions.removeAll(); return result }
            var dialogKeys: [RemoteKey] = []
            engine.onCodexUpdateKey = { dialogKeys.append($0) }
            if client == .codex {
                engine.setCodexUpdateDialogActive(true)
                for key in [RemoteKey.up, .down, .left, .right] {
                    event(key, true); clock.advance(800); event(key, true); event(key, false)
                }
                event(.ok, true)
                engine.setCodexUpdateDialogActive(false)
                event(.ok, true); clock.advance(1000); event(.ok, false)
                expect(dialogKeys == [.up, .down, .left, .right, .ok] && take().isEmpty,
                       "update dialog handles each press once, including OK release after dismissal")
            } else {
                engine.setCodexUpdateDialogActive(true)
                tap(.ok)
                engine.setCodexUpdateDialogActive(false)
                expect(dialogKeys.isEmpty && take() == [.system("codex_context_ok")], "T3 ignores the Codex updater")
                engine.prepareCodexBackspace = {
                    .init(editorFocused: true, perform: { runner.run(.system("test_delete")) },
                          clear: { runner.run(.system("test_clear")) })
                }
                tap(.back); tap(.back)
                event(.back, true); clock.advance(1500); event(.back, false)
                expect(take() == [.system("test_delete"), .system("test_delete"), .system("test_clear")],
                       "T3 Back retains per-press targets, clear does not quit")
                event(.ok, true); clock.advance(200); engine.setActiveProfile(ChatDesktop.codex.rawValue)
                clock.advance(1000); event(.ok, false)
                expect(take().isEmpty, "a pending T3 submit cannot cross to Codex")
                engine.setActiveProfile(client.rawValue)
            }
            expect(engine.tapRoute.nativeDirections.isEmpty, "context directions enter engine")
            for key in [RemoteKey.up, .down, .left, .right] { tap(key) }
            expect(take() == [.system("codex_context_up"), .system("codex_context_down"),
                              .system("codex_context_left"), .system("codex_context_right")]
                   && navigation.isEmpty, "all four directions bypass geometric navigation")
            event(.up, true); clock.advance(349); event(.up, true)
            expect(take() == [.system("codex_context_up")], "raw down cannot accelerate navigation")
            clock.advance(1)
            expect(take() == [.system("codex_context_up")], "held up repeats after 350ms")
            clock.advance(159); expect(take().isEmpty, "vertical repeat is time throttled")
            clock.advance(1); event(.up, false)
            expect(take() == [.system("codex_context_up")], "vertical interval is 160ms")
            clock.advance(1000); expect(take().isEmpty, "release stops navigation")
            tap(.ok); tap(.ok)
            expect(take() == [.system("codex_context_ok"), .system("codex_context_ok")],
                   "rapid OK taps are local confirmations without global double")
            event(.ok, true); clock.advance(749); event(.ok, true)
            expect(take().isEmpty, "local threshold beats global OK hold")
            clock.advance(1); event(.ok, true); clock.advance(2000); event(.ok, false)
            expect(take() == [.system("codex_context_submit")], "hold submits once, release has no tap")
            tap(.menu); clock.advance(300); tap(.voice)
            expect(take() == [.overlay(client.sessions), .system("codex_context_focus")],
                   "menu opens sessions and short voice focuses input")
            event(.voice, true); clock.advance(449); event(.voice, true)
            expect(take().isEmpty, "voice repeat cannot start before its local threshold")
            clock.advance(1)
            expect(take() == [.system("codex_context_voice_start")], "voice starts at threshold while held")
            event(.voice, true); clock.advance(2000)
            expect(take().isEmpty, "voice hold and raw repeat start only once")
            event(.voice, false); event(.voice, false)
            expect(take() == [.system("codex_context_voice_end")], "release ends once without focus tap")
            tap(.voice); tap(.voice); clock.advance(1000)
            expect(take() == [.system("codex_context_focus"), .system("codex_context_focus")],
                   "rapid voice taps focus independently and stale timers cannot record")
            event(.voice, true); clock.advance(100); engine.setActiveProfile("com.example.other")
            clock.advance(1000); event(.voice, true); event(.voice, false)
            expect(take().isEmpty, "focus loss before threshold consumes voice through release")
            engine.setActiveProfile(client.rawValue)
            event(.voice, true); clock.advance(450); _ = take()
            engine.setActiveProfile("com.example.other")
            expect(take() == [.system("codex_context_voice_cancel")], "focus loss immediately releases active voice")
            event(.voice, true); event(.voice, false); clock.advance(1000)
            expect(take().isEmpty, "focus loss cannot replay the held voice press")
            engine.setActiveProfile(client.rawValue)
            event(.voice, true); clock.advance(450); _ = take()
            engine.setOverlayCapture({ _ in })
            expect(take() == [.system("codex_context_voice_cancel")], "capture immediately releases active voice")
            engine.setOverlayCapture(nil); event(.voice, true); event(.voice, false)
            expect(take().isEmpty, "capture reset consumes held voice until release")
            event(.voice, true); clock.advance(450); _ = take()
            engine.setConfig(config)
            expect(take() == [.system("codex_context_voice_cancel")], "reload releases active voice")
            event(.voice, false)
            event(.voice, true); clock.advance(450); _ = take()
            engine.resetInputState(reason: "lost voice release")
            expect(take() == [.system("codex_context_voice_cancel")], "device input reset releases active voice")
            tap(.voice)
            expect(take() == [.system("codex_context_focus")], "fresh physical input works after device reset")
            event(.voice, true); clock.advance(450); _ = take()
            engine.toggleLayer(2)
            expect(take() == [.system("codex_context_voice_cancel")], "mode transition releases active voice")
            event(.voice, true); event(.voice, false); engine.toggleLayer(2)
            expect(take().isEmpty, "mode transition consumes voice through release")
            event(.voice, true); clock.advance(450); _ = take()
            engine.setSuspended(true)
            expect(take() == [.system("codex_context_voice_cancel")], "suspending releases active voice")
            event(.voice, false); engine.setSuspended(false)
            if independentMode {
                event(.left, true); clock.advance(650); event(.left, false)
                expect(take() == [.system("space_left")], "global Left hold remains reserved")
                event(.menu, true); clock.advance(600); event(.menu, false)
                expect(take() == [.overlay("dock_picker")], "global menu hold remains reserved")
            }
            var captured: [ButtonEvent] = []
            engine.setOverlayCapture({ captured.append($0) }, immediateDirections: true)
            tap(.left); tap(.down); event(.ok, true); clock.advance(900); event(.ok, false)
            expect(captured.map(\.key) == [.left, .left, .down, .down, .ok, .ok] && take().isEmpty,
                   "Dock/panel captures directions and physical OK before context")
            engine.setOverlayCapture(nil)
            event(.ok, true); clock.advance(100)
            engine.setOverlayCapture({ captured.append($0) })
            clock.advance(900); event(.ok, true); event(.ok, false)
            expect(take().isEmpty, "opening panel cancels pending submit through physical release")
            engine.setOverlayCapture(nil)
            event(.ok, true); engine.setActiveProfile("com.example.other")
            clock.advance(1000); event(.ok, true); event(.ok, false)
            expect(take().isEmpty && navigation.isEmpty, "focus change cancels hold without replay")
            engine.setApplicationNavigationEnabled(false)
            tap(.up)
            expect(take() == [.keyStroke(key: "up_arrow", mods: [])], "other applications retain arrows")
            engine.setActiveProfile(client.rawValue)
            event(.down, true); expect(take() == [.system("codex_context_down")], "new context press begins")
            engine.setConfig(config); clock.advance(1000); event(.down, true); event(.down, false)
            expect(take().isEmpty, "reload cancels repeat and consumes held key")
            if !independentMode {
                var escaped = false
                engine.onEscapeHatch = { escaped = true }
                event(.menu, true); clock.advance(900); event(.ok, true)
                let generation = engine.inputGeneration
                clock.advance(600) // menu escape wins before the newer OK hold
                expect(escaped && engine.inputGeneration != generation,
                       "legacy escape immediately revokes the input session")
                clock.advance(1000); event(.ok, true); event(.ok, false); event(.menu, false)
                expect(take().isEmpty, "escape cancels pending submit through OK release")
            }
            engine.setActiveProfile("com.example.other")
            event(.voice, true); clock.advance(100)
            engine.setActiveProfile(client.rawValue)
            event(.voice, true); clock.advance(1000); event(.voice, false)
            expect(take().isEmpty, "both configuration generations quarantine pre-profile voice repeat")
            tap(.voice)
            expect(take() == [.system("codex_context_focus")], "new physical press works after quarantined release")
            // Saved two-press dictation remains a normal explicit action until
            // the user installs the new physical-hold preset.
            config.profiles[client.rawValue] = [
                "voice": KeyBinding(tap: .system("codex_context_dictate"), hold: .voice),
            ]
            config.globalShortcuts = nil
            engine.setConfig(config); engine.setApplicationNavigationEnabled(false)
            tap(.voice)
            expect(take() == [.system("codex_context_dictate")], "saved legacy voice actions are not reinterpreted")
            event(.voice, true); clock.advance(100)
            config.profiles[client.rawValue] = preset.bindings
            engine.setConfig(config)
            clock.advance(1000); event(.voice, true); event(.voice, false)
            expect(take().isEmpty, "preset replacement cannot borrow a legacy in-flight voice hold")
            tap(.voice)
            expect(take() == [.system("codex_context_focus")], "new preset works after legacy voice release")
            engine.setActiveProfile("com.example.other")
            event(.voice, true); clock.advance(100); engine.setActiveProfile(client.rawValue)
            clock.advance(1000); event(.voice, true); event(.voice, false)
            expect(take().isEmpty, "profile change cannot borrow an unrelated in-flight voice hold")
            // A legacy/custom profile has not opted into semantic interception.
            config.profiles[client.rawValue] = ["ok": KeyBinding(tap: .keyStroke(key: "return", mods: []))]
            config.globalShortcuts = nil
            engine.setConfig(config); engine.setApplicationNavigationEnabled(true)
            tap(.ok); tap(.up)
            expect(take().isEmpty && navigation == [.ok, .ok, .up, .up],
                   "old/custom profiles retain existing geometric navigation")
        }
        return passed
    }

    static func systemDialogSelfCheck() -> Bool {
        let clock = ManualClock()
        let runner = RecordingRunner()
        var pending: [() -> Void] = []
        var received: [(RemoteKey, UInt64)] = []
        var codex: [RemoteKey] = []
        var config = MappingConfig()
        config.globalShortcuts = ["left": KeyBinding(hold: .system("space_left"))]
        let engine = MappingEngine(config: config, runner: runner, delegate: nil,
            dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) }, mainDispatch: { pending.append($0) })
        engine.onSystemDialogKey = { received.append(($0, $1)) }
        engine.onCodexUpdateKey = { codex.append($0) }
        func event(_ key: RemoteKey, _ isDown: Bool) { engine.handle(.init(key: key, isDown: isDown, timeNs: 0)) }
        func tap(_ key: RemoteKey) { event(key, true); event(key, false) }
        func drain() { while !pending.isEmpty { pending.removeFirst()() } }

        guard engine.tapRoute.nativeDirections.contains(.right) else { return false }
        engine.setSystemDialogCapture(.init(id: 1, systemOwned: false))
        guard engine.tapRoute.nativeDirections.isEmpty else { return false }
        event(.left, true); event(.left, true); clock.advance(900); event(.left, false)
        tap(.right); tap(.up); tap(.down); event(.ok, true); drain()
        guard received.map(\.0) == [.left, .right, .up, .down, .ok], received.allSatisfy({ $0.1 == 1 }),
              runner.actions.isEmpty else { return false }
        engine.setSystemDialogCapture(nil)
        event(.ok, true); event(.ok, false); clock.advance(900); drain()
        guard received.count == 5, runner.actions.isEmpty,
              engine.tapRoute.nativeDirections.isSuperset(of: [.up, .down, .right]) else { return false }

        engine.setSystemDialogCapture(.init(id: 2, systemOwned: false))
        tap(.ok)
        engine.setSystemDialogCapture(.init(id: 3, systemOwned: false))
        drain()
        guard received.count == 5 else { return false }
        engine.setActiveProfile("com.openai.codex")
        engine.setCodexUpdateDialogActive(true)
        tap(.left); drain()
        guard codex == [.left], received.count == 5 else { return false }
        engine.setSystemDialogCapture(.init(id: 4, systemOwned: true))
        tap(.down); drain()
        guard codex == [.left], received.last?.0 == .down, received.last?.1 == 4 else { return false }

        var panelKeys: [RemoteKey] = []
        let panelInput: (ButtonEvent) -> Void = { if $0.isDown { panelKeys.append($0.key) } }
        tap(.right) // queued for the old dialog when the panel opens
        engine.setOverlayCapture(panelInput, immediateDirections: true)
        let generation = engine.inputGeneration
        tap(.up); tap(.right)
        engine.setSystemDialogCapture(.init(id: 5, systemOwned: true))
        event(.left, true); clock.advance(900); event(.left, false)
        tap(.down); tap(.ok); drain()
        guard panelKeys == [.up, .right, .left, .down, .ok], engine.inputGeneration == generation,
              received.count == 6, codex == [.left], runner.actions.isEmpty else { return false }
        engine.setOverlayCapture(nil)
        tap(.up); drain()
        return received.count == 7 && received.last?.0 == .up && received.last?.1 == 5
    }

    static func applicationNavigationSelfCheck() -> Bool {
        let clock = ManualClock()
        let runner = RecordingRunner()
        var config = MappingConfig()
        config.globalShortcuts = [
            "left": KeyBinding(hold: .system("space_left")),
            "right": KeyBinding(hold: .system("space_right"), holdMs: 700),
            "back": KeyBinding(hold: .system("quit_app"), holdMs: 1200)
        ]
        let engine = MappingEngine(config: config, runner: runner, delegate: nil,
            dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) })
        var events: [String] = []
        var phases: [(RemoteKey, ApplicationNavigationReservedPhase)] = []
        var order: [String] = []
        engine.onApplicationNavigation = { events.append("\($0.rawValue)\($1 ? "+" : "-")") }
        engine.onApplicationNavigationReservedDirection = { key, phase in
            phases.append((key, phase)); order.append("\(key.rawValue):\(phase)")
        }
        engine.onGlobalAction = { action in runner.run(action); order.append("global") }
        func key(_ key: RemoteKey, _ down: Bool) {
            engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
        }
        func tap(_ k: RemoteKey) { key(k, true); key(k, false) }
        engine.setApplicationNavigationEnabled(true)
        guard engine.tapRoute.nativeDirections.isEmpty else { return false }
        // Every rapid press gets its own immediate preview/commit, never a double.
        for direction in [RemoteKey.left, .right, .up, .down] { tap(direction); tap(direction) }
        guard phases.map(\.1) == [.began, .committed, .began, .committed,
                                  .began, .committed, .began, .committed],
              events == ["up+", "up-", "up+", "up-", "down+", "down-", "down+", "down-"],
              runner.actions.isEmpty else { return false }
        clock.advance(1000)
        guard runner.actions.isEmpty else { return false }
        events.removeAll(); phases.removeAll(); order.removeAll()
        key(.left, true); clock.advance(649); key(.left, true)
        guard phases.map(\.1) == [.began], runner.actions.isEmpty else { return false }
        clock.advance(1)
        guard phases.map(\.1) == [.began, .cancelled],
              order == ["left:began", "left:cancelled", "global"],
              runner.actions == [.system("space_left")] else { return false }
        // A focus/capture change and raw autorepeat cannot replay the held key.
        engine.setActiveProfile("com.example.next")
        engine.setApplicationNavigationEnabled(false)
        key(.left, true); clock.advance(1500); key(.left, false)
        guard phases.count == 2, runner.actions == [.system("space_left")], events.isEmpty else { return false }
        engine.setApplicationNavigationEnabled(true)
        runner.actions.removeAll(); phases.removeAll()
        key(.right, true); clock.advance(699)
        guard runner.actions.isEmpty else { return false }
        clock.advance(1); key(.right, false)
        guard runner.actions == [.system("space_right")], phases.map(\.1) == [.began, .cancelled] else { return false }
        runner.actions.removeAll(); phases.removeAll()
        key(.left, true); engine.setActiveProfile("com.example.changed"); clock.advance(800)
        key(.left, true); key(.left, false)
        guard phases.map(\.1) == [.began, .cancelled], runner.actions.isEmpty else { return false }
        phases.removeAll()
        tap(.ok); tap(.back)
        guard events == ["ok+", "ok-", "back+", "back-"], runner.actions.isEmpty else { return false }
        events.removeAll()
        var overlay: [ButtonEvent] = []
        engine.setOverlayCapture({ overlay.append($0) }, immediateDirections: true)
        key(.left, true); clock.advance(900); key(.left, false); tap(.right); tap(.right)
        guard overlay.map(\.isDown) == [true, false, true, false, true, false],
              phases.isEmpty, events.isEmpty, runner.actions.isEmpty else { return false }
        engine.setOverlayCapture(nil)
        key(.up, true); engine.resetInputState(reason: "navigation test")
        guard events == ["up+", "up-"] else { return false }
        events.removeAll()
        key(.back, true); clock.advance(1200); key(.back, false)
        guard runner.actions == [.system("quit_app")], events.isEmpty else { return false }
        runner.actions.removeAll()
        engine.setApplicationNavigationEnabled(false)
        guard engine.tapRoute.nativeDirections == [.up, .down] else { return false }
        tap(.right)
        guard runner.actions == [.keyStroke(key: "right_arrow", mods: [])] else { return false }
        // Legacy mode does not acquire global Space holds or double decisions.
        config.globalShortcuts = nil
        engine.setConfig(config); engine.setApplicationNavigationEnabled(true)
        runner.actions.removeAll(); phases.removeAll()
        tap(.left); tap(.left); tap(.ok); tap(.back)
        guard events == ["left+", "left-", "left+", "left-", "ok+", "ok-", "back+", "back-"],
              phases.isEmpty, runner.actions.isEmpty else { return false }
        // An unrelated user-customized double still works outside app navigation.
        config.globalShortcuts = ["left": KeyBinding(double: .system("mute"))]
        engine.setConfig(config); events.removeAll()
        tap(.left); tap(.left)
        guard events == ["left+", "left-", "left+", "left-"], runner.actions.isEmpty else { return false }
        engine.setApplicationNavigationEnabled(false); events.removeAll()
        tap(.left); clock.advance(40); tap(.left)
        guard runner.actions == [.system("mute")] else { return false }
        defer { TransientSystemUI.clearMissionControlExit() }
        for independentMode in [false, true] {
            config.globalShortcuts = independentMode ? [:] : nil
            engine.setConfig(config); engine.setApplicationNavigationEnabled(true)
            events.removeAll(); runner.actions.removeAll()
            TransientSystemUI.markMissionControlEntered()
            tap(.up); tap(.ok)
            guard events.isEmpty,
                  runner.actions == [.keyStroke(key: "up_arrow", mods: []), .keyStroke(key: "return", mods: [])],
                  !TransientSystemUI.isMissionControlActive() else { return false }
        }
        return true
    }

    static func inputGenerationSelfCheck() -> Bool {
        let runner = RecordingRunner()
        var deliveries: [() -> Void] = []
        var resets = 0
        let engine = MappingEngine(config: MappingConfig(), runner: runner, delegate: nil,
            dispatch: { $0() }, scheduleAfter: { _, _ in }, mainDispatch: { deliveries.append($0) },
            reservedMouseIsActive: { false }, reservedMouseHandle: { _, _ in })
        engine.onInputReset = { resets += 1 }
        let heldAt = engine.inputGeneration
        engine._resetInputState("test lost keyUp", preserveReservedPresses: false)
        // The hold lease expires before the delayed main-thread notification runs.
        guard engine.inputGeneration != heldAt, resets == 0, runner.actions.isEmpty else { return false }
        let afterReset = engine.inputGeneration
        engine._setConfig(MappingConfig())
        guard engine.inputGeneration != afterReset else { return false }
        let beforeProfile = engine.inputGeneration
        engine._setActiveProfile("test.application")
        guard engine.inputGeneration != beforeProfile else { return false }
        deliveries.forEach { $0() }
        return resets == 3 && runner.actions.isEmpty
    }

    /// Reserved Space holds use fake actions, panels and mouse outputs only.
    static func reservedDirectionSelfCheck() -> Bool {
        var passed = true
        func expect(_ condition: Bool, _ message: String) {
            if !condition {
                passed = false
                print("[MappingEngine.reservedDirectionSelfCheck] FAIL: \(message)")
            }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        var mouseActive = false
        var mouseEvents: [(RemoteKey, Bool)] = []
        var dragging = false
        var cfg = MappingConfig()
        cfg.settings.holdMs = 100 // reserved LR use their own 650ms default
        cfg.globalShortcuts = [
            "left": KeyBinding(hold: .system("space_left")),
            "right": KeyBinding(hold: .system("space_right")),
        ]
        cfg.profiles["com.example.editor"] = [
            "left": KeyBinding(tap: .system("codex_scroll_down"),
                               hold: .system("wrong_app_hold"), overrideBase: true),
        ]
        let engine = MappingEngine(
            config: cfg, runner: runner, delegate: nil, dispatch: { $0() },
            scheduleAfter: { ms, work in clock.schedule(ms, work) },
            reservedMouseIsActive: { mouseActive },
            reservedMouseHandle: { mouseEvents.append(($0, $1)) },
            reservedMouseDeactivate: { mouseActive = false; dragging = false })
        func event(_ key: RemoteKey, _ down: Bool) {
            engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
        }
        func tap(_ key: RemoteKey) { event(key, true); clock.advance(10); event(key, false) }
        func takeActions() -> [Action] {
            let actions = runner.actions; runner.actions.removeAll(); return actions
        }
        expect(engine.tapRoute.nativeDirections == [.up, .down], "只有保留长按的左右退出原生直通")
        tap(.right)
        expect(takeActions() == [.keyStroke(key: "right_arrow", mods: [])], "单击release立即发方向键，不等250ms")
        tap(.right); tap(.right); clock.advance(300)
        expect(takeActions() == Array(repeating: .keyStroke(key: "right_arrow", mods: []), count: 2),
               "快速连续左右单击各自产生一次动作")
        event(.right, true); clock.advance(649); event(.right, true)
        expect(takeActions().isEmpty, "长按判定前不发原生键，autorepeat不重启计时")
        clock.advance(1)
        expect(takeActions() == [.system("space_right")], "650ms只触发一次全局长按")
        event(.right, true); clock.advance(1500); event(.right, false)
        expect(takeActions().isEmpty, "长按触发后吞到release，无连发和单击尾巴")
        engine.setActiveProfile("com.example.editor")
        event(.left, true); clock.advance(649)
        expect(takeActions().isEmpty, "App滚动/自定义hold在Space判定前无副作用")
        clock.advance(1); event(.left, false)
        expect(takeActions() == [.system("space_left")], "Space hold优先于App滚动与hold")
        tap(.left)
        expect(takeActions() == [.system("codex_scroll_down")], "短按release仍执行App动作一次")
        var captured: [ButtonEvent] = []
        engine.setOverlayCapture { captured.append($0) }
        tap(.right)
        expect(captured.map(\.isDown) == [true, false], "普通浮层短按在release提交一对事件")
        captured.removeAll()
        event(.left, true); clock.advance(650); event(.left, false)
        expect(captured.isEmpty && takeActions() == [.system("space_left")], "普通浮层长按没有导航前缀")
        engine.setOverlayCapture({ captured.append($0) }, immediateDirections: true)
        event(.left, true); clock.advance(1000); event(.left, false); tap(.right); tap(.right)
        expect(captured.map(\.isDown) == [true, false, true, false, true, false] && takeActions().isEmpty,
               "菜单/Dock捕获优先，长按及快速连按均不触发Space")
        engine.setOverlayCapture(nil)
        mouseActive = true; dragging = true
        tap(.right)
        expect(mouseEvents.map(\.1) == [true, false], "鼠标短按完整提交且无遗留按住")
        mouseEvents.removeAll()
        event(.left, true); clock.advance(649)
        expect(mouseEvents.isEmpty && takeActions().isEmpty, "鼠标Space长按判定前不移动")
        clock.advance(1); event(.left, true); clock.advance(1000); event(.left, false)
        expect(mouseEvents.isEmpty && takeActions() == [.system("space_left")] && !mouseActive && !dragging,
               "鼠标长按只切一次Space并退出拖拽")
        event(.right, true); engine.setActiveProfile("com.example.other"); clock.advance(900)
        event(.right, true); event(.right, false)
        expect(takeActions().isEmpty, "上下文切换取消pending hold，旧按压吞到release")
        event(.left, true); engine.setConfig(cfg); clock.advance(900); event(.left, false)
        expect(takeActions().isEmpty, "配置热载取消旧hold")
        event(.right, true); engine._resetInputState("device removal", preserveReservedPresses: false)
        tap(.right); clock.advance(900)
        expect(takeActions() == [.keyStroke(key: "right_arrow", mods: [])], "设备丢keyUp后新按压正常")
        var noReserved = cfg
        noReserved.globalShortcuts = [:]
        engine.setConfig(noReserved)
        expect(engine.tapRoute.nativeDirections == [.up, .down, .left, .right], "未启用保留hold时保持原生分流")
        if passed { print("[MappingEngine.reservedDirectionSelfCheck] passed") }
        return passed
    }

    static func independentRoutingSelfCheck() -> Bool {
        let clock = ManualClock()
        let runner = RecordingRunner()
        var cfg = MappingConfig()
        cfg.settings.holdMs = 600
        cfg.settings.doubleMs = 250
        cfg.globalShortcuts = [
            "home": KeyBinding(double: .overlay("window_picker")),
            "menu": KeyBinding(hold: .mouseMode, double: .overlay("system_menu")),
            "tv": KeyBinding(tap: .openApp("com.openai.codex"), double: .system("app_mru_back")),
            "back": KeyBinding(hold: .system("remote_reset"), holdMs: 1200),
            "power": KeyBinding(tap: .overlay("computer_power"), hold: Action.none),
            "volUp": KeyBinding(tap: .system("volume_up"))
        ]
        cfg.profiles["global"] = ["back": KeyBinding(tap: .keyStroke(key: "delete", mods: []))]
        cfg.profiles["com.openai.codex"] = [
            "home": KeyBinding(tap: .overlay("codex_sessions"), double: .system("mute")),
            "tv": KeyBinding(tap: .layerToggle(2)),
            "up": KeyBinding(tap: .system("codex_scroll_up"), overrideBase: true),
            "voice": KeyBinding(tap: .focusInput, hold: .voice),
            "volUp": KeyBinding(tap: .system("mute"))
        ]
        let engine = MappingEngine(config: cfg, runner: runner, delegate: nil,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) })
        func event(_ key: RemoteKey, _ down: Bool) {
            engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
        }
        func tap(_ key: RemoteKey) { event(key, true); clock.advance(10); event(key, false) }
        func twice(_ key: RemoteKey) { tap(key); clock.advance(40); tap(key); clock.advance(300) }
        func equals(_ actions: [Action]) -> Bool {
            let matches = runner.actions == actions
            if !matches { print("[independentRouting] 实得 \(runner.actions)，预期 \(actions)") }
            runner.actions.removeAll()
            return matches
        }
        engine.setActiveProfile("com.openai.codex")
        twice(.home)
        guard equals([.overlay("window_picker")]), !engine.tapRoute.nativeDirections.contains(.up) else { return false }
        tap(.home); clock.advance(250)
        guard equals([.overlay("codex_sessions")]) else { return false }
        var captured: [ButtonEvent] = []
        engine.setOverlayCapture { captured.append($0) }
        twice(.menu)
        guard captured.isEmpty, equals([.overlay("system_menu")]) else { return false }
        event(.menu, true); clock.advance(610); event(.menu, false)
        guard captured.isEmpty, equals([.mouseMode]) else { return false }
        tap(.back)
        guard captured.map(\.key) == [.back, .back] else { return false }
        var escaped = false
        engine.onEscapeHatch = { escaped = true }
        // Remote reset remains a global hold outside Codex's editor slot.
        engine.setActiveProfile("com.example.reset")
        event(.back, true); clock.advance(1210); event(.back, false)
        guard escaped, !engine.tapRoute.uiCapture else { return false }
        engine.setActiveProfile("com.openai.codex")
        tap(.voice)
        guard equals([.focusInput]) else { return false }
        event(.voice, true); clock.advance(610); event(.voice, false)
        guard equals([]) else { return false }
        event(.volUp, true); clock.advance(600); event(.volUp, false)
        guard runner.actions.count >= 3,
              runner.actions.allSatisfy({ $0 == .system("volume_up") }) else { return false }
        runner.actions.removeAll(); clock.advance(1000)
        guard equals([]) else { return false }
        tap(.power)
        guard equals([.overlay("computer_power")]) else { return false }
        event(.power, true); clock.advance(610); event(.power, false)
        guard equals([]) else { return false }
        engine.setActiveProfile("com.example.other")
        twice(.tv)
        guard equals([.system("app_mru_back")]) else { return false }

        // Codex panels consume Back hold without quit. Other apps retain the
        // global quit slot and never replay a tap after foreground changes.
        var quitConfig = cfg
        quitConfig.globalShortcuts?["back"] = KeyBinding(hold: .system("quit_app"), holdMs: 1200)
        quitConfig.profiles["com.openai.codex"]?["back"] = KeyBinding(
            tap: .keyStroke(key: "escape", mods: []), hold: .system("mute"), overrideBase: true)
        engine.setConfig(quitConfig)
        engine.setActiveProfile("com.openai.codex")
        tap(.back)
        guard equals([.keyStroke(key: "escape", mods: [])]) else { return false }
        captured.removeAll()
        engine.setOverlayCapture { captured.append($0) }
        event(.back, true); clock.advance(1199)
        guard equals([]), captured.isEmpty else { return false }
        clock.advance(1)
        guard equals([]), captured.isEmpty else { return false }
        event(.back, true) // repeated raw down while still physically held
        engine.setActiveProfile("com.example.next")
        clock.advance(1800); event(.back, false)
        guard equals([]), captured.isEmpty else { return false }
        engine.setOverlayCapture(nil)
        tap(.back)
        guard equals([.keyStroke(key: "delete", mods: [])]) else { return false }
        event(.back, true); clock.advance(1200)
        guard equals([.system("quit_app")]) else { return false }
        event(.back, true)
        engine.setActiveProfile("com.example.afterQuit")
        event(.back, false)
        guard equals([]) else { return false }
        tap(.back)
        guard equals([.keyStroke(key: "delete", mods: [])]) else { return false }
        event(.back, true); clock.advance(1199); event(.back, false)
        guard equals([.keyStroke(key: "delete", mods: [])]) else { return false }

        // Editing owns rapid Back taps even when global Back defines a double
        // and a tap. Outside an actual editor the saved global gestures win.
        var editingConfig = quitConfig
        editingConfig.profiles["com.openai.codex"] = Presets.codexDesktop.bindings
        editingConfig.globalShortcuts?["back"]?.tap = .system("mute")
        editingConfig.globalShortcuts?["back"]?.double = .overlay("system_menu")
        engine.setConfig(editingConfig)
        engine.setActiveProfile("com.openai.codex")
        var editorFocused = true
        engine.prepareCodexBackspace = {
            let editing = editorFocused
            return .init(editorFocused: editing, perform: {
                runner.run(.system(editing ? "codex_delete_backward" : "codex_context_back"))
            }, clear: {
                runner.run(.system("codex_clear_editor"))
            })
        }
        tap(.back); tap(.back); tap(.back)
        guard equals(Array(repeating: .system("codex_delete_backward"), count: 3)) else { return false }
        clock.advance(500)
        guard equals([]) else { return false }
        event(.back, true); event(.back, true); clock.advance(1200)
        guard equals([.system("codex_clear_editor")]) else { return false }
        event(.back, true); event(.back, false); clock.advance(500)
        guard equals([]) else { return false }
        editorFocused = false
        twice(.back)
        guard equals([.overlay("system_menu")]) else { return false }
        tap(.back); clock.advance(250)
        guard equals([.system("mute")]) else { return false }
        editorFocused = true
        captured.removeAll()
        engine.setOverlayCapture { captured.append($0) }
        tap(.back); clock.advance(250)
        guard equals([.system("mute")]), captured.isEmpty else { return false }
        engine.setOverlayCapture(nil)
        editingConfig.globalShortcuts?["back"]?.tap = nil
        editingConfig.globalShortcuts?["back"]?.double = nil
        engine.setConfig(editingConfig)
        captured.removeAll()
        engine.setOverlayCapture { captured.append($0) }
        tap(.back)
        guard equals([]), captured.map(\.key) == [.back, .back] else { return false }
        engine.setOverlayCapture(nil)
        // A press revoked by foreground/capture changes must not delete elsewhere.
        event(.back, true)
        engine.setActiveProfile("com.example.afterEditing")
        event(.back, false)
        guard equals([]) else { return false }
        engine.resetInputState(reason: "test")
        event(.volUp, true); event(.volUp, false)
        return equals([.system("volume_up")]) && codexBackPressSelfCheck()
    }

    /// Drive both gesture modes with a queued fake key sink. No AX or real keys.
    private static func codexBackPressSelfCheck() -> Bool {
        for independentMode in [false, true] {
            let clock = ManualClock()
            let runner = RecordingRunner()
            var config = MappingConfig()
            config.settings.holdMs = 600
            config.profiles["com.openai.codex"] = Presets.codexDesktop.bindings
            config.globalShortcuts = independentMode ? ["back": KeyBinding(hold: .system("quit_app"))] : nil
            let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) })
            engine.setActiveProfile("com.openai.codex")
            var focusedEditor: Int? = 1
            var captureAvailable = true
            var captures = 0
            var queued: [() -> Void] = []
            engine.prepareCodexBackspace = {
                captures += 1
                guard captureAvailable else { return nil }
                let editor = focusedEditor
                let generation = engine.inputGeneration
                return .init(editorFocused: editor != nil, perform: {
                    queued.append {
                        guard editor == focusedEditor, generation == engine.inputGeneration else { return }
                        runner.run(.system(editor == nil ? "codex_context_back" : "codex_delete_backward"))
                    }
                })
            }
            func event(_ down: Bool) {
                engine.handle(ButtonEvent(key: .back, isDown: down, timeNs: 0))
            }
            func drain() { while !queued.isEmpty { queued.removeFirst()() } }
            func expect(_ condition: Bool, _ message: String) -> Bool {
                if !condition { print("[codexBackPress] FAIL mode=\(independentMode): \(message)") }
                return condition
            }

            event(true); event(true)
            focusedEditor = 2
            event(false); drain()
            guard expect(captures == 1 && runner.actions.isEmpty, "focus change before release revokes the original editor") else { return false }

            focusedEditor = 1
            event(true); event(false)
            focusedEditor = 2
            drain()
            guard expect(runner.actions.isEmpty, "focus change after release revokes the queued edit") else { return false }

            focusedEditor = 1
            event(true); event(false)
            focusedEditor = 2
            event(true); event(false)
            drain()
            guard expect(runner.actions == [.system("codex_delete_backward")], "rapid presses retain separate editor snapshots") else { return false }
            runner.actions.removeAll()

            focusedEditor = nil
            event(true)
            focusedEditor = 1
            event(false); drain()
            guard expect(runner.actions.isEmpty, "a non-editor press cannot become a deletion") else { return false }

            captureAvailable = false
            event(true)
            captureAvailable = true
            event(false); drain()
            guard expect(runner.actions.isEmpty, "failed capture cannot retry against a later editor") else { return false }

            event(true); event(false)
            engine.resetInputState(reason: "queued backspace")
            drain()
            guard expect(runner.actions.isEmpty, "reset revokes queued edits") else { return false }

            event(true)
            engine.setActiveProfile("com.example.afterEditing")
            event(true); event(false); drain()
            guard expect(runner.actions.isEmpty, "foreground change consumes repeated down and the old release") else { return false }
            engine.setActiveProfile("com.openai.codex")

            focusedEditor = nil
            event(true); event(false); drain()
            guard expect(runner.actions == [.system("codex_context_back")], "non-editor Back preserves Escape behavior") else { return false }
        }
        return codexClearBackPressSelfCheck()
    }

    /// Old/new profiles and both gesture engines must consume Codex Return hold.
    /// Fake editor identities and a queued sink keep this test free of real keys.
    private static func codexClearBackPressSelfCheck() -> Bool {
        for independentMode in [false, true] {
            for hasCodexProfile in [false, true] {
                let clock = ManualClock()
                let runner = RecordingRunner()
                var config = MappingConfig()
                config.settings.holdMs = 600
                config.profiles["com.openai.codex"] = hasCodexProfile ? Presets.codexDesktop.bindings : [:]
                let quit = KeyBinding(tap: .keyStroke(key: "escape", mods: []),
                                      hold: .system("quit_app"), overrideBase: true)
                config.profiles["com.example.other"] = ["back": quit]
                config.globalShortcuts = independentMode ? ["back": quit] : nil
                let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                    dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) })
                engine.setActiveProfile("com.openai.codex")
                var focusedEditor: Int? = 1
                var captures = 0
                var captureAvailable = true
                var cleared: [Int] = []
                var queued: [() -> Void] = []
                engine.prepareCodexBackspace = {
                    captures += 1
                    guard captureAvailable else { return nil }
                    let editor = focusedEditor
                    let generation = engine.inputGeneration
                    return .init(editorFocused: editor != nil, perform: {}, clear: {
                        queued.append {
                            guard generation == engine.inputGeneration,
                                  let editor, editor == focusedEditor else { return }
                            cleared.append(editor)
                        }
                    })
                }
                func event(_ down: Bool) {
                    engine.handle(ButtonEvent(key: .back, isDown: down, timeNs: 0))
                }
                func hold() { event(true); clock.advance(600); event(false) }
                func drain() { while !queued.isEmpty { queued.removeFirst()() } }
                func expect(_ condition: Bool, _ message: String) -> Bool {
                    if !condition {
                        print("[codexClearBackPress] FAIL independent=\(independentMode) profile=\(hasCodexProfile): \(message)")
                    }
                    return condition
                }
                hold(); drain()
                guard expect(cleared == [1] && runner.actions.isEmpty, "hold clears once and overrides quit without profile migration") else { return false }
                cleared.removeAll()

                let before = captures
                event(true); event(true); focusedEditor = 2
                clock.advance(600); event(false); drain()
                guard expect(captures == before + 1 && cleared.isEmpty && runner.actions.isEmpty,
                             "repeated down cannot replace the original editor") else { return false }

                focusedEditor = 1
                hold(); focusedEditor = 2; drain()
                guard expect(cleared.isEmpty, "focus change after hold revokes queued clearing") else { return false }
                focusedEditor = nil
                event(true); focusedEditor = 2; clock.advance(600); event(false); drain()
                guard expect(cleared.isEmpty && runner.actions.isEmpty, "non-editor hold neither clears a later editor nor quits") else { return false }
                captureAvailable = false
                hold(); captureAvailable = true; drain()
                guard expect(cleared.isEmpty && runner.actions.isEmpty, "capture failure never falls through to quit") else { return false }

                hold(); engine.resetInputState(reason: "queued clear"); drain()
                guard expect(cleared.isEmpty, "input reset revokes queued clearing") else { return false }
                event(true); engine.setOverlayCapture({ _ in }); clock.advance(600); event(false); drain()
                guard expect(cleared.isEmpty && runner.actions.isEmpty, "opening a panel revokes the press") else { return false }
                let panelCaptures = captures
                hold(); drain()
                guard expect(captures == panelCaptures && cleared.isEmpty && runner.actions.isEmpty,
                             "panel hold neither captures its editor nor quits") else { return false }
                engine.setOverlayCapture(nil)

                event(true); engine.setActiveProfile("com.example.other"); clock.advance(600); event(false); drain()
                guard expect(cleared.isEmpty && runner.actions.isEmpty, "foreground change consumes the old hold") else { return false }
                hold(); drain()
                guard expect(runner.actions == [.system("quit_app")], "other app retains its configured quit hold") else { return false }
                runner.actions.removeAll()

                if independentMode {
                    engine.setActiveProfile("com.openai.codex")
                    MouseMode.shared.toggle()
                    hold(); drain()
                    MouseMode.shared.deactivate()
                    guard expect(cleared.isEmpty && runner.actions.isEmpty, "Codex mouse-mode hold cannot clear or quit") else { return false }
                }
            }
        }
        return true
    }

    /// 记录 runner 收到的动作，供断言。
    private final class RecordingRunner: ActionRunning {
        var actions: [Action] = []
        func run(_ action: Action) { actions.append(action) }
    }

    /// 记录层变化，供断言。
    private final class RecordingDelegate: MappingEngineDelegate {
        var layers: [Int] = []
        func mappingLog(_ message: String) {}
        func layerChanged(_ layer: Int) { layers.append(layer) }
    }

    /// 虚拟时钟：登记延迟回调，`advance` 按时间序触发（允许回调再登记新回调）。
    private final class ManualClock {
        private var now = 0
        private var pending: [(at: Int, work: () -> Void)] = []

        func schedule(_ ms: Int, _ work: @escaping () -> Void) {
            pending.append((now + max(0, ms), work))
        }

        func advance(_ ms: Int) {
            let target = now + ms
            while let idx = pending.enumerated()
                .filter({ $0.element.at <= target })
                .min(by: { $0.element.at < $1.element.at })?.offset {
                let item = pending.remove(at: idx)
                now = item.at
                item.work()
            }
            now = target
        }
    }

    /// 构造带 global profile 的测试配置。holdMs=100，doubleMs=80。
    private static func makeTestConfig() -> MappingConfig {
        var cfg = MappingConfig()
        cfg.settings.holdMs = 100
        cfg.settings.doubleMs = 80
        cfg.profiles["global"] = [
            // 只有 tap、无 double → 松开零延迟发 tap
            "back": KeyBinding(tap: .keyStroke(key: "escape", mods: [])),
            // 有 double，且层1有短按覆盖
            "up": KeyBinding(tap: .keyStroke(key: "up_arrow", mods: []),
                             double: .keyStroke(key: "page_up", mods: []),
                             layers: ["1": .keyStroke(key: "k", mods: ["right_option"])]),
            "down": KeyBinding(tap: .keyStroke(key: "down_arrow", mods: []),
                               layers: ["1": .keyStroke(key: "k", mods: ["right_option"])]),
            // hold=瞬时层1，gesture 上/右
            "ok": KeyBinding(tap: .keyStroke(key: "return", mods: []),
                             hold: .layerMomentary(1),
                             gesture: ["up": .system("mission_control"),
                                       "right": .keyStroke(key: "right_arrow", mods: [])]),
            // hold=锁定层2
            "tv": KeyBinding(tap: .system("volume_up"),
                             hold: .layerToggle(2)),
        ]
        return cfg
    }

    /// 纯逻辑自测：用虚拟时钟模拟事件序列，断言产出的 action / layer 序列。
    /// 不依赖真实硬件或真实定时器。全部通过返回 true。
    static func selfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.selfCheck] FAIL: \(msg)") }
        }

        // 每个场景独立构建引擎，避免跨场景串扰。
        func makeEngine() -> (MappingEngine, RecordingRunner, RecordingDelegate, ManualClock) {
            let clock = ManualClock()
            let runner = RecordingRunner()
            let del = RecordingDelegate()
            let engine = MappingEngine(config: makeTestConfig(),
                                       runner: runner,
                                       delegate: del,
                                       dispatch: { $0() },
                                       scheduleAfter: { ms, work in clock.schedule(ms, work) })
            return (engine, runner, del, clock)
        }
        func down(_ e: MappingEngine, _ k: RemoteKey) { e.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ e: MappingEngine, _ k: RemoteKey)   { e.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 场景 A：基础文字输入态保护返回键，Profile 写成 escape 也只能产出 Delete。
        do {
            let (e, r, _, c) = makeEngine()
            down(e, .back); c.advance(10); up(e, .back)
            expect(r.actions == [.keyStroke(key: "delete", mods: [])], "A protected delete tap immediate")
        }

        // 场景 B：基础方向即使 Profile 配了 double，也不等待窗口，立即保持光标移动。
        do {
            let (e, r, _, c) = makeEngine()
            down(e, .up); c.advance(10); up(e, .up)
            expect(r.actions == [.keyStroke(key: "up_arrow", mods: [])], "B protected arrow is immediate")
            c.advance(80)
            expect(r.actions == [.keyStroke(key: "up_arrow", mods: [])], "B no delayed extra action")
        }

        // 场景 C：基础方向的两次点按就是两次光标移动，不能变成 Profile 双击动作。
        do {
            let (e, r, _, c) = makeEngine()
            down(e, .up); c.advance(10); up(e, .up)
            c.advance(40)                              // 窗口内
            down(e, .up); c.advance(10); up(e, .up)
            c.advance(100)
            expect(r.actions == [.keyStroke(key: "up_arrow", mods: []),
                                 .keyStroke(key: "up_arrow", mods: [])],
                   "C double cannot replace base cursor movement")
        }

        // 场景 D：ok 长按进瞬时层1 → 无手势绑定的 down 走模式覆盖(k) → 松开回落。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .ok); c.advance(100)               // hold → 瞬时层1
            expect(d.layers == [1], "D layer 1 on hold")
            down(e, .down); c.advance(10); up(e, .down)
            up(e, .ok)                                 // 松开 ok → 回落
            expect(r.actions == [.keyStroke(key: "k", mods: ["right_option"])], "D layered tap = k")
            expect(d.layers == [1, 0], "D layer back to 0 on release")
        }

        // 场景 E：ok 按住 + 方向上 → 手势(mission_control)，抑制 ok.tap 与方向键动作。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .ok); c.advance(20)                // ok 按住，hold 未到
            down(e, .up)                               // 方向上 → 手势
            up(e, .up); up(e, .ok)
            c.advance(200)
            expect(r.actions == [.system("mission_control")], "E gesture only")
            expect(d.layers.isEmpty, "E no layer change")
        }

        // 场景 E2：用户按稳超过 holdMs 后再按方向，手势仍必须可用。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .ok); c.advance(120)               // 已进入瞬时模式
            down(e, .up); up(e, .up); up(e, .ok)
            expect(r.actions == [.system("mission_control")], "E2 gesture remains available after hold")
            expect(d.layers == [1, 0], "E2 mode still exits cleanly")
        }

        // 场景 F：tv 长按锁定层2，再长按解锁回层0；tv 的 tap(volume_up) 从不发。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)   // toggle → 层2
            down(e, .tv); c.advance(100); up(e, .tv)   // toggle → 层0
            expect(d.layers == [2, 0], "F toggle layer on/off")
            expect(r.actions.isEmpty, "F no tap fired while holding")
        }

        // 场景 F1：锁定层 20s 无操作自动退出；中途任意按键会重置计时。
        do {
            let (e, _, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)
            c.advance(Self.lockedLayerIdleMs - 1)
            expect(e.tapRoute.effectiveLayer == 2, "F1 layer remains before idle deadline")
            down(e, .volUp); up(e, .volUp)              // 活动重置 20s
            c.advance(Self.lockedLayerIdleMs - 1)
            expect(e.tapRoute.effectiveLayer == 2, "F1 activity restarts idle deadline")
            c.advance(1)
            expect(e.tapRoute.effectiveLayer == 0, "F1 idle timeout returns to base layer")
            expect(d.layers == [2, 0], "F1 idle timeout emits layerChanged(0)")
        }

        // 场景 F1b：调度中心内左右切 Space，Home/菜单短按发 Esc 退出。
        do {
            let (e, r, _, c) = makeEngine()
            TransientSystemUI.markMissionControlEntered()
            down(e, .left); up(e, .left)
            down(e, .right); up(e, .right)
            down(e, .home); c.advance(10); up(e, .home)
            expect(r.actions == [.system("space_left"), .system("space_right"),
                                 .keyStroke(key: "escape", mods: [])],
                   "F1b directions switch Spaces and Home exits Mission Control")
            TransientSystemUI.clearMissionControlExit()
        }

        // 场景 F2：基础态的覆盖规则——
        //   · OK 短按：per-app 显式声明放行（飞书 ⌘+Enter 发送这类需求）；
        //   · back 与 OK 双击：仍然一律受保护，overlay 改不动；
        //   · 长按清空返回仍只由 deleteAllOnHold 显式开启。
        do {
            var cfg = makeTestConfig()
            cfg.profiles["com.example.unsafe"] = [
                "ok": KeyBinding(tap: .shell("unsafe-ok"), double: .shell("unsafe-ok-double")),
                "back": KeyBinding(tap: .shell("unsafe-back"), hold: .shell("unsafe-hold"),
                                   double: .shell("unsafe-back-double")),
            ]
            let c = ManualClock()
            let r = RecordingRunner()
            let e = MappingEngine(config: cfg, runner: r, delegate: nil,
                                  dispatch: { $0() }, scheduleAfter: { ms, work in c.schedule(ms, work) })
            e.setActiveProfile("com.example.unsafe")
            down(e, .ok); c.advance(10); up(e, .ok)
            down(e, .back); c.advance(10); up(e, .back)
            // OK 立即产出 overlay 的 tap（没有等满 doubleMs）——同时证明 ok.double 被吞：
            // 若 double 生效，tap 会被推迟到双击窗口结束。
            expect(r.actions == [.shell("unsafe-ok"),
                                 .keyStroke(key: "delete", mods: [])],
                   "F2 per-app OK tap 生效、back 仍受保护、OK double 仍被吞")

            // global 改不动基础语义：同样的 tap 写在 global 上必须无效。
            do {
                var g = cfg
                g.profiles["global"]?["ok"]?.tap = .shell("global-ok")
                g.profiles["com.example.unsafe"] = nil
                let c2 = ManualClock()
                let r2 = RecordingRunner()
                let e2 = MappingEngine(config: g, runner: r2, delegate: nil,
                                       dispatch: { $0() }, scheduleAfter: { ms, work in c2.schedule(ms, work) })
                down(e2, .ok); c2.advance(10); up(e2, .ok)
                expect(r2.actions == [.keyStroke(key: "return", mods: [])],
                       "F2 global 的 OK tap 仍被基础态保护挡下")
            }

            cfg.settings.deleteAllOnHold = true
            e.setConfig(cfg)
            down(e, .back); c.advance(100); up(e, .back)
            expect(r.actions.last == .macro(steps: [
                .action(.keyStroke(key: "a", mods: ["left_cmd"])),
                .action(.keyStroke(key: "delete", mods: [])),
            ]), "F2 delete-all hold requires explicit setting")
        }

        // 场景 G：App Profile 只覆盖 OK.tap 时，仍继承 global 的 OK.gesture。
        do {
            var cfg = makeTestConfig()
            cfg.profiles["com.example.app"] = ["ok": KeyBinding(tap: .keyStroke(key: "space", mods: []))]
            let clock = ManualClock()
            let runner = RecordingRunner()
            let engine = MappingEngine(config: cfg, runner: runner, delegate: nil,
                                       dispatch: { $0() },
                                       scheduleAfter: { ms, work in clock.schedule(ms, work) })
            engine.setActiveProfile("com.example.app")
            down(engine, .ok); clock.advance(20); down(engine, .up)
            up(engine, .up); up(engine, .ok)
            expect(runner.actions == [.system("mission_control")], "G profile slot overlay inherits gesture")
        }

        ok = douyinShortTapSelfCheck() && ok
        ok = douyinNavigationSelfCheck() && ok
        ok = douyinVoiceSelfCheck() && ok
        if ok { print("[MappingEngine.selfCheck] all scenarios passed") }
        return ok
    }

    static func douyinShortTapSelfCheck() -> Bool {
        var passed = true
        func expect(_ condition: Bool, _ message: String) {
            if !condition { passed = false; print("[MappingEngine.douyinShortTapSelfCheck] FAIL: \(message)") }
        }
        for independentMode in [false, true] {
            let clock = ManualClock()
            let runner = RecordingRunner()
            var config = MappingConfig()
            config.settings.holdMs = 600
            config.settings.doubleMs = 250
            let bindings = [
                "home": KeyBinding(tap: .system("show_desktop"), hold: .system("volume_up"),
                                   double: .system("mute")),
                "menu": KeyBinding(tap: .overlay("menu"), hold: .system("volume_down"),
                                   double: .system("play_pause")),
                "back": KeyBinding(hold: .system("quit_app"), double: .system("mute")),
            ]
            config.profiles["global"] = bindings
            config.globalShortcuts = independentMode ? bindings : nil
            var mainWork: [() -> Void] = []
            var mouseActive = false
            var mouseEvents: [String] = []
            let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) },
                mainDispatch: { mainWork.append($0) },
                reservedMouseIsActive: { mouseActive },
                reservedMouseHandle: { mouseEvents.append("\($0.rawValue)\($1 ? "+" : "-")") },
                reservedMouseDeactivate: { mouseActive = false })
            var taps: [RemoteKey] = []
            var acceptsTap = true
            engine.onDouyinShortTap = { taps.append($0); return acceptsTap }
            func drainMain() {
                while !mainWork.isEmpty { mainWork.removeFirst()() }
            }
            func event(_ key: RemoteKey, _ down: Bool) {
                engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
            }
            func tap(_ key: RemoteKey) { event(key, true); event(key, false) }
            func settle() { clock.advance(300); drainMain() }
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            tap(.home); drainMain(); tap(.menu); drainMain()
            expect(taps == [.home, .menu] && runner.actions.isEmpty,
                   "home/menu route on release without waiting for the double window (independent=\(independentMode))")
            taps.removeAll()
            event(.back, true); event(.back, true); drainMain()
            expect(taps.isEmpty && runner.actions.isEmpty, "Back waits for release and ignores repeat-down")
            event(.back, false); drainMain()
            tap(.back); drainMain()
            expect(taps == [.back, .back] && runner.actions.isEmpty,
                   "each live Back release reaches the app hook once in both config generations")
            taps.removeAll()
            engine.lockedLayer = 2; engine.recomputeLayer()
            tap(.home); settle(); tap(.menu); settle(); tap(.back); settle()
            expect(taps == [.home, .menu, .back] && runner.actions.isEmpty, "Douyin taps override active mapping layers")
            engine.lockedLayer = 0; engine.recomputeLayer(); taps.removeAll()
            mouseActive = true
            tap(.home); settle(); tap(.menu); settle()
            expect(taps == [.home, .menu] && runner.actions.isEmpty && mouseEvents.isEmpty,
                   "Douyin taps override mouse-mode short taps")
            taps.removeAll()
            acceptsTap = false
            tap(.menu); settle()
            expect(taps == [.menu] && (independentMode
                ? runner.actions == [.overlay("menu")] && mouseEvents.isEmpty
                : runner.actions.isEmpty && mouseEvents == ["menu+", "menu-"]),
                   "declined mouse tap preserves original fallback")
            if independentMode {
                var noGlobalMenuTap = config
                noGlobalMenuTap.globalShortcuts?["menu"]?.tap = nil
                engine.setConfig(noGlobalMenuTap)
                taps.removeAll(); runner.actions.removeAll(); mouseEvents.removeAll(); mouseActive = true
                tap(.menu); settle()
                expect(taps == [.menu] && runner.actions.isEmpty && mouseEvents == ["menu+", "menu-"],
                       "declined unreserved mouse tap stays in MouseMode")
                engine.setConfig(config)
            }
            mouseActive = false; taps.removeAll(); runner.actions.removeAll()
            acceptsTap = false
            tap(.menu); settle()
            expect(taps == [.menu] && runner.actions == [.overlay("menu")], "declined menu preserves fallback")
            taps.removeAll(); runner.actions.removeAll()
            tap(.back); settle()
            expect(taps == [.back] && runner.actions == [.keyStroke(key: "delete", mods: [])],
                   "non-live Back declined by handler preserves the existing short action")
            taps.removeAll(); runner.actions.removeAll(); acceptsTap = true
            for key in [RemoteKey.home, .menu] {
                tap(key); clock.advance(40); tap(key); settle()
                event(key, true); clock.advance(600); event(key, false); settle()
            }
            expect(taps == [.home, .home, .menu, .menu] && runner.actions == [.system("volume_up"), .system("volume_down")],
                   "rapid independent taps stay in Douyin; long press stays global")
            runner.actions.removeAll(); taps.removeAll()
            event(.back, true); clock.advance(600); event(.back, false); settle()
            expect(taps.isEmpty && runner.actions == (independentMode
                ? [.system("quit_app")] : [.keyStroke(key: "delete", mods: [])]),
                   "Back hold keeps the existing global/legacy behavior without navigating")
            runner.actions.removeAll()
            engine.setActiveProfile("com.example.other")
            tap(.home); clock.advance(40); tap(.home); settle()
            expect(taps.isEmpty && runner.actions == [.system("mute")], "other apps keep global double")
            runner.actions.removeAll()
            tap(.home); settle()
            expect(taps.isEmpty && runner.actions == [.system("show_desktop")], "other apps keep normal Home")
            runner.actions.removeAll()
            tap(.back); settle()
            expect(taps.isEmpty && runner.actions == [.keyStroke(key: "delete", mods: [])],
                   "other apps keep normal Back")
            runner.actions.removeAll()
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            tap(.back); engine.setActiveProfile("com.example.other"); settle()
            expect(taps.isEmpty && runner.actions.isEmpty, "switch before queued Back discards navigation")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            tap(.home); engine.setActiveProfile("com.example.other"); settle()
            expect(taps.isEmpty && runner.actions.isEmpty, "switch before queued delivery discards old tap")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            tap(.menu); clock.advance(300)
            engine.setActiveProfile("com.example.other"); drainMain()
            expect(taps.isEmpty && runner.actions.isEmpty, "switch before main callback discards old tap")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            engine.onDouyinShortTap = { key in
                taps.append(key); engine.setActiveProfile("com.example.other"); return false
            }
            tap(.menu); settle()
            expect(taps == [.menu] && runner.actions.isEmpty, "declined callback cannot fallback into a new app")
            taps.removeAll()
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            var captured: [RemoteKey] = []
            engine.setOverlayCapture({ if $0.isDown { captured.append($0.key) } },
                                     immediateDirections: true, prioritizeNavigationTaps: true)
            for key in [RemoteKey.left, .right, .up, .down, .ok, .back, .menu, .home] { tap(key); settle() }
            expect(captured == [.left, .right, .up, .down, .ok, .back, .menu, .home]
                   && taps.isEmpty && runner.actions.isEmpty, "modal navigation beats app and global short taps")
            if independentMode {
                captured.removeAll()
                tap(.home); clock.advance(40); tap(.home); settle()
                event(.menu, true); clock.advance(600); event(.menu, false); settle()
                expect(captured == [.home, .home] && runner.actions == [.system("volume_down")],
                       "Douyin modal receives both taps immediately and preserves hold")
            }
        }
        if passed { print("[MappingEngine.douyinShortTapSelfCheck] all scenarios passed") }
        return passed
    }

    /// Physical voice owns exactly one live-room press. No OS repeat or stale
    /// release may turn a hold into a tap or borrow another app's press.
    static func douyinVoiceSelfCheck() -> Bool {
        var passed = true
        func expect(_ condition: Bool, _ message: String) {
            if !condition { passed = false; print("[MappingEngine.douyinVoiceSelfCheck] FAIL: \(message)") }
        }
        for independentMode in [false, true] {
            let clock = ManualClock()
            let runner = RecordingRunner()
            var config = MappingConfig()
            config.settings.holdMs = 600
            config.settings.doubleMs = 0
            config.profiles["global"] = ["voice": KeyBinding(tap: .system("existing_voice_tap"),
                                                           hold: .system("existing_voice_hold"))]
            config.profiles["com.bytedance.douyin.desktop"] = ["voice": KeyBinding(holdMs: 450)]
            config.globalShortcuts = independentMode ? [:] : nil
            var mouseActive = false
            let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) },
                reservedMouseIsActive: { mouseActive })
            func event(_ down: Bool, eligible: Bool = false) {
                engine.handle(ButtonEvent(key: .voice, isDown: down, timeNs: 0),
                              douyinLiveVoiceEligible: eligible)
            }
            func tap(eligible: Bool) { event(true, eligible: eligible); event(false) }
            func take() -> [Action] { let result = runner.actions; runner.actions.removeAll(); return result }
            let focus = Action.system("douyin_live_voice_focus")
            let start = Action.system("douyin_live_voice_start")
            let end = Action.system("douyin_live_voice_end")
            let cancel = Action.system("douyin_live_voice_cancel")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            tap(eligible: true)
            expect(take() == [focus], "live tap focuses the chat editor exactly once")
            event(true, eligible: true); clock.advance(449); event(true)
            expect(take().isEmpty, "repeat cannot trigger before local hold threshold")
            clock.advance(1)
            expect(take() == [start], "hold begins at the configured local threshold")
            event(true, eligible: true); clock.advance(1500)
            expect(take().isEmpty, "raw repeat and expired timers cannot start twice")
            event(false); event(false)
            expect(take() == [end], "hold release ends once without focusing")
            tap(eligible: true); tap(eligible: true); clock.advance(1000)
            expect(take() == [focus, focus], "rapid taps remain separate and invalidate hold timers")
            tap(eligible: false)
            expect(take() == [.system("existing_voice_tap")], "non-live Douyin keeps configured voice tap")
            event(true); event(true, eligible: true); clock.advance(700); event(false)
            expect(take() == [.system("existing_voice_hold")], "a repeated down cannot borrow a non-live press")
            engine.setActiveProfile("com.example.other")
            tap(eligible: true)
            expect(take() == [.system("existing_voice_tap")], "eligibility cannot take voice from another app")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            event(true, eligible: true); clock.advance(100)
            engine.setActiveProfile("com.example.other"); clock.advance(1000)
            event(true, eligible: true); event(false)
            expect(take().isEmpty, "profile loss before threshold consumes repeats and release")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            event(true, eligible: true); clock.advance(450); _ = take()
            engine.setActiveProfile("com.example.other")
            expect(take() == [cancel], "profile loss cancels active recognition")
            event(false)
            expect(take().isEmpty, "cancelled hold never ends or focuses on release")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            event(true, eligible: true); clock.advance(450); _ = take()
            var captured = 0
            engine.setOverlayCapture({ _ in captured += 1 })
            expect(take() == [cancel], "modal capture cancels an active hold")
            event(false)
            expect(captured == 0 && take().isEmpty, "held voice release cannot leak into the new modal")
            tap(eligible: true)
            expect(captured == 2 && take().isEmpty, "modal receives its own physical voice press")
            engine.setOverlayCapture(nil)
            event(true, eligible: true); clock.advance(100); mouseActive = true
            clock.advance(500); event(false)
            expect(take().isEmpty, "mouse context revokes pending voice without fallback")
            mouseActive = false
            event(true, eligible: true); clock.advance(450); _ = take()
            engine.setConfig(config)
            expect(take() == [cancel], "reload cancels recognition and consumes its old release")
            event(false)
            event(true, eligible: true); clock.advance(450); _ = take()
            engine.resetInputState(reason: "voice device removed")
            expect(take() == [cancel], "lost-release reset cancels recognition")
            tap(eligible: true)
            expect(take() == [focus], "device reset permits a new physical press")
            event(true, eligible: true); clock.advance(450); _ = take()
            engine.toggleLayer(2)
            expect(take() == [cancel], "layer transition cancels recognition")
            event(false); engine.toggleLayer(2)
            event(true, eligible: true); clock.advance(450); _ = take()
            engine.setSuspended(true)
            expect(take() == [cancel], "suspending cancels recognition")
            event(false); engine.setSuspended(false)
            event(false)
            expect(take().isEmpty, "suspension cannot replay the old voice release")
        }
        if passed { print("[MappingEngine.douyinVoiceSelfCheck] all scenarios passed") }
        return passed
    }

    static func douyinNavigationSelfCheck() -> Bool {
        var passed = true
        func expect(_ condition: Bool, _ message: String) {
            if !condition { passed = false; print("[MappingEngine.douyinNavigationSelfCheck] FAIL: \(message)") }
        }
        for independentMode in [false, true] {
            let clock = ManualClock()
            let runner = RecordingRunner()
            var config = MappingConfig()
            config.settings.holdMs = 600
            config.settings.doubleMs = 250
            let bindings: [String: KeyBinding] = [:]
            config.profiles["global"] = bindings
            config.globalShortcuts = independentMode ? bindings : nil
            var mainWork: [() -> Void] = []
            var mouseActive = false
            let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                dispatch: { $0() }, scheduleAfter: { clock.schedule($0, $1) },
                mainDispatch: { mainWork.append($0) }, reservedMouseIsActive: { mouseActive })
            var taps: [RemoteKey] = []
            var accepts = true
            engine.onDouyinNavigationTap = { taps.append($0); return accepts }
            func drainMain() { while !mainWork.isEmpty { mainWork.removeFirst()() } }
            func event(_ key: RemoteKey, _ down: Bool) {
                engine.handle(ButtonEvent(key: key, isDown: down, timeNs: 0))
            }
            func tap(_ key: RemoteKey) { event(key, true); event(key, false) }
            func settle() { clock.advance(700); drainMain() }
            let keys: [RemoteKey] = [.up, .down, .left, .right, .ok]
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            expect(engine.tapRoute.nativeDirections.isEmpty, "Douyin resolves all four directions in its content")
            for key in keys { tap(key); settle() }
            expect(taps == keys && runner.actions.isEmpty, "all navigation taps reach the separate hook")
            taps.removeAll(); accepts = false
            for key in keys { tap(key); settle() }
            expect(taps == keys && runner.actions == ["up_arrow", "down_arrow", "left_arrow", "right_arrow", "return"]
                .map { .keyStroke(key: $0, mods: []) }, "declined taps retain native fallback")
            taps.removeAll(); runner.actions.removeAll(); accepts = true
            if independentMode {
                var reservedConfig = config
                reservedConfig.globalShortcuts = [
                    "left": KeyBinding(hold: .system("volume_up")),
                    "right": KeyBinding(hold: .system("volume_down")),
                ]
                engine.setConfig(reservedConfig)
                for key in [RemoteKey.left, .right] {
                    tap(key); settle()
                    event(key, true); clock.advance(700); event(key, false); settle()
                }
                expect(taps == [.left, .right] && runner.actions == [.system("volume_up"), .system("volume_down")],
                    "horizontal taps navigate while global holds still win in Douyin")
                taps.removeAll(); runner.actions.removeAll()
                reservedConfig.globalShortcuts = ["left": KeyBinding(double: .system("mute"))]
                engine.setConfig(reservedConfig)
                tap(.left); clock.advance(40); tap(.left); settle()
                expect(taps.isEmpty && runner.actions == [.system("mute")], "existing horizontal global double stays configured")
                tap(.left); settle()
                expect(taps == [.left], "single horizontal tap still navigates when a global double is configured")
                taps.removeAll(); runner.actions.removeAll()
                engine.setConfig(config)
            }
            event(.ok, true); event(.ok, true); clock.advance(1500); drainMain()
            expect(taps.isEmpty && runner.actions.isEmpty, "held/repeated OK never auto-confirms")
            event(.ok, false); settle()
            expect(taps == [.ok], "OK commits once on release")
            taps.removeAll()
            tap(.up); engine.setActiveProfile("com.example.other"); drainMain()
            expect(taps.isEmpty && runner.actions.isEmpty, "foreground switch revokes queued main callback")
            expect(engine.tapRoute.nativeDirections.contains(.up), "other apps restore native direction routing")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            event(.up, true); engine.setActiveProfile("com.example.other")
            clock.advance(700); event(.up, false); settle()
            expect(taps.isEmpty && runner.actions.isEmpty, "old held vertical direction is consumed through release")
            engine.setActiveProfile("com.bytedance.douyin.desktop")
            event(.ok, true); engine.resetInputState(reason: "navigation reset")
            event(.ok, false); settle()
            expect(taps.isEmpty && runner.actions.isEmpty, "reset discards pending navigation and orphan release")
            tap(.down); mouseActive = true; drainMain()
            expect(taps.isEmpty && runner.actions.isEmpty, "mouse mode change revokes queued navigation")
            mouseActive = false
            var captured: [RemoteKey] = []
            engine.setOverlayCapture({ if $0.isDown { captured.append($0.key) } }, immediateDirections: true)
            let overlayKeys: [RemoteKey] = [.left, .right, .up, .down, .ok]
            for key in overlayKeys { tap(key); settle() }
            expect(captured == overlayKeys && taps.isEmpty && runner.actions.isEmpty,
                "modal overlay keeps all arrows and takes precedence")
            engine.setOverlayCapture(nil)
            engine.onDouyinNavigationTap = { key in
                taps.append(key); engine.setActiveProfile("com.example.other"); return false
            }
            tap(.ok); settle()
            expect(taps == [.ok] && runner.actions.isEmpty, "declined navigation never falls back into a new app")
        }
        if passed { print("[MappingEngine.douyinNavigationSelfCheck] all scenarios passed") }
        return passed
    }

    /// M3 分流快照 + TapEngine 判定的纯逻辑自测（同步 dispatch + 虚拟时钟）。
    static func tapRouteSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.tapRouteSelfCheck] FAIL: \(msg)") }
        }

        // 配置：up/down/left 纯原生（up 带 layers 仍算纯原生——层由 effectiveLayer 把关）；
        // right 配了 double → 非纯原生；ok hold=瞬时层1；tv hold=锁定层2。
        func makeConfig() -> MappingConfig {
            var cfg = MappingConfig()
            cfg.settings.holdMs = 100
            cfg.settings.doubleMs = 80
            cfg.profiles["global"] = [
                "up":    KeyBinding(tap: .keyStroke(key: "up_arrow", mods: []),
                                    layers: ["1": .system("volume_up")]),
                "down":  KeyBinding(tap: .keyStroke(key: "down_arrow", mods: [])),
                "left":  KeyBinding(tap: .keyStroke(key: "left_arrow", mods: [])),
                "right": KeyBinding(tap: .keyStroke(key: "right_arrow", mods: []),
                                    double: .system("play_pause")),
                "ok":    KeyBinding(tap: .keyStroke(key: "return", mods: []),
                                    hold: .layerMomentary(1),
                                    gesture: ["up": .system("mission_control")]),
                "tv":    KeyBinding(hold: .layerToggle(2)),
            ]
            cfg.profiles["com.example.app"] = [
                "down": KeyBinding(tap: .keyStroke(key: "down_arrow", mods: []),
                                   hold: .system("mute")),   // overlay 里 down 带 hold → 非纯原生
            ]
            return cfg
        }

        let clock = ManualClock()
        let engine = MappingEngine(config: makeConfig(),
                                   runner: RecordingRunner(),
                                   delegate: nil,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) })
        func down(_ k: RemoteKey) { engine.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ k: RemoteKey)   { engine.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) 初始快照：基础文字输入态四方向全部强制原生，Profile 的 double/hold 不接管。
        var r = engine.tapRoute
        expect(r.effectiveLayer == 0 && !r.okDown, "1 initial layer/ok")
        expect(r.nativeDirections == [.up, .down, .left, .right], "1 all directions native in text mode")

        // 2) 判定：纯原生方向 → 改写放行（含 autorepeat 也由 TapEngine 按压记录跟随）。
        expect(KeyRemapper.directionVerdict(key: .up, isRepeat: false, route: r) == .rewrite(126),
               "2 up → rewrite(126)")
        expect(KeyRemapper.directionVerdict(key: .right, isRepeat: false, route: r) == .rewrite(124),
               "2 right profile double ignored in text mode")
        expect(KeyRemapper.directionVerdict(key: .right, isRepeat: true, route: r) == .rewrite(124),
               "2 right autorepeat remains native")
        expect(KeyRemapper.directionVerdict(key: .ok, isRepeat: false, route: r) == nil,
               "2 非方向键 → nil")

        // 3) ok 物理按下 → 快照 okDown，方向键走引擎（手势窗口）；松开还原。
        down(.ok)
        r = engine.tapRoute
        expect(r.okDown, "3 okDown after ok down")
        expect(KeyRemapper.directionVerdict(key: .up, isRepeat: false, route: r) == .engine,
               "3 up under ok → engine")
        up(.ok); clock.advance(200)
        expect(!engine.tapRoute.okDown, "3 okDown cleared after ok up")

        // 4) ok 长按进瞬时层1 → 快照层1；松开回落层0。
        down(.ok); clock.advance(100)
        r = engine.tapRoute
        expect(r.effectiveLayer == 1, "4 momentary layer in snapshot")
        expect(KeyRemapper.directionVerdict(key: .up, isRepeat: false, route: r) == .engine,
               "4 layered up → engine")
        up(.ok)
        expect(engine.tapRoute.effectiveLayer == 0, "4 layer back to 0")

        // 5) tv 长按锁定层2 → 快照层2；再长按解锁。
        down(.tv); clock.advance(100); up(.tv)
        expect(engine.tapRoute.effectiveLayer == 2, "5 locked layer in snapshot")
        down(.tv); clock.advance(100); up(.tv)
        expect(engine.tapRoute.effectiveLayer == 0, "5 unlocked")

        // 6) setActiveProfile overlay：基础文字输入态仍保护四方向。
        engine.setActiveProfile("com.example.app")
        expect(engine.tapRoute.nativeDirections == [.up, .down, .left, .right], "6 overlay cannot capture arrows")
        engine.setActiveProfile(nil)
        expect(engine.tapRoute.nativeDirections == [.up, .down, .left, .right], "6 global arrows remain native")

        // 7) setConfig 热加载：即使 up 增加 hold，基础态仍不能接管。
        var cfg2 = makeConfig()
        cfg2.profiles["global"]?["up"]?.hold = .system("mute")
        engine.setConfig(cfg2)
        expect(engine.tapRoute.nativeDirections == [.up, .down, .left, .right], "7 config cannot capture base arrows")

        if ok { print("[MappingEngine.tapRouteSelfCheck] all scenarios passed") }
        return ok
    }

    /// M5 v2 uiCapture 路由纯逻辑自测：浮层打开时事件全部转交 handler、快照置位、
    /// 方向键分流判定改吞给引擎；关闭后恢复正常分发。
    static func uiCaptureSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.uiCaptureSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let engine = MappingEngine(config: makeTestConfig(),
                                   runner: runner,
                                   delegate: nil,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) },
                                   mainDispatch: { $0() })
        func down(_ k: RemoteKey) { engine.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ k: RemoteKey)   { engine.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) 初始：uiCapture=false，正常分发。
        expect(!engine.tapRoute.uiCapture, "1 初始 uiCapture=false")
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "1 捕获前正常 tap")
        runner.actions.removeAll()

        // 2) 打开浮层：快照置位，事件全部喂 handler，不再走动作分发。
        var captured: [String] = []
        engine.setOverlayCapture { ev in captured.append("\(ev.key.rawValue)\(ev.isDown ? "↓" : "↑")") }
        expect(engine.tapRoute.uiCapture, "2 捕获态快照置位")
        down(.left); up(.left); down(.ok); up(.ok); down(.menu); up(.menu)
        clock.advance(500)
        expect(runner.actions.isEmpty, "2 捕获期间无动作分发")
        expect(captured == ["left↓", "left↑", "ok↓", "ok↑", "menu↓", "menu↑"], "2 事件全量转交浮层")

        // 3) 捕获态下方向键分流判定：必须吞给引擎（不能原生放行），autorepeat 吞弃。
        let r = engine.tapRoute
        expect(KeyRemapper.directionVerdict(key: .up, isRepeat: false, route: r) == .engine,
               "3 捕获态方向键 → engine")
        expect(KeyRemapper.directionVerdict(key: .up, isRepeat: true, route: r) == .drop,
               "3 捕获态 autorepeat → drop")

        // 4) 关闭浮层：恢复正常分发，快照复位。
        engine.setOverlayCapture(nil)
        expect(!engine.tapRoute.uiCapture, "4 关闭后快照复位")
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "4 关闭后恢复分发")

        if ok { print("[MappingEngine.uiCaptureSelfCheck] passed") }
        return ok
    }

    /// resetInputState 加固自测：瞬时层回落、OK 物理态清除、在途定时器作废、孤儿 keyUp 无副作用。
    /// 基础态 per-app 覆盖的端到端自测：用【真实默认配置】（含飞书预设）走完
    /// setActiveProfile → 按 OK → 产出动作 的完整链路，钉死用户的实际场景。
    /// 单独成一条是因为 makeTestConfig 是简化配置，测不到预设与引擎规则的接缝。
    static func baseOverrideSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.baseOverrideSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let engine = MappingEngine(config: defaultConfig(),
                                   runner: runner,
                                   delegate: nil,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) })
        func tapOK() {
            engine.handle(ButtonEvent(key: .ok, isDown: true, timeNs: 0))
            clock.advance(10)
            engine.handle(ButtonEvent(key: .ok, isDown: false, timeNs: 0))
        }
        // 飞书：OK = ⌘Return（飞书设置为「⌘+Enter 发送」时才发得出去）。
        engine.setActiveProfile("com.electron.lark")
        tapOK()
        expect(runner.actions == [.keyStroke(key: "return", mods: ["left_cmd"])],
               "飞书 OK 产出 ⌘Return，实得 \(runner.actions)")
        // 切走后立刻回到基础语义，不残留上一个 App 的覆盖。
        runner.actions.removeAll()
        engine.setActiveProfile("com.apple.TextEdit")
        tapOK()
        expect(runner.actions == [.keyStroke(key: "return", mods: [])],
               "切走后 OK 回到普通 Return，实得 \(runner.actions)")
        return ok
    }

    /// 返回键覆盖只作用于显式选择的 App，并在模式超时后继续保持取消语义。
    static func backOverrideSelfCheck() -> Bool {
        let clock = ManualClock()
        let runner = RecordingRunner()
        var config = makeTestConfig()
        config.profiles["global"]?["back"]?.overrideBase = true
        config.profiles["com.example.old"] = [
            "back": KeyBinding(tap: .keyStroke(key: "escape", mods: []))
        ]
        config.profiles["com.openai.codex"] = [
            "back": KeyBinding(tap: .keyStroke(key: "escape", mods: []), overrideBase: true),
            "tv": KeyBinding(tap: .layerToggle(2))
        ]
        let engine = MappingEngine(config: config, runner: runner, delegate: nil,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) })
        func press(_ key: RemoteKey, duration: Int = 10) {
            engine.handle(ButtonEvent(key: key, isDown: true, timeNs: 0))
            clock.advance(duration)
            engine.handle(ButtonEvent(key: key, isDown: false, timeNs: 0))
        }
        func expect(_ action: Action) -> Bool {
            let matches = runner.actions == [action]
            runner.actions.removeAll()
            return matches
        }
        engine.setActiveProfile("com.example.old")
        press(.back)
        guard expect(.keyStroke(key: "delete", mods: [])) else { return false }
        engine.setActiveProfile("com.openai.codex")
        press(.back)
        guard expect(.keyStroke(key: "escape", mods: [])) else { return false }
        press(.back, duration: 110)
        guard runner.actions.isEmpty else { return false }
        press(.tv)
        clock.advance(21_000)
        press(.back)
        guard engine.tapRoute.effectiveLayer == 0,
              expect(.keyStroke(key: "escape", mods: [])) else { return false }
        engine.setActiveProfile("com.apple.TextEdit")
        press(.back)
        return expect(.keyStroke(key: "delete", mods: []))
    }

    static func resetSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.resetSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let del = RecordingDelegate()
        let engine = MappingEngine(config: makeTestConfig(),
                                   runner: runner,
                                   delegate: del,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) })
        func down(_ k: RemoteKey) { engine.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ k: RemoteKey)   { engine.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) ok 长按进瞬时层1 → reset（模拟睡眠）→ 层回落 0、okDown 清除、快照刷新。
        down(.ok); clock.advance(100)
        expect(engine.tapRoute.effectiveLayer == 1 && engine.tapRoute.okDown, "1 hold 后层1+okDown")
        engine.resetInputState(reason: "test-sleep")
        expect(engine.tapRoute.effectiveLayer == 0 && !engine.tapRoute.okDown, "1 reset 后层0+okDown清除")
        expect(del.layers == [1, 0], "1 reset 通知层回落")
        // 丢失的 keyUp 事后到达：无动作产出。
        up(.ok); clock.advance(300)
        expect(runner.actions.isEmpty, "1 reset 后孤儿 keyUp 无产出")

        // 2) 在途 hold 定时器被作废：tv 按下 → reset → 时间推进不触发 layerToggle。
        down(.tv)
        engine.resetInputState(reason: "test-cancel-hold")
        clock.advance(200)
        expect(del.layers == [1, 0], "2 reset 作废在途 hold 定时器")
        up(.tv); clock.advance(200)
        expect(runner.actions.isEmpty && del.layers == [1, 0], "2 作废后 up 亦无产出")

        // 3) reset 后正常按键流程不受影响。
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "3 reset 后受保护 Delete 正常 tap")

        if ok { print("[MappingEngine.resetSelfCheck] passed") }
        return ok
    }

    /// 全局逃生键自测（P2）：长按菜单 1.5s 在锁定层/浮层捕获态/基础层三种状态下的行为，
    /// 以及提前松开不触发。
    static func escapeHatchSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.escapeHatchSelfCheck] FAIL: \(msg)") }
        }
        func makeEngine() -> (MappingEngine, RecordingRunner, RecordingDelegate, ManualClock) {
            let clock = ManualClock()
            let runner = RecordingRunner()
            let del = RecordingDelegate()
            let engine = MappingEngine(config: makeTestConfig(),
                                       runner: runner,
                                       delegate: del,
                                       dispatch: { $0() },
                                       scheduleAfter: { ms, work in clock.schedule(ms, work) },
                                       mainDispatch: { $0() })
            return (engine, runner, del, clock)
        }
        func down(_ e: MappingEngine, _ k: RemoteKey) { e.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ e: MappingEngine, _ k: RemoteKey)   { e.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) 锁定层 2（tv 长按 toggle）→ 长按菜单 1.5s → 强制回层 0，菜单松开无产出。
        do {
            let (e, r, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)          // toggle → 层2
            expect(d.layers == [2], "1 先进锁定层2")
            down(e, .menu); c.advance(1500)
            expect(e.tapRoute.effectiveLayer == 0, "1 逃生后快照层0")
            expect(d.layers == [2, 0], "1 逃生通知 layerChanged(0)")
            up(e, .menu); c.advance(500)
            expect(r.actions.isEmpty, "1 逃生消费菜单按压，松开无产出")
        }

        // 2) 浮层捕获态 → 逃生清捕获 + UI 钩子被调 + 层通知补发（层本就 0）。
        do {
            let (e, _, d, c) = makeEngine()
            var hatchFired = 0
            e.onEscapeHatch = { hatchFired += 1 }
            e.setOverlayCapture { _ in }
            expect(e.tapRoute.uiCapture, "2 捕获态就绪")
            down(e, .menu); c.advance(1500)
            expect(!e.tapRoute.uiCapture, "2 逃生清除捕获态")
            expect(hatchFired == 1, "2 UI 关浮层钩子被调一次")
            expect(d.layers == [0], "2 层本为0仍补发 layerChanged(0)")
            up(e, .menu)
        }

        // 3) 提前松开（<1.5s）不触发逃生；锁定层保持。
        do {
            let (e, _, d, c) = makeEngine()
            down(e, .tv); c.advance(100); up(e, .tv)          // 层2
            down(e, .menu); c.advance(1000); up(e, .menu)
            c.advance(1000)                                   // 在途定时器到点但令牌已作废
            expect(d.layers == [2], "3 提前松开不逃生，层保持")
        }

        // 4) 瞬时层（OK 按住）期间逃生：层清零；OK 后续松开不再补层回落通知。
        do {
            let (e, _, d, c) = makeEngine()
            down(e, .ok); c.advance(100)                      // 瞬时层1
            expect(d.layers == [1], "4 瞬时层1就绪")
            down(e, .menu); c.advance(1500)
            expect(d.layers == [1, 0], "4 逃生清瞬时层")
            up(e, .menu); up(e, .ok); c.advance(500)
            expect(d.layers == [1, 0], "4 OK 松开无重复层通知")
        }

        if ok { print("[MappingEngine.escapeHatchSelfCheck] passed") }
        return ok
    }

    /// 暂停遥控自测：suspend 清层/丢事件/钩子单发幂等，resume 恢复正常分发。
    static func suspendSelfCheck() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ msg: String) {
            if !cond { ok = false; print("[MappingEngine.suspendSelfCheck] FAIL: \(msg)") }
        }
        let clock = ManualClock()
        let runner = RecordingRunner()
        let del = RecordingDelegate()
        let engine = MappingEngine(config: makeTestConfig(),
                                   runner: runner,
                                   delegate: del,
                                   dispatch: { $0() },
                                   scheduleAfter: { ms, work in clock.schedule(ms, work) },
                                   mainDispatch: { $0() })
        var hooks: [Bool] = []
        engine.onSuspendChanged = { hooks.append($0) }
        func down(_ k: RemoteKey) { engine.handle(ButtonEvent(key: k, isDown: true, timeNs: 0)) }
        func up(_ k: RemoteKey)   { engine.handle(ButtonEvent(key: k, isDown: false, timeNs: 0)) }

        // 1) 锁定层 2 时暂停：层回落 0、钩子收到 true。
        down(.tv); clock.advance(100); up(.tv)              // toggle → 层2
        expect(del.layers == [2], "1 先进层2")
        engine.setSuspended(true)
        expect(engine.isSuspended, "1 isSuspended=true")
        expect(del.layers == [2, 0], "1 暂停清层回0")
        expect(hooks == [true], "1 钩子收到 true")

        // 2) 暂停期间事件全部丢弃（含在途定时器不再产生动作）。
        down(.back); clock.advance(10); up(.back)
        down(.menu); clock.advance(2000); up(.menu)         // 逃生跟踪也不生效
        expect(runner.actions.isEmpty, "2 暂停期间无任何动作产出")

        // 3) 重复 suspend(true) 幂等：钩子不重发、无状态副作用。
        engine.setSuspended(true)
        expect(hooks == [true], "3 同值设置不重发钩子")

        // 4) 恢复：钩子收到 false，正常分发回来。
        engine.setSuspended(false)
        expect(!engine.isSuspended && hooks == [true, false], "4 恢复态与钩子")
        down(.back); clock.advance(10); up(.back)
        expect(runner.actions == [.keyStroke(key: "delete", mods: [])], "4 恢复后正常 tap")

        if ok { print("[MappingEngine.suspendSelfCheck] passed") }
        return ok
    }
}
