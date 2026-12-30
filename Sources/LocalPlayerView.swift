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

    @Environment(\.dismissPlayerWindow) private var dismissPlayerWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(PlaybackPlaylistBridge.self) private var playlist: PlaybackPlaylistBridge?

    @StateObject private var playback = PlaybackController()
    @State private var currentPickcode: String
    @State private var currentTitle: String
    @State private var loading = true
    @State private var error = ""
    @State private var requestID = UUID()
    @State private var lastSavedAt = Date.distantPast
    @State private var didSkipOutro = false
    @State private var visible = true

    @AppStorage("player.resume") private var resumeEnabled = true
    @AppStorage("player.skipIntro") private var skipIntroSeconds = 0
    @AppStorage("player.skipOutro") private var skipOutroSeconds = 0

    init(title: String, url: URL, pickcode: String) {
        self.title = title
        self.url = url
        self.pickcode = pickcode
        _currentPickcode = State(initialValue: pickcode)
        _currentTitle = State(initialValue: title)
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

    private func selectEpisode(_ pickcode: String) {
        let target = pickcode.isEmpty ? currentPickcode : pickcode
        guard target != currentPickcode else { return }
        guard let episode = episodes.first(where: { $0.pickcode == target }) else { return }
        saveProgress(force: true)
        playback.stop()
        didSkipOutro = false
        error = ""
        loading = true
        currentTitle = episode.title
        currentPickcode = episode.pickcode
    }

    // MARK: 加载

    private func load(pickcode target: String) async {
        guard visible, !Task.isCancelled else { return }
        let request = UUID()
        requestID = request
        let titleForLoad = currentTitle
        loading = true
        error = ""
        let cookie = Keychain.read("cookie115") ?? ""
        let client = API115(cookie: cookie)
        do {
            let resolved: URL
            if target == pickcode, requestID == request {
                resolved = url
            } else {
                resolved = try await client.downloadURL(pickcode: target)
            }
            guard requestID == request, !Task.isCancelled, currentPickcode == target else { return }
            let headers = PlaybackController.direct115Headers(cookie: cookie)
            let streamID = "pan115:\(target)"
            let refresher: () async throws -> URL = {
                try await API115(cookie: cookie).downloadURL(pickcode: target)
            }
            let streamRefresher: () async throws -> LocalStreamProxy.RenewedUpstream = {
                let fresh = try await API115(cookie: cookie).downloadURL(pickcode: target)
                return LocalStreamProxy.RenewedUpstream(url: fresh, headers: headers)
            }
            let start = startPosition(for: target)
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
            if let start, start > 10 {
                playback.notice = "从 \(PlaybackController.clock(start)) 继续播放"
            } else if start != nil {
                playback.notice = "已跳过片头 \(skipIntroSeconds) 秒"
            }
            if hold {
                await PlayerWindowController.shared.waitUntilRevealed()
                guard requestID == request, !Task.isCancelled else { return }
                playback.releaseRevealHold()
            }
        } catch {
            guard requestID == request, !Task.isCancelled else { return }
            loading = false
            self.error = NetworkErrorFormatter.message(for: error)
        }
    }

    private func retryCurrent() {
        guard !loading else { return }
        let target = currentPickcode
        requestID = UUID()
        Task { await load(pickcode: target) }
    }

    /// 续播点：优先恢复上次看到的位置，其次跳过片头
    private func startPosition(for pickcode: String) -> Double? {
        let saved = PlaybackHistoryStore.shared.resumePosition(for: pickcode)
        if resumeEnabled, saved > 10 { return saved }
        if skipIntroSeconds > 0 { return Double(skipIntroSeconds) }
        return nil
    }

    // MARK: 进度保存 / 跳过片尾

    private func handleCurrentTime(_ time: Double) {
        // 自动跳过片尾：距结尾还有 skipOutroSeconds 时跳到片尾前
        if !didSkipOutro, playback.playing, skipOutroSeconds > 0,
           playback.duration.isFinite, playback.duration > Double(skipOutroSeconds) + 2,
           time.isFinite, time > 0,
           time >= playback.duration - Double(skipOutroSeconds) {
            didSkipOutro = true
            playback.seek(to: max(0, playback.duration - 0.25))
            playback.notice = "已跳过片尾"
            return
        }
        if Date().timeIntervalSince(lastSavedAt) >= 10 {
            saveProgress(force: false)
        }
    }

    private func saveProgress(force: Bool) {
        guard visible, !currentPickcode.isEmpty else { return }
        guard playback.duration > 0, let position = playback.confirmedTime, position.isFinite else { return }
        guard force || Date().timeIntervalSince(lastSavedAt) >= 10 else { return }
        lastSavedAt = Date()
        if playback.ended || position > playback.duration - 30 {
            PlaybackHistoryStore.shared.markCompleted(pickcode: currentPickcode,
                                                      fileName: currentTitle,
                                                      duration: playback.duration)
            return
        }
        guard position > 15 else { return }
        PlaybackHistoryStore.shared.record(pickcode: currentPickcode,
                                           fileName: currentTitle,
                                           position: position,
                                           duration: playback.duration,
                                           allowRewind: !resumeEnabled || force)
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
