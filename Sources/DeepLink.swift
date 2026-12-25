import Foundation
import Combine

/// URL Scheme 入口：`pan115local://add?url=<链接>`（可多个 url / urls / text 参数，换行分隔）。
/// 供 Shortcuts / 其他 App 把磁力、ed2k、115 分享链接等直接送进「新建云下载」。
enum DeepLink {
    static let scheme = "pan115local"

    static func addLinks(from url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        let host = (url.host ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let path = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        let route = host.isEmpty ? path : host
        guard route == "add" || route == "new" else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let keys: Set<String> = ["url", "urls", "link", "links", "text", "q", "seed"]
        var pieces: [String] = []
        for item in components.queryItems ?? [] where keys.contains(item.name.lowercased()) {
            if let value = item.value { pieces.append(value) }
        }
        let links = pieces
            .flatMap { $0.components(separatedBy: .newlines) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !links.isEmpty else { return nil }
        return links.joined(separator: "\n")
    }
}

/// 把收到的深链请求交给当前界面：登录后由 MainView 切到任务页，TasksView 消费并打开新建云下载。
@MainActor
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()

    struct PendingAdd: Identifiable, Equatable {
        let id = UUID()
        let seed: String
    }

    @Published private(set) var pendingAdd: PendingAdd?
    private var lastSeed = ""
    private var lastSubmitAt = Date.distantPast

    private init() {}

    func submit(seed: String) {
        let trimmed = seed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Gnoix 经典单开模式可能同时触发 scene 与 delegate 两条投递路径，短时间内相同内容只处理一次
        let now = Date()
        if trimmed == lastSeed, now.timeIntervalSince(lastSubmitAt) < 1.5 { return }
        lastSeed = trimmed
        lastSubmitAt = now
        pendingAdd = PendingAdd(seed: trimmed)
    }

    func consume(_ request: PendingAdd) {
        if pendingAdd?.id == request.id { pendingAdd = nil }
    }
}