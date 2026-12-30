import SwiftUI
import UIKit
import AVFoundation

/// 115 网盘本地播放页。
///
/// 播放内核、画面、手势和控件整套移植自 HPlayer：
/// - mpv（MPVKit）播放内核 + Metal 渲染 / VideoToolbox 硬解（`MPVEngine` / `PlaybackController`）
/// - App 内回环中转（115 请求头、Range、重试续传、边播边存）（`LocalStreamProxy`）
/// - 卡住自动重连、倍速/字幕/音轨/画面比例/截图/定时关闭/诊断信息
/// - 播放页控件与手势（`PlaybackControlsView` / `PlaybackGestureSurface`）
/// 外层用独立播放窗口（`PlayerWindow`）实现真正的横屏播放。
struct LocalPlayerView: View {
    let title: String
    let url: URL
    let pickcode: String
    var onSessionExpired: (() -> Void)? = nil

    @Environment(\.dismissPlayerWindow) private var dismissPlayerWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(PlaybackPlaylistBridge.self) private var playlist: PlaybackPlaylistBridge?

    @StateObject private var playback = PlaybackController()
    @State private var currentPickcode: String
    @State private var currentTitle: String
    @State private var loading = true
    @State private var error = ""
    @State private var requestID = UUID()
    @State private var initialURLConsumed = false
    @State private var loadStartedAt = Date()
    @State private var lastSavedAt = Date.distantPast
    @State private var didSkipOutro = false
    @State private var sleepAtEpisodeEnd = false
    @State private var isScrubbing = false
    @State private var visible = true

    @AppStorage("player.resume") private var resumeEnabled = true
    @AppStorage(PlaybackPreferenceKeys.playMode) private var playModeRaw = PlaybackPlayMode.off.rawValue
    @AppStorage("player.skipIntro") private var skipIntroSeconds = 0
    @AppStorage("player.skipOutro") private var skipOutroSeconds = 0

    init(title: String, url: URL, pickcode: String, onSessionExpired: (() -> Void)? = nil) {
        self.title = title
        self.url = url
        self.pickcode = pickcode
        self.onSessionExpired = onSessionExpired
        _currentPickcode = State(initialValue: pickcode)
        _currentTitle = State(initialValue: title)
    }

    private var currentPlayMode: PlaybackPlayMode {
        playlist?.playMode ?? (PlaybackPlayMode(rawValue: playModeRaw) ?? .off)
    }

    var body: some View {
        PlaybackControlsView(
            playback: playback,
            title: currentTitle,
            loading: loading,
            loadingText: "正在准备播放…",
            error: error,
            items: items,
            selectedID: currentPickcode,
            qualities: [],
            onSelect: { id in selectEpisode(id) },
            onRetry: { retryCurrent() },
            showsCastButton: false,
            playMode: currentPlayMode,
            onPlayModeChange: { mode in
                playModeRaw = mode.rawValue
                playlist?.setPlayMode(mode)
            },
            onPlaybackEnded: { handlePlaybackEnded() },
            onSleepAtEpisodeEndChanged: { sleepAtEpisodeEnd = $0 },
            onScrubbingChanged: { isScrubbing = $0 },
            onClose: { closePlayer() }
        )
        .task(id: currentPickcode) {
            await load(pickcode: currentPickcode)
        }
        .onChange(of: playback.currentTime) { time in
            handleCurrentTime(time)
        }
        .onChange(of: playback.playing) { playing in
            if !playing { saveProgress(force: true) }
        }
        .onChange(of: playback.ended) { ended in
            if ended { saveProgress(force: true) }
        }
        .onChange(of: skipOutroSeconds) { _, _ in didSkipOutro = false }
        .onDisappear {
            saveProgress(force: true)
            visible = false
            requestID = UUID()
            playback.stop()
        }
    }

    // MARK: 播放列表

    private var episodes: [PlaylistEpisode] {
        let queue = playlist?.queue.episodes ?? []
        if queue.contains(where: { $0.pickcode == currentPickcode }) { return queue }
        return [PlaylistEpisode(pickcode: currentPickcode, title: currentTitle)]
    }

    private var items: [PlaybackListItem] {
        episodes.map { episode in
            PlaybackListItem(
                id: episode.pickcode,
                title: episode.title,
                progress: PlaybackHistoryStore.shared.progress(for: episode.pickcode)
            )
        }
    }

    private func selectEpisode(_ pickcode: String, saveCurrent: Bool = true) {
        let target = pickcode.isEmpty ? currentPickcode : pickcode
        guard target != currentPickcode else { return }
        guard let episode = episodes.first(where: { $0.pickcode == target }) else { return }
        if saveCurrent { saveProgress(force: true) }
        playback.stop()
        didSkipOutro = false
        error = ""
        loading = true
        currentTitle = episode.title
        currentPickcode = episode.pickcode
    }

    private func handlePlaybackEnded() {
        saveProgress(force: true)
        playlist?.refreshPlayMode()
        switch currentPlayMode {
        case .off:
            return
        case .repeatOne:
            didSkipOutro = false
            playback.seek(to: 0)
        case .sequential, .repeatAll, .shuffle:
            guard let playlist, playlist.isPlayingFromQueue, let next = playlist.nextEpisode else { return }
            if next.pickcode == currentPickcode {
                didSkipOutro = false
                playback.seek(to: 0)
            } else {
                selectEpisode(next.pickcode, saveCurrent: false)
            }
        }
    }

    // MARK: 加载

    private enum StartReason {
        case resume(Double)
        case skipIntro(Double)
        case beginning

        var startTime: Double? {
            switch self {
            case .resume(let seconds), .skipIntro(let seconds): return seconds
            case .beginning: return nil
            }
        }

        @MainActor
        var noticeText: String? {
            switch self {
            case .resume(let seconds):
                return "从 \(PlaybackController.clock(seconds)) 继续播放"
            case .skipIntro(let seconds):
                return "已跳过片头 \(Int(seconds.rounded())) 秒"
            case .beginning:
                return nil
            }
        }
    }

    private func load(pickcode target: String, forceFresh: Bool = false) async {
        guard visible, !Task.isCancelled else { return }
        let request = UUID()
        requestID = request
        let titleForLoad = currentTitle
        loadStartedAt = Date()
        loading = true
        error = ""
        playlist?.refreshPlayMode()
        let cookie = Keychain.read("cookie115") ?? ""
        let client = API115(cookie: cookie)
        let onExpired = self.onSessionExpired
        let player = self.playback
        do {
            let resolved: URL
            let canReuseInitial = (target == pickcode && !initialURLConsumed && !forceFresh)
            initialURLConsumed = true
            if canReuseInitial {
                resolved = url
            } else {
                let shouldBypass = forceFresh || target == pickcode
                if shouldBypass { DirectLinkCache.shared.invalidate(target) }
                resolved = try await client.downloadURL(pickcode: target, bypassCache: shouldBypass)
            }
            guard requestID == request, !Task.isCancelled, currentPickcode == target else { return }
            let headers = PlaybackController.direct115Headers(cookie: cookie)
            let streamID = "pan115:\(target)"
            let refresher: () async throws -> URL = {
                let freshCookie = Keychain.read("cookie115") ?? ""
                DirectLinkCache.shared.invalidate(target)
                do {
                    return try await API115(cookie: freshCookie).downloadURL(pickcode: target, bypassCache: true)
                } catch API115Error.sessionExpired {
                    await MainActor.run {
                        self.loading = false
                        self.error = API115Error.sessionExpired.errorDescription ?? "登录已失效，请重新扫码登录"
                        player.stop()
                        onExpired?()
                    }
                    throw API115Error.sessionExpired
                }
            }
            let streamRefresher: () async throws -> LocalStreamProxy.RenewedUpstream = {
                let freshCookie = Keychain.read("cookie115") ?? ""
                let freshHeaders = PlaybackController.direct115Headers(cookie: freshCookie)
                DirectLinkCache.shared.invalidate(target)
                do {
                    let fresh = try await API115(cookie: freshCookie).downloadURL(pickcode: target, bypassCache: true)
                    return LocalStreamProxy.RenewedUpstream(url: fresh, headers: freshHeaders)
                } catch API115Error.sessionExpired {
                    await MainActor.run {
                        self.loading = false
                        self.error = API115Error.sessionExpired.errorDescription ?? "登录已失效，请重新扫码登录"
                        player.stop()
                        onExpired?()
                    }
                    throw API115Error.sessionExpired
                }
            }
            let reason = startReason(for: target)
            let start = reason.startTime
            LocalStreamProxy.shared.prewarm(
                url: resolved,
                headers: headers,
                streamID: streamID,
                resume: start != nil,
                renew: refresher,
                renewStream: streamRefresher
            )
            let hold = PlayerWindowController.shared.needsRevealHold
            playback.open(
                resolved,
                direct115: true,
                directCookie: cookie,
                customHeaders: headers,
                startTime: start,
                refreshURL: refresher,
                refreshStream: streamRefresher,
                streamID: streamID,
                title: titleForLoad,
                subtitleIdentifier: target,
                deferAutoPlay: hold
            )
            lastSavedAt = Date()
            didSkipOutro = false
            loading = false
            playlist?.markPlaying(pickcode: target)
            if let notice = reason.noticeText {
                playback.notice = notice
            }
            if hold {
                await PlayerWindowController.shared.waitUntilRevealed()
                guard requestID == request, !Task.isCancelled else { return }
                playback.releaseRevealHold()
            }
        } catch API115Error.sessionExpired {
            guard requestID == request, !Task.isCancelled else { return }
            loading = false
            self.error = API115Error.sessionExpired.errorDescription ?? "登录已失效，请重新扫码登录"
            playback.stop()
            onExpired?()
        } catch {
            guard requestID == request, !Task.isCancelled else { return }
            loading = false
            self.error = NetworkErrorFormatter.message(for: error)
        }
    }

    private func retryCurrent() {
        guard !loading else { return }
        let target = currentPickcode
        DirectLinkCache.shared.invalidate(target)
        requestID = UUID()
        Task { await load(pickcode: target, forceFresh: true) }
    }

    /// 续播点：优先恢复上次看到的位置，其次跳过片头
    private func startReason(for pickcode: String) -> StartReason {
        let saved = PlaybackHistoryStore.shared.resumePosition(for: pickcode)
        if resumeEnabled, saved > 10 { return .resume(saved) }
        if skipIntroSeconds > 0 { return .skipIntro(Double(skipIntroSeconds)) }
        return .beginning
    }

    // MARK: 进度保存 / 跳过片尾

    private func handleCurrentTime(_ time: Double) {
        // 用户往回拖到跳过片尾阈值前 5 秒以上时，允许后续再次触发跳过片尾
        if didSkipOutro, skipOutroSeconds > 0, playback.duration.isFinite,
           time.isFinite, time < playback.duration - Double(skipOutroSeconds) - 5 {
            didSkipOutro = false
        }
        // 自动跳过片尾：与「定时关闭：本集结束」互斥，且不在拖动状态、位置已确认
        if !didSkipOutro,
           !sleepAtEpisodeEnd,
           !isScrubbing,
           playback.playing,
           skipOutroSeconds > 0,
           playback.duration.isFinite, playback.duration > Double(skipOutroSeconds) + 2,
           let confirmed = playback.confirmedTime, confirmed.isFinite, confirmed > 0,
           confirmed >= playback.duration - Double(skipOutroSeconds) {
            didSkipOutro = true
            saveCompletedProgress()
            playlist?.refreshPlayMode()
            switch currentPlayMode {
            case .repeatOne:
                didSkipOutro = false
                playback.notice = "已跳过片尾"
                playback.seek(to: 0)
            case .sequential, .repeatAll, .shuffle:
                if let playlist, playlist.isPlayingFromQueue, let next = playlist.nextEpisode {
                    if next.pickcode == currentPickcode {
                        didSkipOutro = false
                        playback.notice = "已跳过片尾"
                        playback.seek(to: 0)
                    } else {
                        playback.notice = "已跳过片尾，即将播放下一集"
                        selectEpisode(next.pickcode, saveCurrent: false)
                    }
                } else {
                    if playback.playing { playback.toggle() }
                    playback.notice = "已跳过片尾"
                }
            case .off:
                if playback.playing { playback.toggle() }
                playback.notice = "已跳过片尾"
            }
            return
        }
        if Date().timeIntervalSince(loadStartedAt) >= 3,
           Date().timeIntervalSince(lastSavedAt) >= 10 {
            saveProgress(force: false)
        }
    }

    private func saveCompletedProgress() {
        guard visible, !currentPickcode.isEmpty, playback.duration > 0 else { return }
        lastSavedAt = Date()
        PlaybackHistoryStore.shared.markCompleted(pickcode: currentPickcode,
                                                  fileName: currentTitle,
                                                  duration: playback.duration)
    }

    private func saveProgress(force: Bool) {
        guard visible, !currentPickcode.isEmpty else { return }
        guard playback.duration > 0, let position = playback.confirmedTime, position.isFinite else { return }
        guard force || (Date().timeIntervalSince(loadStartedAt) >= 3 && Date().timeIntervalSince(lastSavedAt) >= 10) else { return }
        lastSavedAt = Date()
        if playback.ended || position > playback.duration - 30 {
            PlaybackHistoryStore.shared.markCompleted(pickcode: currentPickcode,
                                                      fileName: currentTitle,
                                                      duration: playback.duration)
            return
        }
        guard position > 10 else { return }
        let seekSettled = playback.hasPlayed && playback.confirmedTime != nil
        PlaybackHistoryStore.shared.record(pickcode: currentPickcode,
                                           fileName: currentTitle,
                                           position: position,
                                           duration: playback.duration,
                                           allowRewind: !resumeEnabled || seekSettled)
    }

    private func closePlayer() {
        saveProgress(force: true)
        playback.stop()
        if let dismissPlayerWindow {
            dismissPlayerWindow()
        } else {
            dismiss()
        }
    }
}
