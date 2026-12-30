import SwiftUI
import UIKit
import Combine
import CoreGraphics

// MARK: - 从 HPlayer 播放器移植过来时，用它自己的小模块替代原 App 的专属功能
// 这里只放 pan115-local 没有、但 HPlayer 播放器代码会引用到的类型的最小实现。

// MARK: 环境/预览

enum InterfacePreview {
    static let active = false
    static var screen: String? { nil }
}

// MARK: 115 直连（只用到两个静态工具）

enum Direct115Client {
    static let userAgent = API115.userAgent

    static func is115CookieHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        let allowed = ["115.com", "115cdn.net", "115cdn.com", "115rc.com"]
        return allowed.contains { lower == $0 || lower.hasSuffix(".\($0)") }
    }

    static func cleanedCookieHeader(_ raw: String) -> String {
        raw.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { pair in
                guard let equals = pair.firstIndex(of: "=") else { return false }
                let name = String(pair[..<equals]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !name.isEmpty && !["path", "domain", "expires", "max-age", "samesite", "secure", "httponly", "priority"].contains(name)
            }
            .joined(separator: "; ")
    }
}

extension Notification.Name {
    static let hplayerVideoPlaybackWillStart = Notification.Name("app.hplayer.videoPlaybackWillStart")
}

extension Error {
    var userMessage: String { NetworkErrorFormatter.message(for: self) }
}

// MARK: 网络错误文案

enum NetworkErrorFormatter {
    static func message(for error: Error) -> String {
        if error is CancellationError { return "请求已取消" }
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            return description
        }
        return (error as NSError).localizedDescription
    }

    static func translateMediaEngineMessage(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        // 常见 mpv / FFmpeg 报错的中文提示
        let lower = text.lowercased()
        if lower.contains("timed out") || lower.contains("timeout") { return "连接超时" }
        if lower.contains("connection refused") { return "连接被拒绝" }
        if lower.contains("connection reset") { return "连接被重置" }
        if lower.contains("failed to open") || lower.contains("failed to resolve") { return "无法打开播放地址" }
        if lower.contains("no route to host") { return "网络不可达" }
        return text
    }

    static func localizeRawMessage(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: 续播封面占位（pan115 的继续观看用另一套记录）

@MainActor
final class PlaybackFrameStore {
    static let shared = PlaybackFrameStore()
    private init() {}
    func ingest(image: CGImage, for key: String) {}
    func ingest(file: URL, for key: String) {}
    func cachedImage(for key: String) -> UIImage? { nil }
}

// MARK: 投屏占位（pan115 暂无投屏）

struct CastResolvedStream {
    let url: URL
    let headers: [String: String]
}

struct CastDevice: Identifiable, Hashable {
    let id: String
    let name: String
    init(id: String = UUID().uuidString, name: String = "") {
        self.id = id
        self.name = name
    }
}

struct CastMediaDescriptor {
    let url: URL
    let localProxyURL: URL?
    let title: String
    let headers: [String: String]
    let position: Double
    let duration: Double
    let subtitleFileURL: URL?
    let isTorrentStream: Bool
}

enum AirPlayCastController {
    static func isAirPlayNativelySupported(url: URL) -> Bool { false }
}

final class DLNADiscovery: ObservableObject {
    func stopScan() {}
}

final class CastManager: ObservableObject {
    @Published var isCasting = false
    @Published var ended = false
    @Published var notice = ""
    let discovery = DLNADiscovery()

    var onStartedCasting: (() -> Void)?
    var onPositionSync: ((Double, Double) -> Void)?
    var onStoppedCasting: ((Bool, Double?) -> Void)?

    func castToDLNA(_ device: CastDevice, media: CastMediaDescriptor) async {}
    func prepareAirPlay(media: CastMediaDescriptor,
                        fallbackResolver: (() async -> CastResolvedStream?)?) async -> Bool { false }
    func cancelPendingAirPlay() {}
    func stopCasting(resumeLocal: Bool) {
        isCasting = false
        onStoppedCasting?(resumeLocal, nil)
    }
    func retry(fallbackResolver: (() async -> CastResolvedStream?)?) async {}
    func updateMedia(_ media: CastMediaDescriptor,
                     fallbackResolver: (() async -> CastResolvedStream?)?) async {}
}

struct CastDevicePickerView: View {
    @ObservedObject var castManager: CastManager
    @ObservedObject var discovery: DLNADiscovery
    let isLandscape: Bool
    let mediaTitle: String
    let isMKVOrUnsupportedAirPlay: Bool
    let onSelectDLNA: (CastDevice) -> Void
    let onPrepareAirPlay: () async -> Bool
    let onClose: () -> Void

    var body: some View { EmptyView() }
}

struct CastRemoteOverlayView: View {
    @ObservedObject var castManager: CastManager
    let landscape: Bool
    let insets: EdgeInsets
    let title: String
    let items: [PlaybackListItem]
    let selectedID: String
    let qualities: [PlaybackChoice]
    let selectedQuality: String
    var selectedQualityID: String = ""
    let hasPrevious: Bool
    let hasNext: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onSelectEpisode: (String) -> Void
    let onOpenQuality: () -> Void
    let onSelectQuality: (String) -> Void
    let onSwitchDevice: () -> Void
    let onRetry: () -> Void
    let onExitCasting: () -> Void
    let onToggleOrientation: () -> Void
    let onClosePlayer: () -> Void

    var body: some View { EmptyView() }
}

// MARK: 弹幕 / 评论占位（pan115 暂无弹幕）

final class DanmakuStore: ObservableObject {
    var canSend: Bool { false }
}

enum PlayerInfoTab: String, CaseIterable, Identifiable {
    case intro, comments
    var id: String { rawValue }
    var title: String {
        switch self {
        case .intro: return "简介"
        case .comments: return "评论"
        }
    }
}

struct DanmakuOverlay: View {
    @ObservedObject var store: DanmakuStore
    let time: Double
    let playing: Bool
    let rate: Double
    var body: some View { EmptyView() }
}

struct DanmakuSettingsPanel: View {
    @ObservedObject var store: DanmakuStore
    var bottomInset: CGFloat = 0
    let onClose: () -> Void
    var body: some View { EmptyView() }
}

struct DanmakuInputPill: View {
    var compact = false
    let action: () -> Void
    var body: some View { EmptyView() }
}

struct PlayerDanmakuButton: View {
    @ObservedObject var store: DanmakuStore
    var body: some View { EmptyView() }
}

struct PlayerInfoTabBar: View {
    @Binding var selection: PlayerInfoTab
    var showsComments = true
    var danmaku: DanmakuStore?
    var onComposeDanmaku: () -> Void = {}
    var onDanmakuSettings: () -> Void = {}
    var body: some View { EmptyView() }
}

struct AnimeCommentsView: View {
    let vid: Int
    var bottomInset: CGFloat = 0
    var allowsCompose: Bool = true
    var inPlayer = false
    var body: some View { EmptyView() }
}

enum SocialComposerTarget: Identifiable, Equatable {
    case danmaku
    var id: String { "danmaku" }
}

struct SocialComposer: View {
    let target: SocialComposerTarget
    var danmaku: DanmakuStore? = nil
    var currentTime: () -> Double = { 0 }
    var scheme: ColorScheme? = nil
    let onClose: () -> Void
    var body: some View { EmptyView() }
}

// MARK: 动漫账号（登录提示占位）

final class AnimeAccount: ObservableObject {
    static let shared = AnimeAccount()
    var isSignedIn: Bool { false }
}

extension View {
    func animeSignInSheet(isPresented: Binding<Bool>) -> some View { self }
}

// MARK: 在线字幕的片名解析（最小实现，只满足字幕搜索查询拼接）

enum AVCatalogCode {
    static func extract(_ value: String) -> String? {
        let pattern = #"(?i)(?<![A-Za-z0-9])([A-Za-z]{2,6})[-_ ]?(\d{2,5})(?![0-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              match.numberOfRanges >= 3,
              let g1 = Range(match.range(at: 1), in: value),
              let g2 = Range(match.range(at: 2), in: value) else { return nil }
        return "\(value[g1].uppercased())-\(value[g2])"
    }
}

enum MediaNameParser {
    struct ParsedName: Equatable, Sendable {
        var raw: String
        var title: String
        var chineseTitle: String?
        var latinTitle: String?
        var season: Int?
        var episode: Int?
        var searchTitles: [String]
        var looksLikeSeries: Bool
    }

    private static let episodePattern = #"(?i)S(\d{1,2})E(\d{1,3})|第\s*(\d{1,4})\s*[集话話]|EP?(\d{1,4})"#

    static func parse(_ raw: String) -> ParsedName {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = trimmed
        if let dot = name.lastIndex(of: "."), name[dot...].count <= 6 {
            name = String(name[..<dot])
        }
        var season: Int?
        var episode: Int?
        if let regex = try? NSRegularExpression(pattern: episodePattern) {
            let ns = name as NSString
            if let m = regex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)) {
                for group in 1...4 where m.range(at: group).location != NSNotFound {
                    let value = Int(ns.substring(with: m.range(at: group)))
                    if group == 1 { season = value }
                    else if group == 2 { episode = value }
                    else if episode == nil { episode = value }
                }
            }
        }
        let hasCJK = name.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        var parts: [String] = []
        var chinese: String?
        var latin: String?
        for piece in name.split(whereSeparator: { ". _-".contains($0) }).map(String.init) where !piece.isEmpty {
            let isCJK = piece.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
            if isCJK, chinese == nil { chinese = piece }
            else if !isCJK, piece.count > 1, latin == nil, Int(piece) == nil { latin = piece }
        }
        parts = [chinese, latin].compactMap { $0 }
        let looksLikeSeries = episode != nil || season != nil || trimmed.contains("第") || trimmed.uppercased().contains("S0")
        return ParsedName(
            raw: trimmed,
            title: name,
            chineseTitle: chinese,
            latinTitle: latin,
            season: season,
            episode: episode,
            searchTitles: parts.isEmpty ? [name] : parts,
            looksLikeSeries: looksLikeSeries
        )
    }

    static func cacheKey(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static var _hasCJKPlaceholder: Bool { true }
}

// MARK: 导航栏状态占位类型（Theme 里引用了 HPlayer 的自定义导航栏结构）

struct DirectorySelectionToolbar: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) { EmptyView() }
    }
}

struct DirectoryToolbar {
    var selection: DirectorySelectionToolbar?
    init(selection: DirectorySelectionToolbar? = nil) { self.selection = selection }
}
