import AVFoundation
import Combine
import SwiftUI
import UIKit
import AetherEngine

struct PlaybackSnapshot {
    var position: Double = 0
    var duration: Double = 0
    var paused: Bool = true
    var speedBytes: Double = 0
    var bufferPercent: Double = 0
    var cacheSeconds: Double = 0
    var pausedForCache: Bool = false
    var format: String = ""
    var startupFraction: Double = 0
    var stageText: String = ""
}

struct MPVTrack: Identifiable, Hashable {
    let id: Int
    let type: String      // audio / sub
    let title: String
    let lang: String
    let selected: Bool

    var displayName: String {
        if !title.isEmpty { return title }
        if !lang.isEmpty { return lang.uppercased() }
        return type == "audio" ? "音轨 \(id)" : "字幕 \(id)"
    }
}

@MainActor
protocol PlayerDelegate: AnyObject {
    func playbackReady(_ player: AetherPlayerViewController)
    func playback(_ player: AetherPlayerViewController, snapshot: PlaybackSnapshot)
    func playback(_ player: AetherPlayerViewController, tracks: [MPVTrack])
    func playbackEnded(_ player: AetherPlayerViewController)
    func playback(_ player: AetherPlayerViewController, failed message: String)
}

/// 全局唯一的播放引擎（AetherEngine 设计上就是长生命周期实例）
@MainActor
enum PlaybackEngine {
    static let shared: AetherEngine? = {
        do {
            return try AetherEngine()
        } catch {
            print("AetherEngine init failed: \(error)")
            return nil
        }
    }()
}

/// AetherEngine 播放内核。
/// 原生路径由 AVPlayer 出画、软件路径由 dav1d/ffmpeg 解码，引擎自己切换图层；
/// 字幕（文本/ASS/PGS）由引擎解码成 cue，这里画在自己的 overlay 上。
final class AetherPlayerViewController: UIViewController {
    weak var delegate: PlayerDelegate?

    var playUrl: URL?
    var userAgent: String?
    /// 快速起播：缓冲够 1.5 秒且网速跟得上时立即开始，不等 AVPlayer 自己评估链路
    var promptStart: Bool = true
    /// 首段切片时长（秒），越短起播 / 拖动响应越快，引擎内部夹到 1...4
    var vodSegmentSeconds: Double = 2.0
    var hardwareDecode: Bool = true
    /// 字幕字号缩放（1.0 = 标准 19pt；持久化在 LocalPlayerView）
    var subtitleScale: CGFloat = 1.0 {
        didSet { subtitleOverlay.fontScale = subtitleScale }
    }
    private(set) var loadedURL: URL?

    private var engine: AetherEngine? { PlaybackEngine.shared }
    private let surface = AetherPlayerView()
    private let subtitleOverlay = SubtitleOverlayView()
    private var bag = Set<AnyCancellable>()
    private var timer: Timer?
    private var readySent = false
    private var endedSent = false
    private var selectedSubID: Int?
    /// 调试诊断用的会话 id：每次 load() 换新，DebugLog 用它把起播阶段 / 状态 / 错误归到同一次加载
    private var debugSessionID = UUID().uuidString

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        surface.frame = view.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.backgroundColor = .black
        view.addSubview(surface)

        subtitleOverlay.frame = view.bounds
        subtitleOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        subtitleOverlay.isUserInteractionEnabled = false
        subtitleOverlay.backgroundColor = .clear
        subtitleOverlay.fontScale = subtitleScale
        view.addSubview(subtitleOverlay)

        if let engine {
            // 离开播放页时真正停机并释放音频会话，避免关闭后仍在后台出声
            engine.deactivatesAudioSessionOnStop = true
            engine.bind(view: surface)
            observe(engine)
        } else {
            delegate?.playback(self, failed: "播放内核初始化失败，请重启 App")
        }

        activateAudioSession()
        startTimer()

        if let url = playUrl {
            load(url)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        surface.frame = view.bounds
        subtitleOverlay.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopPlayback()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        timer?.invalidate()
        timer = nil
    }

    /// 关闭播放页：真正停机、释放解码器和音频会话，避免退出后继续出声
    func stopPlayback() {
        DebugLog.shared.endPlayerSession(id: debugSessionID, reason: "stopPlayback")
        guard let engine, engine.state != .idle else { return }
        engine.stop(finalTeardown: true)
        loadedURL = nil
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
    }

    // MARK: - 观察引擎

    private func observe(_ engine: AetherEngine) {
        engine.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                // 调试记录：状态变化（DebugLog 内部按 session 去重，连续相同状态只记一次）
                DebugLog.shared.recordPlayerState(id: self.debugSessionID, state: Self.debugStateName(state))
                switch state {
                case .playing, .paused:
                    if !self.readySent {
                        self.readySent = true
                        self.delegate?.playbackReady(self)
                        self.pushTracks()
                    }
                case .ended:
                    if !self.endedSent {
                        self.endedSent = true
                        self.delegate?.playbackEnded(self)
                    }
                case .error(let message):
                    self.delegate?.playback(self, failed: message)
                default:
                    break
                }
            }
            .store(in: &bag)

        // 调试记录：起播阶段推进（checkpoint / stage / fraction，带相对 session 开始时间的耗时）
        engine.$startupProgress
            .receive(on: RunLoop.main)
            .sink { [weak self] progress in
                guard let self, let progress else { return }
                DebugLog.shared.recordPlayerStage(id: self.debugSessionID,
                                                  checkpoint: progress.checkpoint.rawValue,
                                                  stage: progress.stage.rawValue,
                                                  fraction: progress.fraction)
            }
            .store(in: &bag)

        engine.$audioTracks
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.pushTracks() }
            .store(in: &bag)

        engine.$subtitleTracks
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.pushTracks() }
            .store(in: &bag)

        engine.$subtitleCues
            .receive(on: RunLoop.main)
            .sink { [weak self] cues in
                self?.subtitleOverlay.cues = cues
            }
            .store(in: &bag)

        engine.clock.$sourceTime
            .throttle(for: .milliseconds(80), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] time in
                self?.subtitleOverlay.time = time
            }
            .store(in: &bag)
    }

    // MARK: - 载入

    func load(_ url: URL) {
        guard let engine else { return }
        loadedURL = url
        readySent = false
        endedSent = false
        debugSessionID = UUID().uuidString
        let sessionID = debugSessionID

        var headers: [String: String] = [:]
        if let ua = userAgent, !ua.isEmpty {
            // 115 直链要求 UA 与解析时一致
            headers["User-Agent"] = ua
        }
        var options = LoadOptions(httpHeaders: headers)
        // 引擎默认探针预算 50 MiB / 60 秒，慢速远程源会卡在 find_stream_info（加载页停在「分析音视频流」）
        options.probesize = 8 * 1024 * 1024
        options.maxAnalyzeDuration = 5_000_000
        // 快速起播：缓冲够 1.5 秒且网速跟得上就立即开始，不等 AVPlayer 自己评估链路
        options.vodStartsPromptly = promptStart
        // 首段切片越短，起播和拖动等待越短（引擎内部夹到 1...4 秒）
        options.vodSegmentDuration = min(max(vodSegmentSeconds, 1), 4)
        // 关闭硬件解码时强制软件解码，用于规避花屏
        options.preferredDecodePath = hardwareDecode ? .automatic : .software

        // 调试记录：这次 load 的起播选项与源 host（不记录完整直链）
        // 注意 probesize / maxAnalyzeDuration / vodSegmentDuration 在 LoadOptions 里是可选的
        DebugLog.shared.beginPlayerSession(id: sessionID,
                                           host: url.host ?? "",
                                           options: [
                                            "probesize": String(options.probesize ?? 0),
                                            "maxAnalyzeDuration": String(options.maxAnalyzeDuration ?? 0),
                                            "vodStartsPromptly": String(options.vodStartsPromptly),
                                            "vodSegmentDuration": String(options.vodSegmentDuration ?? 0),
                                            "preferredDecodePath": String(describing: options.preferredDecodePath),
                                           ])

        Task { @MainActor in
            do {
                try await engine.load(url: url, options: options)
                DebugLog.shared.recordPlayerState(id: sessionID, state: "loadReturned")
            } catch is CancellationError {
                // 被新的 load 顶掉，不是错误
                DebugLog.shared.recordPlayerState(id: sessionID, state: "loadCancelled")
            } catch {
                DebugLog.shared.recordPlayerError(id: sessionID, message: error.localizedDescription)
                self.delegate?.playback(self, failed: "播放失败：\(error.localizedDescription)")
            }
        }
    }

    /// 调试用：把引擎状态映射成简短可读字符串（未知状态退回 String(describing:)）
    private static func debugStateName(_ state: PlaybackState) -> String {
        switch state {
        case .idle: return "idle"
        case .loading: return "loading"
        case .playing: return "playing"
        case .paused: return "paused"
        case .seeking: return "seeking"
        case .ended: return "ended"
        case .error: return "error"
        default: return String(describing: state)
        }
    }

    // MARK: - 控制

    func togglePause() {
        engine?.togglePlayPause()
    }

    func setPaused(_ paused: Bool) {
        if paused { engine?.pause() } else { engine?.play() }
    }

    func seek(to seconds: Double) {
        guard let engine, seconds.isFinite else { return }
        let clamped = max(0, seconds)
        Task { await engine.seek(to: clamped) }
    }

    func seek(by delta: Double) {
        seek(to: currentSeconds + delta)
    }

    func setSpeed(_ speed: Double) {
        engine?.setRate(Float(speed))
    }

    func selectTrack(_ track: MPVTrack) {
        guard let engine else { return }
        if track.type == "audio" {
            engine.selectAudioTrack(index: track.id)
        } else {
            engine.selectSubtitleTrack(index: track.id)
            selectedSubID = track.id
        }
        pushTracks()
    }

    func disableSubtitles() {
        engine?.clearSubtitle()
        selectedSubID = nil
        pushTracks()
    }

    // MARK: - 数据

    private var currentSeconds: Double {
        engine?.clock.currentTime ?? 0
    }

    private var durationSeconds: Double {
        guard let value = engine?.duration, value.isFinite else { return 0 }
        return max(0, value)
    }

    private func pushTracks() {
        guard let engine else { return }
        var list: [MPVTrack] = []
        for track in engine.audioTracks {
            list.append(MPVTrack(id: track.id,
                                 type: "audio",
                                 title: track.name,
                                 lang: track.language ?? "",
                                 selected: engine.activeAudioTrackIndex == track.id))
        }
        for track in engine.subtitleTracks {
            list.append(MPVTrack(id: track.id,
                                 type: "sub",
                                 title: track.name,
                                 lang: track.language ?? "",
                                 selected: selectedSubID == track.id))
        }
        delegate?.playback(self, tracks: list)
    }

    private func report() {
        guard let engine else { return }
        let state = engine.state
        let paused: Bool
        switch state {
        case .playing: paused = false
        default: paused = true
        }
        let duration = durationSeconds
        let buffered = Double(engine.clock.bufferedPosition)
        let percent = duration > 0 ? min(100, max(0, buffered / duration * 100)) : 0

        let throughput = engine.liveTelemetry?.networkThroughputMbps ?? 0
        let progress = engine.startupProgress

        let snapshot = PlaybackSnapshot(
            position: currentSeconds,
            duration: duration,
            paused: paused,
            speedBytes: max(0, throughput) * 125_000,
            bufferPercent: percent,
            cacheSeconds: max(0, buffered - currentSeconds),
            pausedForCache: engine.isBuffering,
            format: formatLabel(engine.videoFormat),
            startupFraction: progress?.fraction ?? 0,
            stageText: stageLabel(progress?.stage)
        )
        delegate?.playback(self, snapshot: snapshot)
    }

    private func stageLabel(_ stage: StartupStage?) -> String {
        guard let stage else { return "准备中…" }
        switch stage {
        case .connecting: return "连接服务器"
        case .openingContainer: return "读取文件信息"
        case .analyzingStreams: return "分析音视频流"
        case .preparingDisplay: return "准备显示"
        case .selectingRoute: return "选择播放通路"
        case .buildingSession: return "建立播放会话"
        case .preparingPlayback: return "准备起播"
        case .awaitingFirstFrame: return "等待首帧"
        case .presenting: return "即将开始"
        default: return "加载中…"
        }
    }

    private func formatLabel(_ format: VideoFormat) -> String {
        switch format {
        case .dolbyVision: return "DOLBY VISION"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .hlg: return "HLG"
        default: return ""
        }
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            // Timer 已挂在主 RunLoop，直接以 MainActor 身份执行，避免每 0.5s 额外派发一个 Task
            MainActor.assumeIsolated {
                guard let self, self.engine?.state != .idle else { return }
                self.report()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: - 启动预热

    /// 预热播放引擎：提前创建单例并编译杜比视界双层合成的 Metal 管线，
    /// 让第一次点开视频时不必再等这些一次性开销。严格幂等，最多执行一次。
    @MainActor
    private static var didPrewarm = false

    @MainActor
    static var hasPrewarmed: Bool { didPrewarm }

    @MainActor
    static func prewarm() async {
        guard !didPrewarm else { return }
        didPrewarm = true
        _ = PlaybackEngine.shared
        _ = await AetherEngine.prewarmDualLayerDolbyVision()
    }
}

// MARK: - 字幕绘制

/// 把引擎解出的字幕 cue（文本 / 富文本 / PGS 位图）画在视频上。
///
/// 优化：以前每个时钟 tick 都会 `cues.filter` 全量扫描并重新排版；现在 cues 按开始时间排序，
/// 只维护「当前显示的 cue 集合」，集合不变就不重绘；attributed string 与文本排版结果按 cue 缓存，
/// 只有 bounds 变化（转屏等）才重新计算。
final class SubtitleOverlayView: UIView {
    var fontScale: CGFloat = 1.0 {
        didSet {
            guard abs(fontScale - oldValue) > 0.001 else { return }
            textCache.removeAll()
            layoutCache.removeAll()
            setNeedsDisplay()
        }
    }
    var cues: [SubtitleCue] = [] {
        didSet {
            sortedCues = cues.sorted { $0.startTime < $1.startTime }
            active = []
            activeIDs = []
            nextIndex = 0
            lastTime = -.greatestFiniteMagnitude
            textCache.removeAll()
            layoutCache.removeAll()
            refreshActive()
            commitActive()
        }
    }
    var time: Double = 0 {
        didSet {
            guard abs(time - oldValue) > 0.0001 else { return }
            refreshActive()
        }
    }

    private var sortedCues: [SubtitleCue] = []
    private var active: [SubtitleCue] = []
    private var activeIDs: [Int] = []
    private var nextIndex = 0
    private var lastTime: Double = -.greatestFiniteMagnitude
    private var textCache: [Int: NSAttributedString] = [:]
    private var layoutCache: [Int: CGRect] = [:]

    override func layoutSubviews() {
        super.layoutSubviews()
        if !layoutCache.isEmpty {
            layoutCache.removeAll()
            setNeedsDisplay()
        }
    }

    /// 维护 active 集合：时间前进时只把新开始的 cue 加进来、把结束的移除；回退（seek）时重建一次。
    private func refreshActive() {
        let now = time
        if now < lastTime {
            active = sortedCues.filter { now >= $0.startTime && now < $0.endTime }
            nextIndex = firstIndex(startingAfter: now)
            commitActive()
        } else {
            var changed = false
            while nextIndex < sortedCues.count, sortedCues[nextIndex].startTime <= now {
                let cue = sortedCues[nextIndex]
                if cue.endTime > now {
                    active.append(cue)
                    changed = true
                }
                nextIndex += 1
            }
            if active.contains(where: { $0.endTime <= now }) {
                active.removeAll { $0.endTime <= now }
                changed = true
            }
            if changed { commitActive() }
        }
        lastTime = now
    }

    private func firstIndex(startingAfter now: Double) -> Int {
        var lo = 0
        var hi = sortedCues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sortedCues[mid].startTime <= now { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// 只有「当前显示的 cue 集合」变了才触发重绘
    private func commitActive() {
        let ids = active.map(\.id)
        guard ids != activeIDs else { return }
        activeIDs = ids
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard !active.isEmpty, let context = UIGraphicsGetCurrentContext() else { return }

        for cue in active {
            switch cue.body {
            case .text(let text):
                let styledText = cachedText(for: cue) { styled(text) }
                draw(text: styledText, placement: cue.placement, id: cue.id)
            case .richText(let runs):
                let rich = cachedText(for: cue) { attributed(from: runs) }
                draw(text: rich, placement: cue.placement, id: cue.id)
            case .image(let image):
                draw(image: image, in: context)
            }
        }
    }

    private func cachedText(for cue: SubtitleCue, make: () -> NSAttributedString) -> NSAttributedString {
        if let cached = textCache[cue.id] { return cached }
        let made = make()
        textCache[cue.id] = made
        return made
    }

    private func styled(_ text: String) -> NSAttributedString {
        attributed(from: [SubtitleTextRun(text: text, color: nil)])
    }

    private func attributed(from runs: [SubtitleTextRun]) -> NSAttributedString {
        let base = UIFont.systemFont(ofSize: 19 * fontScale, weight: .semibold)
        let result = NSMutableAttributedString()
        for run in runs {
            var traits: UIFontDescriptor.SymbolicTraits = []
            if run.isBold { traits.insert(.traitBold) }
            if run.isItalic { traits.insert(.traitItalic) }
            var font = base
            if !traits.isEmpty, let descriptor = base.fontDescriptor.withSymbolicTraits(traits) {
                font = UIFont(descriptor: descriptor, size: base.pointSize)
            }
            var color = UIColor.white
            if let c = run.color {
                color = UIColor(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .strokeColor: UIColor.black,
                .strokeWidth: -4.0
            ]
            if run.isUnderlined { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if run.isStruckThrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            result.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return result
    }

    private func draw(text: NSAttributedString, placement: SubtitleTextPlacement?, id: Int) {
        let rect: CGRect
        if let cached = layoutCache[id] {
            rect = cached
        } else {
            let maxWidth = bounds.width - 48
            let width = min(maxWidth, text.boundingRect(with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                                                       options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                       context: nil).width + 8)
            let size = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading],
                                         context: nil).size

            if let anchor = placement?.position {
                let alignment = placement?.alignment ?? 2
                let column = (alignment - 1) % 3   // 0 left, 1 center, 2 right
                let row = (alignment - 1) / 3      // 0 bottom, 1 middle, 2 top
                let x = anchor.x * bounds.width
                let y = anchor.y * bounds.height
                let originX = column == 0 ? x : (column == 2 ? x - size.width : x - size.width / 2)
                let originY = row == 0 ? y - size.height : (row == 2 ? y : y - size.height / 2)
                rect = CGRect(x: originX, y: originY, width: size.width, height: size.height)
            } else {
                let margin = max(24, bounds.height * 0.075)
                rect = CGRect(x: (bounds.width - size.width) / 2,
                              y: bounds.height - size.height - margin,
                              width: size.width,
                              height: size.height)
            }
            layoutCache[id] = rect
        }
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
    }

    private func draw(image: SubtitleImage, in context: CGContext) {
        let canvas = image.canvasSize == .zero ? bounds.size : image.canvasSize
        guard canvas.width > 0, canvas.height > 0 else { return }
        let scaleX = bounds.width / canvas.width
        let scaleY = bounds.height / canvas.height
        let rect = CGRect(x: image.position.minX * scaleX,
                          y: image.position.minY * scaleY,
                          width: image.position.width * scaleX,
                          height: image.position.height * scaleY)
        context.saveGState()
        context.translateBy(x: 0, y: rect.midY)
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: 0, y: -rect.midY)
        context.draw(image.cgImage, in: rect)
        context.restoreGState()
    }
}
