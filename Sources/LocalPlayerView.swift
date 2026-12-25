import SwiftUI
import UIKit
import Observation
import AVFoundation
import MediaPlayer

/// 纵向拖动调的是亮度还是音量（首次判定后本次拖动不再切换）
private enum VerticalDragKind {
    case brightness
    case volume
}

/// 播放器状态。
/// 改用 @Observable（iOS 17+）代替 ObservableObject：SwiftUI 只刷新真正读取了变化字段的子视图；
/// 再配合 playback(snapshot:) 里的差异判断，暂停或字段没变时不会触发播放页重算。
@MainActor
@Observable
final class LocalSession: PlayerDelegate {
    var position: Double = 0
    var duration: Double = 0
    var paused = true
    var ready = false
    var error: String?
    var speedBytes: Double = 0
    var tracks: [MPVTrack] = []
    var ended = false
    var bufferPercent: Double = 0
    var buffering = false
    var format: String = ""
    var startupFraction: Double = 0
    var stageText: String = ""

    @ObservationIgnored weak var player: AetherPlayerViewController?
    @ObservationIgnored var scrubbing = false
    /// 自动跳过片尾：距结尾还有这么多秒时跳到结尾（0 = 关闭）
    @ObservationIgnored var skipOutroSeconds: Double = 0
    @ObservationIgnored private var didSkipOutro = false
    /// 本次播放是否已触发过跳过片尾（驱动播放页 HUD 提示）
    var outroSkipped = false

    func playbackReady(_ player: AetherPlayerViewController) {
        if !ready { ready = true }
        if error != nil { error = nil }
    }

    /// 只在字段真的变化时才写，避免每 0.5s 的 timer 触发无意义的 SwiftUI 刷新
    func playback(_ player: AetherPlayerViewController, snapshot: PlaybackSnapshot) {
        if snapshot.duration.isFinite, snapshot.duration > 0, abs(duration - snapshot.duration) > 0.05 {
            duration = snapshot.duration
        }
        if !scrubbing, snapshot.position.isFinite {
            let value = max(0, snapshot.position)
            if abs(position - value) > 0.01 { position = value }
        }
        if paused != snapshot.paused { paused = snapshot.paused }
        if buffering != snapshot.pausedForCache { buffering = snapshot.pausedForCache }
        let percent = snapshot.bufferPercent.isFinite ? snapshot.bufferPercent : 0
        if abs(bufferPercent - percent) > 0.05 { bufferPercent = percent }
        if format != snapshot.format { format = snapshot.format }
        if abs(startupFraction - snapshot.startupFraction) > 0.001 { startupFraction = snapshot.startupFraction }
        if stageText != snapshot.stageText { stageText = snapshot.stageText }
        let speed = snapshot.speedBytes.isFinite ? max(0, snapshot.speedBytes) : 0
        if abs(speedBytes - speed) > 1 { speedBytes = speed }
        // 自动跳过片尾：只触发一次，跳过去后由引擎走到结束触发自动连播/完成
        if !didSkipOutro, !scrubbing, skipOutroSeconds > 0,
           snapshot.duration.isFinite, snapshot.position.isFinite,
           snapshot.duration > skipOutroSeconds + 2,
           snapshot.position > 0,
           snapshot.position >= snapshot.duration - skipOutroSeconds {
            didSkipOutro = true
            outroSkipped = true
            player.seek(to: max(0, snapshot.duration - 0.25))
        }
    }

    func playback(_ player: AetherPlayerViewController, tracks: [MPVTrack]) {
        if self.tracks != tracks { self.tracks = tracks }
    }

    func playbackEnded(_ player: AetherPlayerViewController) {
        if !ended { ended = true }
    }

    func playback(_ player: AetherPlayerViewController, failed message: String) {
        if error != message { error = message }
        if ready { ready = false }
    }
}

struct PlayerSurfaceView: UIViewControllerRepresentable {
    let session: LocalSession
    let url: URL
    let userAgent: String
    let promptStart: Bool
    let vodSegmentSeconds: Double
    let hardware: Bool
    let subtitleScale: CGFloat

    func makeUIViewController(context: Context) -> AetherPlayerViewController {
        let controller = AetherPlayerViewController()
        controller.delegate = session
        controller.userAgent = userAgent
        controller.promptStart = promptStart
        controller.vodSegmentSeconds = vodSegmentSeconds
        controller.hardwareDecode = hardware
        controller.subtitleScale = subtitleScale
        controller.playUrl = url
        session.player = controller
        return controller
    }

    func updateUIViewController(_ controller: AetherPlayerViewController, context: Context) {
        session.player = controller
        controller.promptStart = promptStart
        controller.vodSegmentSeconds = vodSegmentSeconds
        controller.hardwareDecode = hardware
        controller.subtitleScale = subtitleScale
        if controller.loadedURL != url {
            controller.userAgent = userAgent
            controller.load(url)
        }
    }
}

struct LocalPlayerView: View {
    let title: String
    let url: URL
    let pickcode: String

    @Environment(\.dismiss) private var dismiss
    /// 播放列表桥接（可选）：只有从目录页 `BrowserList` 的 `fullScreenCover` 打开时才注入；
    /// 没有注入时（预览 / 其它入口）为 nil，播放页照常工作，只是不显示上一集 / 下一集控件。
    @Environment(PlaybackPlaylistBridge.self) private var playlist: PlaybackPlaylistBridge?
    @State private var session = LocalSession()

    @State private var resumed = false

    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var speed: Double = 1.0
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var pendingSeek: Double?
    @State private var pendingSeekTask: Task<Void, Never>?

    @State private var hudText: String?
    @State private var hudTask: Task<Void, Never>?
    @State private var dragBase: Double?
    @State private var dragTarget: Double?
    @State private var tapTask: Task<Void, Never>?
    @State private var boosting = false
    @State private var showTracks = false

    /// 睡眠定时器（关闭 / 15 / 30 / 45 / 60 分钟），入口在「播放选项」面板和顶部倒计时
    @State private var sleepTimer = SleepTimerController()

    /// 纵向手势（左半屏亮度 / 右半屏音量）本次拖动的状态
    @State private var verticalKind: VerticalDragKind?
    @State private var verticalBase: Double?

    /// 续播 seek 的目标位置；播到该位置之前不接受进度回写，避免把续播点冲成 0
    @State private var resumeSeekTarget: Double?
    /// 用户本次播放里是否主动往回拖过进度（允许覆盖更靠前的历史位置）
    @State private var userRewound = false

    @AppStorage("local.speed") private var savedSpeed: Double = 1.0
    @AppStorage("player.longPress") private var longPress = "speed2"
    @AppStorage("player.doubleTap") private var doubleTap = 10
    @AppStorage("player.dragSpan") private var dragSpan = 180
    @AppStorage("player.autoHide") private var autoHide = 4
    @AppStorage("player.resume") private var resumeEnabled = true
    @AppStorage("player.promptStart") private var promptStart = true
    @AppStorage("player.vodSegment") private var vodSegment = 2.0
    @AppStorage("player.hardware") private var hardware = true
    @AppStorage("player.subtitleScale") private var subtitleScale = 1.0
    @AppStorage("player.skipIntro") private var skipIntroSeconds = 0
    @AppStorage("player.skipOutro") private var skipOutroSeconds = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                PlayerSurfaceView(session: session,
                        url: url,
                        userAgent: API115.userAgent,
                        promptStart: promptStart,
                        vodSegmentSeconds: vodSegment,
                        hardware: hardware,
                        subtitleScale: subtitleScale)
                    .ignoresSafeArea()

                gestures(size: geo.size)

                if let hudText {
                    Text(hudText)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.6), in: Capsule())
                        .allowsHitTesting(false)
                }

            if !session.ready && session.error == nil {
                PlayerLoadingView(progress: session.startupFraction, stage: session.stageText)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            } else if session.buffering {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("缓冲中…")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.black.opacity(0.55), in: Capsule())
                .allowsHitTesting(false)
            }

            if let message = session.error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.yellow)
                    Text(message)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.85))
                    Button("用其他方式重试") {
                        session.error = nil
                        session.ready = false
                        session.player?.load(url)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(22)
                .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 16))
                .padding(30)
            }

                if showControls {
                    controls(size: geo.size)
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showTracks) {
            TrackPickerSheet(session: session, sleepTimer: sleepTimer)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            PlayerOrientation.allowAll()
            speed = savedSpeed
            session.skipOutroSeconds = Double(skipOutroSeconds)
            // 睡眠定时到点：暂停播放（随后 session.paused 变化会触发一次保存进度）
            let playerSession = session
            sleepTimer.onFire = { [weak playerSession] in
                playerSession?.player?.setPaused(true)
            }
            scheduleHide()
        }
        .onChange(of: speed) { _, value in
            savedSpeed = value
        }
        .onChange(of: session.ready) { _, ready in
            if ready, !resumed {
                resumed = true
                session.player?.setSpeed(speed)
                resumeIfNeeded()
            }
        }
        // 暂停时保存进度
        .onChange(of: session.paused) { _, paused in
            if paused { savePosition() }
        }
        // 播放结束：标记看完并清掉断点；同时把「真的播完了」告诉播放列表（自动下一集只看这个信号，
        // 不靠播放历史里的 completed 猜测——历史在距离结尾 30 秒时就会被标记看完，会提前切集）
        .onChange(of: session.ended) { _, ended in
            guard ended else { return }
            finishPlayback()
            _ = playlist?.notifyPlaybackEnded(pickcode: pickcode)
        }
        // 切集失败（父视图重新解析直链失败）：当前播放保持不动，这里给出可见提示
        .onChange(of: playlist?.lastFailure) { _, failure in
            guard let failure, !failure.isEmpty else { return }
            showControls = true
            showHUD(failure)
            scheduleHide()
        }
        // 睡眠定时到点：保存进度并提示
        .onChange(of: sleepTimer.fireCount) { _, _ in
            session.player?.setPaused(true)
            savePosition()
            showHUD("🌙 睡眠定时已到，已暂停播放")
        }
        .onChange(of: skipOutroSeconds) { _, value in
            session.skipOutroSeconds = Double(value)
        }
        .onChange(of: session.outroSkipped) { _, skipped in
            if skipped { showHUD("已跳过片尾") }
        }
        .task { await saveLoop() }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            savePosition()
            sleepTimer.cancel()
            sleepTimer.onFire = nil
            pendingSeekTask?.cancel()
            hideTask?.cancel()
            hudTask?.cancel()
            tapTask?.cancel()
            session.player?.stopPlayback()
            PlayerOrientation.apply(.portrait, force: PlayerOrientation.isLandscape)
        }
    }

    private func controls(size: CGSize) -> some View {
        VStack(spacing: 0) {
            PlayerTopBarView(session: session,
                             title: title,
                             sleepTimer: sleepTimer,
                             onClose: { closePlayer() },
                             onShowTracks: { showTracks = true })
            Spacer(minLength: 0)
            // 播放列表控件（上一集 / 下一集 / 自动下一集开关）：只在「从目录队列播放」时出现，
            // 播放历史单条播放（队列为空）不显示。按钮只发出请求，重新解析直链由 BrowserList 负责。
            if let playlist, playlist.isPlayingFromQueue {
                PlaylistTransportControls(bridge: playlist,
                                          onInteraction: { keepControlsVisible() })
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
            }
            PlayerBottomBarView(session: session,
                                pendingSeek: pendingSeek,
                                speed: speed,
                                onScrub: handleScrub,
                                onSelectSpeed: { value in
                                    speed = value
                                    session.player?.setSpeed(value)
                                },
                                onSeekBy: { delta in
                                    if delta < 0 { userRewound = true }
                                    session.player?.seek(by: delta)
                                },
                                onTogglePause: { session.player?.togglePause() },
                                onToggleOrientation: {
                                    // 按画面实际尺寸判断横竖屏，旋转动画期间界面方向还不一定是目标值
                                    PlayerOrientation.toggle(currentlyLandscape: size.width > size.height)
                                })
        }
        .foregroundStyle(.white)
    }

    private func handleScrub(_ begin: Bool, _ value: Double) {
        if begin {
            scrubbing = true
            session.scrubbing = true
            hideTask?.cancel()
            pendingSeekTask?.cancel()
        } else {
            scrubbing = false
            session.scrubbing = false
            // 主动往回拖 = 允许把历史位置改成更靠前的位置
            if value < session.position - 3 { userRewound = true }
            pendingSeek = value
            session.player?.seek(to: value)
            clearPendingWhenArrived(value)
            scheduleHide()
        }
    }

    /// 等播放位置追上拖动目标（或 4 秒超时）后清掉 pendingSeek。
    /// 用轮询而不是在 body 里 onChange(session.position)，避免每 0.5s 的位置更新让整个播放页失效。
    private func clearPendingWhenArrived(_ target: Double) {
        pendingSeekTask?.cancel()
        pendingSeekTask = Task {
            let deadline = Date().addingTimeInterval(4)
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                if abs(session.position - target) < 2 { break }
            }
            if Task.isCancelled { return }
            await MainActor.run {
                if let pending = pendingSeek, abs(pending - target) < 0.01 {
                    pendingSeek = nil
                }
            }
        }
    }

    private func closePlayer() {
        if PlayerOrientation.isLandscape {
            PlayerOrientation.apply(.portrait, force: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { dismiss() }
        } else {
            dismiss()
        }
    }

    private func gestures(size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { scheduleToggle() }
            .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { value in
                handleDoubleTap(value.location, size)
            })
            .simultaneousGesture(seekGesture(size))
            .simultaneousGesture(verticalGesture(size))
            .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 30) {
            } onPressingChanged: { pressing in
                guard longPress != "none" else { return }
                let boost: Double = longPress == "speed3" ? 3.0 : 2.0
                boosting = pressing
                session.player?.setSpeed(pressing ? boost : speed)
                if pressing { showHUD(String(format: "%g× 倍速", boost)) }
            }
    }

    private func seekGesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 22)
            .onChanged { value in
                guard session.duration > 1 else { return }
                if showControls, value.startLocation.y > size.height - 170 { return }
                if dragBase == nil {
                    guard abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                    dragBase = session.position
                    hideTask?.cancel()
                }
                guard let base = dragBase else { return }
                let delta = Double(value.translation.width / max(size.width, 1)) * Double(max(dragSpan, 30))
                let target = min(max(base + delta, 0), session.duration)
                dragTarget = target
                let deltaSeconds = Int(target - base)
                let sign = deltaSeconds >= 0 ? "+" : ""
                hudText = "\(sign)\(deltaSeconds)s  \(PlayerTime.text(target))"
            }
            .onEnded { _ in
                if let target = dragTarget {
                    if target < session.position - 3 { userRewound = true }
                    session.player?.seek(to: target)
                }
                dragBase = nil
                dragTarget = nil
                hudText = nil
                scheduleHide()
            }
    }

    /// 纵向拖动：左半屏上下拖 = 屏幕亮度，右半屏上下拖 = 系统音量。
    ///
    /// 与其它手势的避让：
    /// 1. 最小拖动距离 26pt，且纵向位移必须 > 横向位移 × 1.5 且 > 24pt 才接管（横向留给 seekGesture）；
    /// 2. 控制条显示时，底部 170pt（进度条 / 按钮区）与顶部 96pt（标题栏按钮区）不响应；
    /// 3. 长按倍速中（boosting）不响应；
    /// 4. 一次拖动只在开始时按起点判定一次左右半区，中途不切换；
    /// 5. 亮度 / 音量都不写入任何持久化存储，也不打印到日志。
    private func verticalGesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 26)
            .onChanged { value in
                guard !boosting else { return }
                if showControls {
                    if value.startLocation.y > size.height - 170 { return }
                    if value.startLocation.y < 96 { return }
                }
                if verticalKind == nil {
                    let translation = value.translation
                    guard abs(translation.height) > max(abs(translation.width) * 1.5, 24) else { return }
                    let kind: VerticalDragKind = value.startLocation.x < size.width / 2 ? .brightness : .volume
                    verticalKind = kind
                    hideTask?.cancel()
                    switch kind {
                    case .brightness:
                        verticalBase = Double(currentScreen?.brightness ?? 0.5)
                    case .volume:
                        verticalBase = SystemVolumeController.shared.current
                    }
                }
                guard let kind = verticalKind, let base = verticalBase else { return }
                // 竖直拖满 220pt 覆盖 0%...100%（上拖增大、下拖减小）
                let delta = Double(-value.translation.height / 220)
                let updated = min(max(base + delta, 0), 1)
                switch kind {
                case .brightness:
                    currentScreen?.brightness = CGFloat(updated)
                    hudText = "亮度 \(Int((updated * 100).rounded()))%"
                case .volume:
                    SystemVolumeController.shared.set(updated)
                    hudText = "音量 \(Int((updated * 100).rounded()))%"
                }
            }
            .onEnded { _ in
                guard verticalKind != nil else { return }
                verticalKind = nil
                verticalBase = nil
                if let text = hudText { showHUD(text) }
                scheduleHide()
            }
    }

    /// 当前活跃窗口所在的屏幕（调亮度用）
    private var currentScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.screen
    }

    private func scheduleToggle() {
        tapTask?.cancel()
        tapTask = Task {
            try? await Task.sleep(nanoseconds: 260_000_000)
            if Task.isCancelled { return }
            await MainActor.run { toggleControls() }
        }
    }

    private func handleDoubleTap(_ point: CGPoint, _ size: CGSize) {
        tapTask?.cancel()
        if point.x < size.width * 0.3 {
            userRewound = true
            session.player?.seek(by: -Double(doubleTap))
            showHUD("⏪ \(doubleTap) 秒")
        } else if point.x > size.width * 0.7 {
            session.player?.seek(by: Double(doubleTap))
            showHUD("⏩ \(doubleTap) 秒")
        } else {
            session.paused.toggle()
            session.player?.togglePause()
            showHUD(session.paused ? "▶ 播放" : "⏸ 暂停")
        }
    }

    private func showHUD(_ text: String) {
        hudTask?.cancel()
        hudText = text
        hudTask = Task {
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            if Task.isCancelled { return }
            await MainActor.run { hudText = nil }
        }
    }

    /// 续播：位置来自 PlaybackHistoryStore（历史记录与旧版 local.pos.<pickcode> 取较大值，已看完返回 0）
    private func resumeIfNeeded() {
        let saved = PlaybackHistoryStore.shared.resumePosition(for: pickcode)
        if resumeEnabled, saved > 10, session.duration > saved + 20 {
            resumeSeekTarget = saved
            session.player?.seek(to: saved)
            showHUD("从 \(PlayerTime.text(saved)) 继续播放")
            return
        }
        // 没有可续播的进度时，按设置自动跳过片头（续播优先，不重复跳片头）
        if skipIntroSeconds > 0, session.duration > Double(skipIntroSeconds) + 5 {
            let target = Double(skipIntroSeconds)
            resumeSeekTarget = target
            session.player?.seek(to: target)
            showHUD("已跳过片头 \(skipIntroSeconds) 秒")
        }
    }

    /// 保存播放进度：同时写本地播放历史与旧版 `local.pos.<pickcode>`。
    /// 暂停 / 退出 / 每 5 秒定时 / 播到结尾时调用。
    private func savePosition() {
        guard !pickcode.isEmpty else { return }
        let position = session.position
        let duration = session.duration
        guard position.isFinite, duration.isFinite else { return }

        // 续播 seek 还没生效时上报的位置是从 0 起算的，写进去会把续播点冲掉 → 先不写
        if let target = resumeSeekTarget {
            if userRewound || position >= target - 3 {
                resumeSeekTarget = nil
            } else {
                return
            }
        }

        guard position > 15 else { return }

        // 播到距离结尾 30 秒内：标记看完并清掉旧断点，下次从头播
        if duration > 0, position > duration - 30 {
            finishPlayback()
            return
        }

        PlaybackHistoryStore.shared.record(pickcode: pickcode,
                                           fileName: title,
                                           position: position,
                                           duration: duration,
                                           allowRewind: userRewound || !resumeEnabled)
    }

    /// 播放结束：历史标记「已看完」，旧断点清掉
    private func finishPlayback() {
        guard !pickcode.isEmpty else { return }
        PlaybackHistoryStore.shared.markCompleted(pickcode: pickcode,
                                                  fileName: title,
                                                  duration: session.duration)
        resumeSeekTarget = nil
    }

    private func saveLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { break }
            savePosition()
        }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.18)) {
            showControls.toggle()
        }
        if showControls { scheduleHide() }
    }

    /// 操作播放列表控件时重置自动隐藏计时，避免点到一半控制层消失
    private func keepControlsVisible() {
        if !showControls { showControls = true }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard autoHide > 0 else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(autoHide) * 1_000_000_000)
            if Task.isCancelled { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) { showControls = false }
            }
        }
    }
}

/// 顶部控制条：只读取网速 / HDR 格式 / 睡眠定时，位置 tick 不会让它重算
private struct PlayerTopBarView: View {
    let session: LocalSession
    let title: String
    let sleepTimer: SleepTimerController
    let onClose: () -> Void
    let onShowTracks: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button { onClose() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("关闭播放器")

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                HStack(spacing: 8) {
                    if session.speedBytes > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 7, weight: .heavy))
                            Text(NetSpeedText.text(session.speedBytes))
                                .font(.system(size: 9, weight: .semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(.white.opacity(0.8))
                    }
                    if !session.format.isEmpty {
                        Text(session.format)
                            .font(.system(size: 9, weight: .heavy))
                            .tracking(0.6)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.18), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 0.5))
                    }
                    if sleepTimer.isActive {
                        HStack(spacing: 2) {
                            Image(systemName: "moon.zzz.fill")
                                .font(.system(size: 8, weight: .heavy))
                            Text(sleepTimer.remainingText)
                                .font(.system(size: 9, weight: .semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(.white.opacity(0.8))
                        .accessibilityLabel("睡眠定时剩余 \(sleepTimer.remainingText)")
                    }
                }
            }

            Spacer(minLength: 0)

            Button { onShowTracks() } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("播放选项")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .background(
            LinearGradient(colors: [.black.opacity(0.85), .black.opacity(0.4), .clear],
                           startPoint: .top, endPoint: .bottom)
        )
    }
}

/// 底部控制条：进度 / 缓冲 / 播放按钮都在这里，0.5s 的位置更新只让这个子视图刷新
private struct PlayerBottomBarView: View {
    let session: LocalSession
    let pendingSeek: Double?
    let speed: Double
    let onScrub: (Bool, Double) -> Void
    let onSelectSpeed: (Double) -> Void
    let onSeekBy: (Double) -> Void
    let onTogglePause: () -> Void
    let onToggleOrientation: () -> Void

    private var displayPosition: Double {
        if let pendingSeek { return pendingSeek }
        return session.position
    }

    var body: some View {
        VStack(spacing: 12) {
            PlayerScrubBar(position: displayPosition,
                           duration: max(session.duration, 0.01),
                           buffered: session.bufferPercent,
                           onEditing: onScrub)
                .padding(.horizontal, 2)

            HStack {
                Text(PlayerTime.text(displayPosition))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                Spacer()
                Text(PlayerTime.text(session.duration))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(.horizontal, 6)

            HStack(spacing: 0) {
                Menu {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { value in
                        Button {
                            onSelectSpeed(value)
                        } label: {
                            Label(String(format: "%g×", value),
                                  systemImage: abs(speed - value) < 0.01 ? "checkmark" : "gauge")
                        }
                    }
                } label: {
                    Text(String(format: "%g×", speed))
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 58, height: 32)
                        .background(.ultraThinMaterial, in: Capsule())
                }

                Spacer(minLength: 0)

                Button { onSeekBy(-15) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 25, weight: .regular))
                        .frame(width: 48, height: 48)
                }
                .accessibilityLabel("后退 15 秒")

                Spacer(minLength: 0)

                Button { onTogglePause() } label: {
                    Image(systemName: session.paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 25, weight: .semibold))
                        .offset(x: session.paused ? 2 : 0)
                        .frame(width: 62, height: 62)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 0.5))
                }
                .accessibilityLabel(session.paused ? "播放" : "暂停")

                Spacer(minLength: 0)

                Button { onSeekBy(15) } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 25, weight: .regular))
                        .frame(width: 48, height: 48)
                }
                .accessibilityLabel("前进 15 秒")

                Spacer(minLength: 0)

                Button { onToggleOrientation() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 58, height: 32)
                        .background(.ultraThinMaterial, in: Capsule())
                        // 视觉仍是 58x32 胶囊，点击区域补到 44pt 高，避免小按钮点不中
                        .frame(width: 58, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("切换横竖屏")
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.top, 24)
        .padding(.bottom, 26)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.55), .black.opacity(0.88)],
                           startPoint: .top, endPoint: .bottom)
        )
    }
}

/// 音轨 / 字幕 / 画面选项面板。
/// 之前用系统 Menu，字幕轨道多时菜单不可滚动，改为可滚动的 List sheet。
struct TrackPickerSheet: View {
    let session: LocalSession
    let sleepTimer: SleepTimerController
    @Environment(\.dismiss) private var dismiss

    @AppStorage("player.subtitleScale") private var subtitleScale = 1.0
    @AppStorage("player.skipIntro") private var skipIntroSeconds = 0
    @AppStorage("player.skipOutro") private var skipOutroSeconds = 0
    @State private var detent: PresentationDetent = .large

    private var audioTracks: [MPVTrack] {
        session.tracks.filter { $0.type == "audio" }
    }

    private var subTracks: [MPVTrack] {
        session.tracks.filter { $0.type == "sub" }
    }

    var body: some View {
        NavigationStack {
            List {
                if !audioTracks.isEmpty {
                    Section("音轨") {
                        ForEach(audioTracks) { track in
                            Button {
                                session.player?.selectTrack(track)
                                dismiss()
                            } label: {
                                row(track.displayName,
                                    selected: track.selected,
                                    icon: "waveform")
                            }
                        }
                    }
                }

                Section("字幕") {
                    Button {
                        session.player?.disableSubtitles()
                        dismiss()
                    } label: {
                        row("关闭字幕",
                            selected: subTracks.allSatisfy { !$0.selected },
                            icon: "captions.bubble")
                    }

                    ForEach(subTracks) { track in
                        Button {
                            session.player?.selectTrack(track)
                            dismiss()
                        } label: {
                            row(track.displayName,
                                selected: track.selected,
                                icon: "captions.bubble")
                        }
                    }

                    if subTracks.isEmpty {
                        Text("这个视频没有内嵌字幕")
                            .foregroundStyle(.secondary)
                    }

                    Picker("字幕字号", selection: $subtitleScale) {
                        Text("小").tag(0.85)
                        Text("标准").tag(1.0)
                        Text("大").tag(1.2)
                        Text("特大").tag(1.4)
                    }
                }

                Section("画面") {
                    Button {
                        PlayerOrientation.toggle()
                        dismiss()
                    } label: {
                        Label(PlayerOrientation.isLandscape ? "切换到竖屏" : "切换到横屏",
                              systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                }

                Section {
                    Picker("跳过片头", selection: $skipIntroSeconds) {
                        ForEach([0, 15, 30, 45, 60, 90], id: \.self) { seconds in
                            Text(seconds == 0 ? "关闭" : "\(seconds) 秒").tag(seconds)
                        }
                    }
                    Picker("跳过片尾", selection: $skipOutroSeconds) {
                        ForEach([0, 15, 30, 45, 60, 90], id: \.self) { seconds in
                            Text(seconds == 0 ? "关闭" : "\(seconds) 秒").tag(seconds)
                        }
                    }
                } header: {
                    Text("跳过片头 / 片尾")
                } footer: {
                    Text("从片头开始时自动跳到片头秒数；播到距离结尾该秒数时直接跳到结尾。续播和手动拖动不受影响。")
                }

                Section {
                    ForEach(SleepTimerController.Option.allCases) { option in
                        Button {
                            sleepTimer.toggle(option)
                        } label: {
                            row(option.title,
                                selected: sleepTimer.option == option,
                                icon: option.icon)
                        }
                    }
                } header: {
                    Text("睡眠定时")
                } footer: {
                    if sleepTimer.isActive {
                        Text("还剩 \(sleepTimer.remainingText) 后暂停播放")
                    } else {
                        Text("到点后自动暂停播放；退出播放页会取消定时。")
                    }
                }
            }
            .navigationTitle("播放选项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    private func row(_ title: String, selected: Bool, icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            if selected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}

enum PlayerTime {
    static func text(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

enum NetSpeedText {
    static func text(_ bytes: Double) -> String {
        guard bytes > 0, bytes.isFinite else { return "--" }
        let kb = bytes / 1024
        if kb >= 1024 { return String(format: "%.1f MB/s", kb / 1024) }
        return String(format: "%.0f KB/s", kb)
    }
}


/// 带缓冲进度的自定义进度条：拖动状态只在本视图内更新，父视图只在开始/结束时收到回调，
/// 避免每一帧都重绘整个播放页（这是之前拖动卡顿的主因）。
struct PlayerScrubBar: View {
    var position: Double
    var duration: Double
    var buffered: Double        // 0...100
    var onEditing: (Bool, Double) -> Void

    @State private var dragging = false
    @State private var dragValue: Double = 0

    private var shownValue: Double { dragging ? dragValue : position }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 32)
            let total = max(duration, 0.01)
            let fraction = CGFloat(min(max(shownValue / total, 0), 1))
            let bufferFraction = CGFloat(min(max(buffered / 100, 0), 1))
            let knobX = width * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.16))
                    .frame(height: dragging ? 6 : 4)

                Capsule()
                    .fill(.white.opacity(0.30))
                    .frame(width: width * bufferFraction, height: dragging ? 6 : 4)

                Capsule()
                    .fill(.white)
                    .frame(width: knobX, height: dragging ? 6 : 4)

                Circle()
                    .fill(.white)
                    .frame(width: dragging ? 18 : 12, height: dragging ? 18 : 12)
                    .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                    .offset(x: knobX - (dragging ? 9 : 6))

                if dragging {
                    VStack(spacing: 1) {
                        Text(PlayerTime.text(shownValue))
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                        Text(String(format: "%+.0f 秒", dragValue - position))
                            .font(.system(size: 9, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.85), in: Capsule())
                    .fixedSize()
                    .offset(x: min(max(knobX - 34, 0), width - 68), y: -44)
                    .allowsHitTesting(false)
                }
            }
            .frame(height: 44)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let target = valueAt(value.location.x, width, total)
                        if !dragging {
                            dragging = true
                            onEditing(true, target)
                        }
                        dragValue = target
                    }
                    .onEnded { value in
                        let target = valueAt(value.location.x, width, total)
                        dragValue = target
                        dragging = false
                        onEditing(false, target)
                    }
            )
        }
        .frame(height: 44)
        .padding(.horizontal, -6)
    }

    private func valueAt(_ x: CGFloat, _ width: CGFloat, _ total: Double) -> Double {
        let ratio = min(max(x / width, 0), 1)
        return Double(ratio) * total
    }
}

/// 首帧加载动画：进度环 + 脉动的播放图标 + 引擎给的阶段文案
struct PlayerLoadingView: View {
    var progress: Double
    var stage: String

    @State private var pulse = false
    @State private var appeared = false

    private var clamped: Double {
        min(max(progress, 0), 1)
    }

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.12), lineWidth: 3)

                Circle()
                    .trim(from: 0, to: appeared ? max(0.04, clamped) : 0.04)
                    .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.35), value: clamped)

                Circle()
                    .fill(.white.opacity(0.06))
                    .scaleEffect(pulse ? 1.0 : 0.82)
                    .animation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: pulse)

                Image(systemName: "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .offset(x: 1)
                    .scaleEffect(pulse ? 1.06 : 0.94)
                    .animation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: pulse)
            }
            .frame(width: 68, height: 68)

            VStack(spacing: 5) {
                Text(stage.isEmpty ? "加载中…" : stage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))

                Text("\(Int(clamped * 100))%")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .padding(30)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 24))
        .onAppear {
            pulse = true
            appeared = true
        }
    }
}

/// 系统音量控制（右侧上下拖动调音量用）。
///
/// `MPVolumeView` 只有在挂进窗口层级之后它的内部 `UISlider` 才存在并能改系统音量，
/// 所以把它放到屏幕外（-2000, -2000），不参与触摸、几乎透明；不保存、不记录任何数据。
/// 如果找不到内部 slider（系统实现变化等），`set` 静默失效，不会崩溃。
@MainActor
final class SystemVolumeController {
    static let shared = SystemVolumeController()

    private let volumeView = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 160, height: 40))
    private var slider: UISlider?

    private init() {
        volumeView.isUserInteractionEnabled = false
        volumeView.alpha = 0.01
    }

    /// 当前系统音量 0...1
    var current: Double {
        attachIfNeeded()
        if let slider { return Double(slider.value) }
        return Double(AVAudioSession.sharedInstance().outputVolume)
    }

    /// 设置系统音量 0...1（越界自动裁剪）
    func set(_ value: Double) {
        attachIfNeeded()
        let clamped = Float(min(max(value, 0), 1))
        slider?.value = clamped
    }

    private func attachIfNeeded() {
        if slider != nil, volumeView.window != nil { return }
        if volumeView.superview == nil, let window = Self.activeWindow() {
            window.addSubview(volumeView)
        }
        volumeView.setNeedsLayout()
        volumeView.layoutIfNeeded()
        if slider == nil {
            slider = Self.firstSlider(in: volumeView)
        }
    }

    private static func firstSlider(in view: UIView) -> UISlider? {
        if let view = view as? UISlider { return view }
        for subview in view.subviews {
            if let found = firstSlider(in: subview) { return found }
        }
        return nil
    }

    private static func activeWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let window = scene?.windows.first(where: { $0.isKeyWindow }) { return window }
        return scene?.windows.first
    }
}
