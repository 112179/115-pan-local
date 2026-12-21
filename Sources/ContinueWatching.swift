import SwiftUI

/// 云盘根目录「继续观看」的取数规则。
///
/// 只读取 `PlaybackHistoryStore.shared.entries` 里当前账号的记录，按最近更新时间倒序，
/// 只保留还能续播的（未看完、位置有效），最多展示 `maxItems` 条。
/// 不解析直链，也不修改目录列表的 items / total / offset / 排序。
enum ContinueWatching {
    /// 首页最多展示条数（需求要求 3~5 条，这里取上限 5）
    static let maxItems = 5

    /// 从当前账号的历史记录里挑出「继续观看」条目
    static func entries(from all: [PlaybackHistoryEntry],
                        limit: Int = ContinueWatching.maxItems) -> [PlaybackHistoryEntry] {
        guard limit > 0 else { return [] }
        return Array(all.filter { $0.canResume }.prefix(limit))
    }

    /// 是否应显示「继续观看」区块（仅云盘根目录、非搜索态、当前账号有历史记录）
    static func shouldShow(cid: String, searching: Bool, entries: [PlaybackHistoryEntry]) -> Bool {
        cid == "0" && !searching && !entries.isEmpty
    }
}

/// 首页「继续观看」单行：进度环 + 标题 + 进度文案。
struct ContinueWatchingRow: View {
    let entry: PlaybackHistoryEntry

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .stroke(Color.accentColor.opacity(0.18), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: max(0.02, min(1, entry.progress)))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(entry.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}
