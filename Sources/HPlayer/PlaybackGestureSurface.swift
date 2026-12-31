import CoreHaptics
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// 滑动快进 / 进度条拖动速度档位（决定 CoreHaptics 刻度质感）
enum SeekHapticSpeed: Equatable {
    case slow
    case normal
    case fast
}

/// 触感轨迹模式：全屏横滑与细进度条采用不同的物理刻度步长
enum SeekHapticMode: Equatable {
    case pan
    case scrubber

    var stepPoints: Double {
        switch self {
        case .pan: return 10.0
        case .scrubber: return 8.0
        }
    }
}

/// 滑动快进 / 进度条拖动震动事件类型
enum SeekHapticEvent: Equatable {
    case begin
    case tick(speed: SeekHapticSpeed)
    case majorTick
    case origin
    case boundary
    case commit
    case cancelToggle(cancelled: Bool)
}

/// 滑动快进 / 进度条拖动触感节奏控制器：
/// - 优先按屏幕物理位移刻度（pan 10pt / scrubber 8pt）与迟滞锚点触发，任何片长和灵敏度下都紧密跟手、不抖动误触；
/// - 24ms 最短节流且被节流时不提前推进锚点，高速扫过时不会丢段，并按指速切换清脆锐度；
/// - 每 5 个刻度输出一次大刻度（majorTick），滑回起点输出一次原点凹槽（origin）；
/// - 滑到片头（0）或片尾边界触发一次厚重边界阻尼（boundary），停在边界不连震；
/// - 松手落点位移 >= 0.5s 时给一次扎实落定反馈（commit）。
struct SeekHapticTracker {
    enum Edge: Equatable { case none, start, end }

    static let minTickInterval: TimeInterval = 0.024
    static let majorTickStride = 5
    static let slowSpeedThreshold: Double = 140.0
    static let fastSpeedThreshold: Double = 480.0
    static let commitThresholdSeconds: Double = 0.5

    let mode: SeekHapticMode

    private(set) var lastTickTime: Double = 0
    private(set) var lastTickUptime: TimeInterval = -.infinity
    private(set) var hitEdge: Edge = .none
    private(set) var startTime: Double = 0
    private(set) var isActive = false

    private(set) var startPositionPt: Double?
    private(set) var lastAnchorPt: Double?
    private(set) var lastPositionPt: Double?
    private(set) var lastSampleUptime: TimeInterval = -.infinity
    private(set) var smoothedVelocityPtPerSec: Double = 0
    private(set) var ticksSinceBegin: Int = 0
    private(set) var leftOrigin: Bool = false

    init(mode: SeekHapticMode = .pan) {
        self.mode = mode
    }

    static func stepSeconds(for duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 10.0 }
        if duration <= 30 { return 1.0 }
        if duration <= 180 { return 3.0 }
        if duration <= 900 { return 5.0 }
        return 10.0
    }

    static func speedClass(for velocityPtPerSec: Double) -> SeekHapticSpeed {
        if velocityPtPerSec < slowSpeedThreshold { return .slow }
        if velocityPtPerSec < fastSpeedThreshold { return .normal }
        return .fast
    }

    mutating func begin(
        at time: Double,
        duration: Double,
        positionPt: Double? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> SeekHapticEvent {
        startTime = time
        lastTickTime = time
        lastTickUptime = now
        hitEdge = .none
        isActive = true
        startPositionPt = positionPt
        lastAnchorPt = positionPt
        lastPositionPt = positionPt
        lastSampleUptime = now
        smoothedVelocityPtPerSec = 0
        ticksSinceBegin = 0
        leftOrigin = false
        return .begin
    }

    mutating func update(
        target: Double,
        duration: Double,
        upperBound: Double? = nil,
        positionPt: Double? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> SeekHapticEvent? {
        guard isActive, duration > 0, target.isFinite else { return nil }
        let maxBound = upperBound.map { min(max($0, 0), duration) } ?? duration
        let clamped = min(max(target, 0), maxBound)

        if let posPt = positionPt {
            if let prevPt = lastPositionPt {
                let dt = now - lastSampleUptime
                if dt > 0.001 {
                    let instant = abs(posPt - prevPt) / dt
                    smoothedVelocityPtPerSec = smoothedVelocityPtPerSec == 0
                        ? instant
                        : smoothedVelocityPtPerSec * 0.45 + instant * 0.55
                }
            }
            lastPositionPt = posPt
            lastSampleUptime = now
        }

        let edge: Edge
        if clamped <= 0.05 {
            edge = .start
        } else if clamped >= max(0, maxBound - 0.5) {
            edge = .end
        } else {
            edge = .none
        }

        if edge != .none {
            lastAnchorPt = positionPt
            lastTickTime = clamped
            if hitEdge != edge {
                hitEdge = edge
                lastTickUptime = now
                return .boundary
            }
            return nil
        }
        hitEdge = .none

        if let posPt = positionPt {
            if lastAnchorPt == nil {
                startPositionPt = posPt
                lastAnchorPt = posPt
            }
            let anchorPt = lastAnchorPt!
            let originPt = startPositionPt ?? 0
            let distFromOrigin = abs(posPt - originPt)
            if !leftOrigin && distFromOrigin >= mode.stepPoints * 1.6 {
                leftOrigin = true
            }
            if leftOrigin {
                let prevOffset = anchorPt - originPt
                let currOffset = posPt - originPt
                if distFromOrigin <= mode.stepPoints * 0.45 || (prevOffset * currOffset < 0) {
                    leftOrigin = false
                    lastAnchorPt = posPt
                    lastTickTime = clamped
                    ticksSinceBegin = 0
                    lastTickUptime = now
                    return .origin
                }
            }
            guard abs(posPt - anchorPt) >= mode.stepPoints else { return nil }
            guard now - lastTickUptime >= Self.minTickInterval else { return nil }
            lastAnchorPt = posPt
            lastTickTime = clamped
            lastTickUptime = now
            ticksSinceBegin += 1
            return ticksSinceBegin % Self.majorTickStride == 0
                ? .majorTick
                : .tick(speed: Self.speedClass(for: smoothedVelocityPtPerSec))
        } else {
            let step = Self.stepSeconds(for: duration)
            if !leftOrigin && abs(clamped - startTime) >= step * 1.6 {
                leftOrigin = true
            }
            if leftOrigin {
                let prevOff = lastTickTime - startTime
                let currOff = clamped - startTime
                if abs(clamped - startTime) <= step * 0.45 || (prevOff * currOff < 0) {
                    leftOrigin = false
                    lastTickTime = clamped
                    ticksSinceBegin = 0
                    lastTickUptime = now
                    return .origin
                }
            }
            guard abs(clamped - lastTickTime) >= step else { return nil }
            guard now - lastTickUptime >= Self.minTickInterval else { return nil }
            lastTickTime = clamped
            lastTickUptime = now
            ticksSinceBegin += 1
            return ticksSinceBegin % Self.majorTickStride == 0
                ? .majorTick
                : .tick(speed: .normal)
        }
    }

    mutating func end(finalTarget: Double?) -> SeekHapticEvent? {
        defer { reset() }
        guard isActive, let finalTarget, abs(finalTarget - startTime) >= Self.commitThresholdSeconds else { return nil }
        return .commit
    }

    mutating func reset() {
        isActive = false
        lastTickTime = 0
        hitEdge = .none
        startPositionPt = nil
        lastAnchorPt = nil
        lastPositionPt = nil
        lastSampleUptime = -.infinity
        smoothedVelocityPtPerSec = 0
        ticksSinceBegin = 0
        leftOrigin = false
    }
}

/// 播放器滑动 / 进度条拖动触感反馈：
/// 优先使用独立 `CHHapticEngine`（`playsHapticsOnly = true`，不干扰 mpv 音频会话）与预编译 `CHHapticPatternPlayer`；
/// 在不支持 CoreHaptics 的设备或引擎恢复窗口期自动降级到预热 UIKit 刚性冲击反馈，确保零漏震。
@MainActor
enum PlayerHaptics {
    private enum PatternKey: CaseIterable, Hashable {
        case begin
        case tickSlow
        case tickNormal
        case tickFast
        case majorTick
        case origin
        case boundary
        case commit
        case cancelEnter
        case cancelExit
        case tap
    }

    private static var engine: CHHapticEngine?
    private static var engineStarted = false
    private static var engineStarting = false
    private static var players: [PatternKey: CHHapticPatternPlayer] = [:]

    private static let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    private static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private static let heavyImpact = UIImpactFeedbackGenerator(style: .heavy)

    static func warmUp() {
        prepareFallbackGenerators()
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        ensureEngine()
        if let engine {
            buildPlayersIfNeeded(on: engine)
        }
    }

    static func prepareForSeek() {
        warmUp()
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics, let engine else { return }
        guard !engineStarted && !engineStarting else { return }
        engineStarting = true
        // 异步预热 CoreHaptics 引擎，避免自动休眠唤醒时在手势 .began 阻塞主线程
        engine.start { error in
            Task { @MainActor in
                engineStarting = false
                if error == nil {
                    engineStarted = true
                    if let current = Self.engine {
                        buildPlayersIfNeeded(on: current)
                    }
                } else {
                    engineStarted = false
                }
            }
        }
    }

    static func cooldown() {
        engineStarted = false
        engineStarting = false
        engine?.stop(completionHandler: nil)
    }

    static func fire(_ event: SeekHapticEvent?) {
        guard let event else { return }
        let key = patternKey(for: event)
        if playCoreHaptic(key) {
            return
        }
        fireFallback(for: event)
    }

    static func tap() {
        if playCoreHaptic(.tap) {
            return
        }
        rigidImpact.impactOccurred(intensity: 0.78)
        rigidImpact.prepare()
    }

    // MARK: CoreHaptics 管理

    private static func ensureEngine() {
        guard engine == nil else { return }
        do {
            let created = try CHHapticEngine()
            // 必须在 start() 前设置，避免与 mpv 音频会话争抢或触发闪避
            created.playsHapticsOnly = true
            created.isAutoShutdownEnabled = true
            created.stoppedHandler = { _ in
                Task { @MainActor in
                    engineStarted = false
                    engineStarting = false
                }
            }
            created.resetHandler = {
                Task { @MainActor in
                    engineStarted = false
                    engineStarting = false
                    players.removeAll()
                    prepareForSeek()
                }
            }
            engine = created
        } catch {
            engine = nil
            engineStarted = false
            engineStarting = false
        }
    }

    private static func buildPlayersIfNeeded(on engine: CHHapticEngine) {
        guard players.count < PatternKey.allCases.count else { return }
        for key in PatternKey.allCases where players[key] == nil {
            guard let pattern = makePattern(for: key),
                  let player = try? engine.makePlayer(with: pattern) else { continue }
            players[key] = player
        }
    }

    private static func playCoreHaptic(_ key: PatternKey) -> Bool {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return false }
        ensureEngine()
        guard let engine else { return false }
        if !engineStarted {
            prepareForSeek()
            return false
        }
        buildPlayersIfNeeded(on: engine)
        guard let player = players[key] else { return false }
        do {
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            engineStarted = false
            engineStarting = false
            players.removeAll()
            return false
        }
    }

    private static func patternKey(for event: SeekHapticEvent) -> PatternKey {
        switch event {
        case .begin: return .begin
        case .tick(let speed):
            switch speed {
            case .slow: return .tickSlow
            case .normal: return .tickNormal
            case .fast: return .tickFast
            }
        case .majorTick: return .majorTick
        case .origin: return .origin
        case .boundary: return .boundary
        case .commit: return .commit
        case .cancelToggle(let cancelled): return cancelled ? .cancelEnter : .cancelExit
        }
    }

    private static func makePattern(for key: PatternKey) -> CHHapticPattern? {
        let events: [CHHapticEvent]
        switch key {
        case .begin:
            events = [transientEvent(intensity: 0.85, sharpness: 0.82)]
        case .tickSlow:
            events = [transientEvent(intensity: 0.68, sharpness: 0.84)]
        case .tickNormal:
            events = [transientEvent(intensity: 0.82, sharpness: 0.90)]
        case .tickFast:
            events = [transientEvent(intensity: 0.76, sharpness: 0.98)]
        case .majorTick:
            events = [transientEvent(intensity: 0.96, sharpness: 0.60)]
        case .origin:
            events = [transientEvent(intensity: 0.98, sharpness: 0.50)]
        case .boundary:
            events = [
                transientEvent(time: 0, intensity: 1.0, sharpness: 0.42),
                transientEvent(time: 0.028, intensity: 0.58, sharpness: 0.22),
            ]
        case .commit:
            events = [transientEvent(intensity: 0.90, sharpness: 0.55)]
        case .cancelEnter:
            events = [
                transientEvent(time: 0, intensity: 0.90, sharpness: 0.34),
                transientEvent(time: 0.048, intensity: 0.68, sharpness: 0.22),
            ]
        case .cancelExit:
            events = [transientEvent(intensity: 0.78, sharpness: 0.86)]
        case .tap:
            events = [transientEvent(intensity: 0.78, sharpness: 0.82)]
        }
        return try? CHHapticPattern(events: events, parameters: [])
    }

    private static func transientEvent(time: TimeInterval = 0, intensity: Float, sharpness: Float) -> CHHapticEvent {
        CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ],
            relativeTime: time
        )
    }

    // MARK: UIKit 降级反馈

    private static func prepareFallbackGenerators() {
        rigidImpact.prepare()
        mediumImpact.prepare()
        heavyImpact.prepare()
    }

    private static func fireFallback(for event: SeekHapticEvent) {
        switch event {
        case .begin:
            rigidImpact.impactOccurred(intensity: 0.85)
            rigidImpact.prepare()
        case .tick(let speed):
            let intensity: CGFloat
            switch speed {
            case .slow: intensity = 0.68
            case .normal: intensity = 0.82
            case .fast: intensity = 0.76
            }
            rigidImpact.impactOccurred(intensity: intensity)
            rigidImpact.prepare()
        case .majorTick:
            mediumImpact.impactOccurred(intensity: 0.96)
            mediumImpact.prepare()
        case .origin:
            mediumImpact.impactOccurred(intensity: 1.0)
            mediumImpact.prepare()
        case .boundary:
            heavyImpact.impactOccurred(intensity: 1.0)
            heavyImpact.prepare()
        case .commit:
            mediumImpact.impactOccurred(intensity: 0.90)
            mediumImpact.prepare()
        case .cancelToggle(let cancelled):
            if cancelled {
                mediumImpact.impactOccurred(intensity: 0.92)
                mediumImpact.prepare()
            } else {
                rigidImpact.impactOccurred(intensity: 0.78)
                rigidImpact.prepare()
            }
        }
    }
}

struct PlaybackPanEvent: Equatable {
    let state: UIGestureRecognizer.State
    let translation: CGPoint
    let size: CGSize
    let drag: PlaybackPanDrag
}

struct PlaybackPanDrag: Equatable {
    enum Kind: Equatable {
        case seek
        case brightness
        case volume
    }

    let kind: Kind
    let base: CGPoint
}

struct PlaybackPanConfiguration {
    let isLandscape: Bool
    let horizontalSeekEnabled: Bool
    let verticalAction: PlaybackVerticalAxisAction
}

enum PlaybackPanAxis: Equatable {
    case horizontal
    case vertical
}

enum PlaybackPanDecision: Equatable {
    case undecided
    case lock(axis: PlaybackPanAxis, base: CGPoint)
    case reject
}

/// 播放器画布单指滑动的方向锁定与死区基准计算：
/// - 横滑阈值竖屏 8pt、横屏 10pt，竖滑阈值 12pt；
/// - 与水平夹角约 50° 以内优先判为横滑（`dx >= dy * 0.84`）；
/// - 横屏左右边缘起手采用更严格的横滑阈值（18pt / 45°），既防握持误触也不丢刻意从边缘向内滑的快进快退；
/// - 锁定基准偏移按死区上限截断，慢滑起手零跳变，快速轻甩也不会把整段位移吞成 0；
/// - 横屏的斜向起手可以继续累计位移，直到横向或竖向意图明确。
enum PlaybackPanResolver {
    static let horizontalLockDistance: CGFloat = 8
    static let landscapeHorizontalLockDistance: CGFloat = 10
    static let sideEdgeHorizontalLockDistance: CGFloat = 18
    static let verticalLockDistance: CGFloat = 12
    static let horizontalBias: CGFloat = 0.84
    static let sideEdgeHorizontalBias: CGFloat = 1.0
    static let landscapeVerticalBias: CGFloat = 1.30
    static let rejectCrossAxisDistance: CGFloat = 36

    static func deadzoneBase(_ delta: CGFloat, cap: CGFloat) -> CGFloat {
        guard delta != 0 else { return 0 }
        return copysign(min(abs(delta), cap), delta)
    }

    static func resolve(
        translation: CGPoint,
        horizontalAllowed: Bool,
        verticalAllowed: Bool,
        isEnded: Bool,
        horizontalThreshold: CGFloat = horizontalLockDistance,
        horizontalBias: CGFloat = horizontalBias,
        verticalBias: CGFloat = 0
    ) -> PlaybackPanDecision {
        guard horizontalAllowed || verticalAllowed else { return .reject }
        let dx = abs(translation.x)
        let dy = abs(translation.y)

        let horizontalLeaning = dx >= dy * horizontalBias
        if horizontalLeaning {
            guard dx >= horizontalThreshold else {
                return isEnded ? .reject : .undecided
            }
            if horizontalAllowed {
                let base = CGPoint(
                    x: deadzoneBase(translation.x, cap: horizontalThreshold),
                    y: translation.y
                )
                return .lock(axis: .horizontal, base: base)
            }
            // 横滑不可用（例如竖屏靠左右边缘起手），仅当明显是纯横滑时才放弃，避免误杀随后的竖滑调节
            if dx >= rejectCrossAxisDistance && dy < dx * 0.5 {
                return .reject
            }
            return isEnded ? .reject : .undecided
        } else {
            guard dy >= verticalLockDistance, dy >= dx * verticalBias else {
                return isEnded ? .reject : .undecided
            }
            if verticalAllowed {
                let base = CGPoint(
                    x: translation.x,
                    y: deadzoneBase(translation.y, cap: verticalLockDistance)
                )
                return .lock(axis: .vertical, base: base)
            }
            // 竖滑不可用（例如底边/顶边系统手势区、锁屏或关闭竖滑），仅当明确是陡峭竖滑时才放弃，
            // 起手轻微纵向抖动随后拉平为横滑时仍能顺利进入快进/快退
            if dy >= rejectCrossAxisDistance && dx < dy * 0.5 {
                return .reject
            }
            return isEnded ? .reject : .undecided
        }
    }
}

/// 从落点累计位移，确认可执行的方向后锁定本次拖动。
/// 轻触抬手后仍可立即跟进拖动，快速滑动也可在抬手时首次确认。
final class PlaybackPanGestureRecognizer: UIGestureRecognizer {
    var bezelSideWidth: CGFloat = PlaybackGestureSurface.sideEdgeZone
    var bezelVerticalHeight: CGFloat = PlaybackGestureSurface.systemEdgeZone
    /// 伪横屏（UIKit 容器旋转）时改用 view.bounds / touch.location(in: view) 判断边缘防误触
    var useViewBoundsForEdges: Bool = false
    var configurationAt: ((CGPoint, CGSize) -> PlaybackPanConfiguration?)?
    var onTouchDown: (() -> Void)?

    private(set) var trackedTouch: UITouch?
    private(set) var drag: PlaybackPanDrag?
    private var touchOriginInView: CGPoint?
    private var lastTrackedLocationInView: CGPoint?

    private var trackedTouchStartedInBezel = false
    private var startsAtSideEdge = false
    private var startsAtSystemEdge = false

    /// UIKit 可能先询问点按委托，再送达拖动的末帧。两边用同一个判定，且只看当前触点。
    var shouldBlockTap: Bool {
        if drag != nil { return true }
        guard state == .possible, let view else { return false }
        return eligibleDrag(in: view) != nil
    }

    static func isBezelEdge(pointInWindow: CGPoint, windowBounds: CGRect, sideWidth: CGFloat, verticalHeight: CGFloat) -> Bool {
        guard windowBounds.width > 0, windowBounds.height > 0 else { return false }
        let nearSide = sideWidth > 0 && (pointInWindow.x < sideWidth || pointInWindow.x > windowBounds.width - sideWidth)
        let nearVertical = verticalHeight > 0 && (pointInWindow.y < verticalHeight || pointInWindow.y > windowBounds.height - verticalHeight)
        return nearSide || nearVertical
    }

    func totalTranslation(in view: UIView) -> CGPoint {
        guard let origin = touchOriginInView, let current = currentTrackedLocation(in: view) else {
            return .zero
        }
        return CGPoint(x: current.x - origin.x, y: current.y - origin.y)
    }

    override func location(in view: UIView?) -> CGPoint {
        if let trackedTouch {
            return trackedTouch.location(in: view)
        }
        if let lastTrackedLocationInView {
            if let view, let ownView = self.view, view !== ownView {
                return ownView.convert(lastTrackedLocationInView, to: view)
            }
            return lastTrackedLocationInView
        }
        return super.location(in: view)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        onTouchDown?()

        // 已经在拖动过程中：忽略所有额外搭边或误触的新手指，保持当前拖动稳定不中断。
        if state == .began || state == .changed {
            for touch in touches {
                ignore(touch, for: event)
            }
            return
        }

        guard let view else { return }

        let incoming = Array(touches)
        let nonEdgeIncoming = incoming.filter { !isInBezelEdge($0, in: view) }

        if trackedTouch == nil {
            if nonEdgeIncoming.count == 1, let primary = nonEdgeIncoming.first {
                recordPrimaryTouch(primary, in: view)
                return
            }
            if nonEdgeIncoming.count >= 2 {
                // 主画面区双指同时落下：立即让位给双指捏合手势。
                clearTrackedTouch()
                state = .failed
                return
            }
            // 全部落在边缘区：单指暂记为主触点（允许从边缘向内主动滑动），多指则仅静默记为边缘握持触点。
            if incoming.count == 1, let primary = incoming.first {
                recordPrimaryTouch(primary, in: view)
            }
            return
        }

        if let existing = trackedTouch {
            let existingIsBezel = trackedTouchStartedInBezel || isInBezelEdge(existing, in: view)
            if existingIsBezel && isNearlyStationary(existing, in: view) {
                if nonEdgeIncoming.count == 1, let primary = nonEdgeIncoming.first {
                    // 边缘搭边触点还在屏幕上时，主画面区落入单指：无缝切换追踪主画面区触点。
                    recordPrimaryTouch(primary, in: view)
                    return
                }
                if nonEdgeIncoming.count >= 2 {
                    clearTrackedTouch()
                    state = .failed
                    return
                }
                return
            }

            if !nonEdgeIncoming.isEmpty {
                // 主画面区出现第二根手指：让位给双指捏合。
                clearTrackedTouch()
                state = .failed
                return
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let trackedTouch, let view, touches.contains(trackedTouch) else { return }
        lastTrackedLocationInView = trackedTouch.location(in: view)

        if state == .began || state == .changed {
            state = .changed
            return
        }

        guard state == .possible else { return }
        if let resolvedDrag = eligibleDrag(in: view) {
            drag = resolvedDrag
            state = .began
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let trackedTouch, touches.contains(trackedTouch) else { return }
        if let view {
            lastTrackedLocationInView = trackedTouch.location(in: view)
        }

        if state == .began || state == .changed {
            state = .ended
            return
        }

        if state == .possible {
            if let view, let resolvedDrag = eligibleDrag(in: view) {
                // 快速单帧轻甩：touchesMoved 尚未来得及跨越阈值但抬手已明确滑动，直接按完整拖动提交。
                drag = resolvedDrag
                state = .ended
                return
            }
            // 未达到拖动阈值（单击/轻触）：仅清理触点并保持 `.possible`，
            // 确保在双击等待窗口（~350ms）内紧接着起手滑动也能立即识别。
            clearTrackedTouch()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        guard let trackedTouch, touches.contains(trackedTouch) else { return }
        if let view {
            lastTrackedLocationInView = trackedTouch.location(in: view)
        }

        if state == .began || state == .changed {
            state = .cancelled
        } else {
            clearTrackedTouch()
        }
    }

    override func reset() {
        super.reset()
        clearTrackedTouch()
        drag = nil
    }

    private func currentTrackedLocation(in view: UIView) -> CGPoint? {
        if let trackedTouch {
            return trackedTouch.location(in: view)
        }
        return lastTrackedLocationInView
    }

    private func eligibleDrag(in view: UIView) -> PlaybackPanDrag? {
        guard let origin = touchOriginInView, let configuration = configurationAt?(origin, view.bounds.size) else {
            return nil
        }
        let landscapeSideEdge = configuration.isLandscape && startsAtSideEdge
        let horizontalThreshold: CGFloat
        if landscapeSideEdge {
            horizontalThreshold = PlaybackPanResolver.sideEdgeHorizontalLockDistance
        } else {
            horizontalThreshold = configuration.isLandscape
                ? PlaybackPanResolver.landscapeHorizontalLockDistance
                : PlaybackPanResolver.horizontalLockDistance
        }
        let decision = PlaybackPanResolver.resolve(
            translation: totalTranslation(in: view),
            horizontalAllowed: configuration.horizontalSeekEnabled && (configuration.isLandscape || !startsAtSideEdge),
            verticalAllowed: !startsAtSystemEdge && configuration.verticalAction != .off,
            isEnded: false,
            horizontalThreshold: horizontalThreshold,
            horizontalBias: landscapeSideEdge ? PlaybackPanResolver.sideEdgeHorizontalBias : PlaybackPanResolver.horizontalBias,
            verticalBias: configuration.isLandscape ? PlaybackPanResolver.landscapeVerticalBias : 0
        )
        guard case .lock(let axis, let base) = decision else { return nil }
        switch axis {
        case .horizontal:
            return PlaybackPanDrag(kind: .seek, base: base)
        case .vertical:
            switch configuration.verticalAction {
            case .brightness: return PlaybackPanDrag(kind: .brightness, base: base)
            case .volume: return PlaybackPanDrag(kind: .volume, base: base)
            case .off: return nil
            }
        }
    }

    private func recordPrimaryTouch(_ touch: UITouch, in view: UIView) {
        trackedTouch = touch
        trackedTouchStartedInBezel = isInBezelEdge(touch, in: view)
        let pointInView = touch.location(in: view)
        touchOriginInView = pointInView
        lastTrackedLocationInView = pointInView
        if useViewBoundsForEdges {
            let bounds = view.bounds
            startsAtSideEdge = abs(pointInView.x - bounds.midX) > bounds.width / 2 - PlaybackGestureSurface.sideEdgeZone
            startsAtSystemEdge = abs(pointInView.y - bounds.midY) > bounds.height / 2 - PlaybackGestureSurface.systemEdgeZone
        } else if let window = view.window {
            let start = touch.location(in: window)
            startsAtSideEdge = abs(start.x - window.bounds.midX) > window.bounds.width / 2 - PlaybackGestureSurface.sideEdgeZone
            startsAtSystemEdge = abs(start.y - window.bounds.midY) > window.bounds.height / 2 - PlaybackGestureSurface.systemEdgeZone
        } else {
            startsAtSideEdge = false
            startsAtSystemEdge = false
        }
    }

    private func clearTrackedTouch() {
        trackedTouch = nil
        trackedTouchStartedInBezel = false
        touchOriginInView = nil
        lastTrackedLocationInView = nil
    }

    private func isInBezelEdge(_ touch: UITouch, in view: UIView) -> Bool {
        if useViewBoundsForEdges {
            return Self.isBezelEdge(
                pointInWindow: touch.location(in: view),
                windowBounds: view.bounds,
                sideWidth: bezelSideWidth,
                verticalHeight: bezelVerticalHeight
            )
        }
        guard let window = view.window else { return false }
        return Self.isBezelEdge(
            pointInWindow: touch.location(in: window),
            windowBounds: window.bounds,
            sideWidth: bezelSideWidth,
            verticalHeight: bezelVerticalHeight
        )
    }

    private func isNearlyStationary(_ touch: UITouch, in view: UIView) -> Bool {
        guard let origin = touchOriginInView else { return true }
        let current = touch.location(in: view)
        return hypot(current.x - origin.x, current.y - origin.y) < 18
    }
}

struct PlaybackGestureSurface: UIViewRepresentable {
    var status: String
    /// 是否启用双击识别；关闭时 `doubleTap.isEnabled = false`，单击可零延迟立即响应。
    var doubleTapEnabled: Bool = true
    /// 是否启用长按识别
    var longPressEnabled: Bool = true
    /// 当前播放状态是否允许触发长按倍速（暂停且未锁定倍速时不拦截拖动）
    var canBeginLongPress: Bool = true
    /// 长按触发时长（秒），0.30s 手感更干脆
    var longPressDuration: TimeInterval = 0.30
    /// 是否允许长按与拖动同时识别（滑动转进度拖动时为 true；上滑锁定倍速/仅按住时为 false）
    var allowSimultaneousPanWithLongPress: Bool = true
    /// 是否启用双指捏合手势
    var pinchEnabled: Bool = false
    /// 伪横屏（UIKit 容器旋转）时改用 view.bounds / touch.location(in: view) 判断边缘防误触
    var useViewBoundsForEdges: Bool = false

    var onTap: () -> Void
    var onDoubleTap: () -> Void = {}
    /// 带落点与画布尺寸的双击回调；设置后优先于 `onDoubleTap`
    var onDoubleTapAt: ((CGPoint, CGSize) -> Void)? = nil
    var onBoost: (Bool) -> Void
    /// 长按期间手指移动回调（用于上滑锁定倍速等附加手势）
    var onLongPressDrag: ((UIGestureRecognizer.State, CGPoint, CGPoint, CGSize) -> Void)? = nil
    var panConfigurationAt: ((CGPoint, CGSize) -> PlaybackPanConfiguration?)? = nil
    var onPan: (PlaybackPanEvent) -> Void
    /// 双指捏合回调：(state, scale, velocity)
    var onPinch: ((UIGestureRecognizer.State, CGFloat, CGFloat) -> Void)? = nil

    /// 离屏幕上下边缘这么近起手的拖动，多半是系统手势（横屏时右上角下拉控制中心、底部上滑回桌面）
    static let systemEdgeZone: CGFloat = 44
    /// 离屏幕左右边缘这么近起手的横滑，多半是边缘手势或单手握持误触
    static let sideEdgeZone: CGFloat = 24
    /// 双指捏合在竖屏忽略左右极窄边框内的掌心搭边误触，避免把单指滑动劫持成捏合
    static let pinchBezelIgnoreZone: CGFloat = 16
    /// 横屏长按倍速忽略上下极窄边框内的握持误触，避免掌心搭边误触发倍速并阻断拖动
    static let longPressBezelVerticalZone: CGFloat = 24

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = pinchEnabled
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "playback.surface"
        view.accessibilityLabel = "播放画面"

        let pan = PlaybackPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.useViewBoundsForEdges = useViewBoundsForEdges
        pan.configurationAt = { [weak coordinator = context.coordinator] origin, size in
            coordinator?.parent.panConfigurationAt?(origin, size)
        }
        pan.onTouchDown = { PlayerHaptics.prepareForSeek() }
        // 长按倍速和拖动是否同时识别由偏好控制：
        // - 滑动转进度拖动：同时识别，长按后一滑立刻退出倍速并接管拖动；
        // - 上滑锁定倍速 / 仅按住：互斥，避免长按上滑被拖动抢走。
        pan.delegate = context.coordinator

        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress(_:)))
        longPress.minimumPressDuration = longPressDuration
        longPress.allowableMovement = 8
        longPress.isEnabled = longPressEnabled
        longPress.delegate = context.coordinator

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:)))
        pinch.isEnabled = pinchEnabled
        pinch.delegate = context.coordinator

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.isEnabled = doubleTapEnabled
        doubleTap.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap))
        tap.delegate = context.coordinator
        // 单击等待双击结果。拖动在这段时间仍独立识别，由 shouldBlockTap 排除同次触摸的点按。
        tap.require(toFail: doubleTap)
        tap.require(toFail: longPress)
        tap.require(toFail: pinch)

        context.coordinator.panRecognizer = pan
        context.coordinator.tapRecognizer = tap
        context.coordinator.doubleTapRecognizer = doubleTap
        context.coordinator.longPressRecognizer = longPress
        context.coordinator.pinchRecognizer = pinch

        [pan, longPress, pinch, doubleTap, tap].forEach(view.addGestureRecognizer)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        if view.accessibilityValue != status {
            view.accessibilityValue = status
        }
        if view.isMultipleTouchEnabled != pinchEnabled {
            view.isMultipleTouchEnabled = pinchEnabled
        }
        if let doubleTap = context.coordinator.doubleTapRecognizer, doubleTap.isEnabled != doubleTapEnabled {
            doubleTap.isEnabled = doubleTapEnabled
        }
        if let longPress = context.coordinator.longPressRecognizer {
            if longPress.isEnabled != longPressEnabled {
                longPress.isEnabled = longPressEnabled
            }
            if abs(longPress.minimumPressDuration - longPressDuration) > 0.001 {
                longPress.minimumPressDuration = longPressDuration
            }
        }
        if let pinch = context.coordinator.pinchRecognizer, pinch.isEnabled != pinchEnabled {
            pinch.isEnabled = pinchEnabled
        }
        if let pan = context.coordinator.panRecognizer, pan.useViewBoundsForEdges != useViewBoundsForEdges {
            pan.useViewBoundsForEdges = useViewBoundsForEdges
        }
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        // SwiftUI 正在销毁视图，手势取消回调不能再写入 @State。
        // 倍速由 PlaybackControlsView 在暂停或离开播放页时复位。
        view.gestureRecognizers?.forEach { recognizer in
            recognizer.removeTarget(coordinator, action: nil)
            view.removeGestureRecognizer(recognizer)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PlaybackGestureSurface
        weak var panRecognizer: PlaybackPanGestureRecognizer?
        weak var tapRecognizer: UITapGestureRecognizer?
        weak var doubleTapRecognizer: UITapGestureRecognizer?
        weak var longPressRecognizer: UILongPressGestureRecognizer?
        weak var pinchRecognizer: UIPinchGestureRecognizer?

        private var boostActive = false
        private var panBeganDelivered = false
        private var longPressOrigin = CGPoint.zero

        init(_ parent: PlaybackGestureSurface) { self.parent = parent }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === longPressRecognizer {
                guard parent.canBeginLongPress else { return false }
                if let panState = panRecognizer?.state, panState == .began || panState == .changed {
                    return false
                }
            }
            if gestureRecognizer === tapRecognizer || gestureRecognizer === doubleTapRecognizer {
                return panRecognizer?.shouldBlockTap != true
            }
            return true
        }

        func shouldReceiveTouch(
            for gestureRecognizer: UIGestureRecognizer,
            at pointInWindow: CGPoint,
            windowBounds: CGRect
        ) -> Bool {
            guard windowBounds.width >= 300, windowBounds.height > 0 else { return true }
            let isLandscape = windowBounds.width > windowBounds.height
            if gestureRecognizer === pinchRecognizer {
                // 横屏时让捏合忽略与拖动完全一致的整圈边框区（左右 24pt + 上下 44pt），
                // 防止横屏握持时掌心/指腹搭在底角或侧边把单指横滑劫持成无反应的隐形捏合。
                let sideWidth = isLandscape ? PlaybackGestureSurface.sideEdgeZone : PlaybackGestureSurface.pinchBezelIgnoreZone
                let verticalHeight: CGFloat = isLandscape ? PlaybackGestureSurface.systemEdgeZone : 0
                return !PlaybackPanGestureRecognizer.isBezelEdge(
                    pointInWindow: pointInWindow,
                    windowBounds: windowBounds,
                    sideWidth: sideWidth,
                    verticalHeight: verticalHeight
                )
            }
            if gestureRecognizer === longPressRecognizer, isLandscape {
                // 横屏时忽略极窄边框内的握持静止触点，避免误触发长按倍速并抢走后续拖动。
                return !PlaybackPanGestureRecognizer.isBezelEdge(
                    pointInWindow: pointInWindow,
                    windowBounds: windowBounds,
                    sideWidth: PlaybackGestureSurface.sideEdgeZone,
                    verticalHeight: PlaybackGestureSurface.longPressBezelVerticalZone
                )
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let view = gestureRecognizer.view else { return true }
            if parent.useViewBoundsForEdges {
                return shouldReceiveTouch(
                    for: gestureRecognizer,
                    at: touch.location(in: view),
                    windowBounds: view.bounds
                )
            }
            guard let window = view.window else { return true }
            return shouldReceiveTouch(
                for: gestureRecognizer,
                at: touch.location(in: window),
                windowBounds: window.bounds
            )
        }

        /// 仅在开启「滑动转进度拖动」时允许拖动和长按倍速同时识别；其余组合保持系统互斥
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard parent.allowSimultaneousPanWithLongPress else { return false }
            let pair = [gestureRecognizer, other]
            return pair.contains { $0 === panRecognizer } && pair.contains { $0 === longPressRecognizer }
        }

        @objc func tap() {
            parent.onTap()
        }

        @objc func doubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view else {
                parent.onDoubleTap()
                return
            }
            if let onDoubleTapAt = parent.onDoubleTapAt {
                onDoubleTapAt(recognizer.location(in: view), view.bounds.size)
            } else {
                parent.onDoubleTap()
            }
        }

        @objc func longPress(_ recognizer: UILongPressGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let location = recognizer.location(in: view)
            switch recognizer.state {
            case .began:
                longPressOrigin = location
                boostActive = true
                parent.onBoost(true)
                parent.onLongPressDrag?(.began, longPressOrigin, .zero, view.bounds.size)
            case .changed:
                guard boostActive else { return }
                let translation = CGPoint(x: location.x - longPressOrigin.x, y: location.y - longPressOrigin.y)
                parent.onLongPressDrag?(.changed, longPressOrigin, translation, view.bounds.size)
            case .ended, .cancelled, .failed:
                if boostActive {
                    let translation = CGPoint(x: location.x - longPressOrigin.x, y: location.y - longPressOrigin.y)
                    parent.onLongPressDrag?(recognizer.state, longPressOrigin, translation, view.bounds.size)
                    parent.onBoost(false)
                }
                boostActive = false
            default: break
            }
        }

        @objc func pan(_ recognizer: PlaybackPanGestureRecognizer) {
            guard let view = recognizer.view, let drag = recognizer.drag else { return }
            let state = recognizer.state
            let translation = recognizer.totalTranslation(in: view)
            let size = view.bounds.size

            if boostActive && (state == .began || state == .changed || state == .ended) {
                parent.onBoost(false)
                boostActive = false
            }
            if state == .ended && !panBeganDelivered {
                // 末帧才确认的快滑也需要先记录起点和当前播放状态。
                parent.onPan(PlaybackPanEvent(state: .began, translation: translation, size: size, drag: drag))
            }
            parent.onPan(PlaybackPanEvent(state: state, translation: translation, size: size, drag: drag))
            if state == .began {
                panBeganDelivered = true
            } else if state == .ended || state == .cancelled || state == .failed {
                panBeganDelivered = false
            }
        }

        @objc func pinch(_ recognizer: UIPinchGestureRecognizer) {
            if recognizer.state == .began, boostActive {
                parent.onBoost(false)
                boostActive = false
            }
            parent.onPinch?(recognizer.state, recognizer.scale, recognizer.velocity)
        }
    }
}
