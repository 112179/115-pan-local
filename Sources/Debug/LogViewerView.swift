import SwiftUI
import UIKit

/// App 内日志查询页：查看本次运行期间记录的诊断日志与 API 请求（只含脱敏元数据），
/// 支持关键词筛选、复制和分享，方便排查问题后发给开发者。
struct LogViewerView: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case logs = "日志"
        case api = "API 请求"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .logs
    @State private var query = ""
    @State private var logs: [DebugLogEntry] = []
    @State private var apiRecords: [DebugAPIRecord] = []
    @State private var copiedMessage: String?

    /// 只有日志查询页打开时才需要接收日志刷新通知（DebugLog.postChange 检查此标志）
    nonisolated(unsafe) static var isOpen = false

    var body: some View {
        List {
            Section {
                Picker("查看", selection: $mode) {
                    ForEach(Mode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                .listRowBackground(Color.clear)
            }

            if mode == .logs {
                Section {
                    if filteredLogs.isEmpty {
                        Text(logs.isEmpty ? "暂无日志" : "没有匹配的日志")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(filteredLogs.enumerated()), id: \.offset) { _, entry in
                            logRow(entry)
                        }
                    }
                } header: {
                    Text("日志（显示 \(filteredLogs.count) / 共 \(logs.count) 条）")
                } footer: {
                    Text("日志只保存在本次运行内存中，重启 App 会清空；不含 Cookie、请求体或完整直链。")
                }
            } else {
                Section {
                    if filteredAPI.isEmpty {
                        Text(apiRecords.isEmpty ? "暂无 API 请求" : "没有匹配的 API 请求")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(filteredAPI.enumerated()), id: \.offset) { _, record in
                            apiRow(record)
                        }
                    }
                } header: {
                    Text("API 请求（显示 \(filteredAPI.count) / 共 \(apiRecords.count) 条）")
                } footer: {
                    Text("只记录请求方法、host / path、脱敏后的 query、状态码、耗时与错误；不记录 Cookie、请求头 / 请求体。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "搜索分类、关键词、路径或错误")
        .navigationTitle("日志查询")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                ShareLink(item: exportText) {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(exportText.isEmpty)
                Button {
                    UIPasteboard.general.string = exportText
                    let count = mode == .logs ? filteredLogs.count : filteredAPI.count
                    copiedMessage = "已复制 \(mode.rawValue) \(count) 条"
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .disabled(exportText.isEmpty)
                .accessibilityLabel("复制当前列表")
            }
        }
        .onAppear {
            Self.isOpen = true
            reload()
        }
        .onDisappear { Self.isOpen = false }
        .onReceive(NotificationCenter.default.publisher(for: .debugLogDidChange)) { _ in
            reload()
        }
        .alert("已复制", isPresented: Binding(get: { copiedMessage != nil },
                                              set: { if !$0 { copiedMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(copiedMessage ?? "")
        }
    }

    // MARK: - 行视图

    @ViewBuilder
    private func logRow(_ entry: DebugLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(timeText(entry.time))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(entry.category)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                Spacer()
            }
            Text(entry.message)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func apiRow(_ record: DebugAPIRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(timeText(record.time))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(record.method)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.primary)
                Text(record.outcome)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(outcomeColor(record.outcome))
                Spacer()
                Text("\(record.status) · \(record.durationMs)ms · \(byteText(record.bytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(requestLine(record))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let error = record.error, !error.isEmpty {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 数据

    private var filteredLogs: [DebugLogEntry] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let source = logs.reversed()
        guard !keyword.isEmpty else { return Array(source) }
        return source.filter {
            $0.category.lowercased().contains(keyword) || $0.message.lowercased().contains(keyword)
        }
    }

    private var filteredAPI: [DebugAPIRecord] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let source = apiRecords.reversed()
        guard !keyword.isEmpty else { return Array(source) }
        return source.filter { record in
            let haystack = [
                record.method,
                record.host,
                record.path,
                record.query,
                String(record.status),
                record.outcome,
                record.error ?? "",
            ].joined(separator: " ").lowercased()
            return haystack.contains(keyword)
        }
    }

    private var exportText: String {
        if mode == .logs {
            return filteredLogs.map { entry in
                "[\(timeText(entry.time))] [\(entry.category)] \(entry.message)"
            }.joined(separator: "\n")
        }
        return filteredAPI.map { record in
            var line = "[\(timeText(record.time))] \(record.method) \(record.outcome) status=\(record.status) \(record.durationMs)ms \(byteText(record.bytes)) \(requestLine(record))"
            if let error = record.error, !error.isEmpty {
                line += " error=\(error)"
            }
            return line
        }.joined(separator: "\n")
    }

    private func reload() {
        // 日志页打开期间查最近 200 条即可，避免每次通知都拷贝 2000 条并重排大量行
        logs = DebugLog.shared.logEntries(limit: 200)
        apiRecords = DebugLog.shared.apiRecords(limit: 100)
    }

    // MARK: - 格式化

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private func timeText(_ timestamp: Double) -> String {
        Self.timeFormatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    private func requestLine(_ record: DebugAPIRecord) -> String {
        var line = "\(record.host)\(record.path)"
        if !record.query.isEmpty { line += "?\(record.query)" }
        return line
    }

    private func outcomeColor(_ outcome: String) -> Color {
        switch outcome {
        case "ok": return .green
        case "http": return .orange
        case "cancelled": return .secondary
        default: return .red
        }
    }

    private func byteText(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes)B" }
        if bytes < 1024 * 1024 { return String(format: "%.1fKB", Double(bytes) / 1024) }
        return String(format: "%.1fMB", Double(bytes) / 1024 / 1024)
    }
}
