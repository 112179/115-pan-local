import Combine
import Foundation
import Network
import SwiftUI
import UIKit

/// 调试 MCP 服务的核心：固定端口、只绑定回环 127.0.0.1 的最小 HTTP/1.1 + MCP Streamable HTTP 服务器。
///
/// 设计要点：
/// - 非 actor 的 `@unchecked Sendable` 类，全部可变状态只在内部串行队列 `pan115.mcp` 上访问；
/// - Network 框架的回调（@Sendable）里不碰任何主线程 / UI 状态，只用 `DebugLog`（自带锁）和本类队列内状态；
/// - 每个响应都带 `Connection: close`，发完即关闭连接（Minis 的 MCP 客户端 httpx 支持这种写法）；
/// - 请求 / 响应都是普通 JSON（`Content-Type: application/json; charset=utf-8`），不开 SSE 流。
final class MCPHTTPServer: @unchecked Sendable {
    enum State: Sendable, Equatable {
        case ready
        case failed(String)
        case cancelled
    }

    static let port: UInt16 = 18315
    static let endpointPath = "/mcp"
    private static let maxBodyBytes = 1 << 20      // 1 MB
    private static let maxHeaderBytes = 64 << 10   // 64 KB
    private static let receiveChunk = 64 << 10

    /// 状态回调（在内部串行队列上调用；上层负责切回主线程）
    var onStateChange: (@Sendable (State) -> Void)?

    private let queue = DispatchQueue(label: "pan115.mcp")
    private let sessionID = UUID().uuidString
    private var listener: NWListener?
    private var listenerGeneration = 0
    private var connections: [ObjectIdentifier: MCPConnection] = [:]

    // MARK: 启停

    /// 启动监听；同步错误（参数非法等）直接抛出，端口占用 / 网络错误走 `onStateChange(.failed)`。
    func start() throws {
        let failure: Error? = queue.sync {
            do {
                try startLocked()
                return nil
            } catch {
                return error
            }
        }
        if let failure { throw failure }
    }

    /// 停止监听并关闭全部连接（幂等）
    func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func startLocked() throws {
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: Self.port) else { throw MCPHTTPServerError.invalidPort }
        listenerGeneration += 1
        let generation = listenerGeneration

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // 只绑定回环地址：其他设备 / 局域网都无法访问
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            self?.listenerStateChanged(state, generation: generation)
        }
        self.listener = listener
        DebugLog.shared.log("mcp", "starting listener on 127.0.0.1:\(Self.port)")
        listener.start(queue: queue)
    }

    private func stopLocked() {
        listenerGeneration += 1   // 让旧 listener 的回调失效
        if let listener {
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            self.listener = nil
            DebugLog.shared.log("mcp", "listener stopped")
        }
        closeAllConnections()
    }

    private func listenerStateChanged(_ state: NWListener.State, generation: Int) {
        guard generation == listenerGeneration else { return }
        switch state {
        case .ready:
            DebugLog.shared.log("mcp", "listener ready on 127.0.0.1:\(Self.port)")
            onStateChange?(.ready)
        case .failed(let error):
            DebugLog.shared.log("mcp", "listener failed: \(error.localizedDescription)")
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            closeAllConnections()
            onStateChange?(.failed(error.localizedDescription))
        case .cancelled:
            DebugLog.shared.log("mcp", "listener cancelled")
            listener = nil
            closeAllConnections()
            onStateChange?(.cancelled)
        case .waiting(let error):
            DebugLog.shared.log("mcp", "listener waiting: \(error.localizedDescription)")
        default:
            break
        }
    }

    // MARK: 连接

    /// 一条连接的状态（只在内部串行队列上读写）
    private final class MCPConnection: @unchecked Sendable {
        let connection: NWConnection
        var buffer = Data()
        var didRespond = false

        init(_ connection: NWConnection) {
            self.connection = connection
        }
    }

    private func accept(_ nw: NWConnection) {
        let ctx = MCPConnection(nw)
        connections[ObjectIdentifier(nw)] = ctx
        nw.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close(ctx)
            default:
                break
            }
        }
        nw.start(queue: queue)
        read(ctx)
    }

    private func close(_ ctx: MCPConnection) {
        connections.removeValue(forKey: ObjectIdentifier(ctx.connection))
        ctx.connection.stateUpdateHandler = nil
        ctx.connection.cancel()
    }

    private func closeAllConnections() {
        let all = Array(connections.values)
        connections.removeAll()
        for ctx in all {
            ctx.connection.stateUpdateHandler = nil
            ctx.connection.cancel()
        }
    }

    /// 接收数据直到拿到一个完整请求（头部 + Content-Length 指定的 body）
    private func read(_ ctx: MCPConnection) {
        ctx.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveChunk) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { ctx.buffer.append(data) }
            if let error {
                DebugLog.shared.log("mcp", "receive error: \(error.localizedDescription)")
                self.close(ctx)
                return
            }
            if let request = Self.parseRequest(ctx) {
                self.process(request, ctx)
                return
            }
            if ctx.buffer.count > Self.maxHeaderBytes + Self.maxBodyBytes {
                self.respond(ctx,
                             status: 413,
                             reason: "Payload Too Large",
                             contentType: "application/json; charset=utf-8",
                             body: Data("{\"error\":\"request too large\"}".utf8))
                return
            }
            if isComplete {
                self.close(ctx)
                return
            }
            self.read(ctx)
        }
    }

    // MARK: HTTP 解析

    private struct HTTPRequest {
        let method: String
        let target: String
        let path: String
        let contentLength: Int
        let body: Data
        let tooLarge: Bool
    }

    private static func parseRequest(_ ctx: MCPConnection) -> HTTPRequest? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = ctx.buffer.range(of: separator) else { return nil }
        let headerEndOffset = ctx.buffer.distance(from: ctx.buffer.startIndex, to: headerRange.upperBound)
        let headerData = ctx.buffer.subdata(in: ctx.buffer.startIndex..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { return nil }
        let method = parts[0].uppercased()
        let target = parts[1]

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { headers[name] = value }
        }

        var path = target
        if let schemeRange = target.range(of: "://") {
            // absolute-form（代理风格）请求行：只取路径部分
            let rest = target[schemeRange.upperBound...]
            if let slash = rest.firstIndex(of: "/") {
                path = String(rest[slash...])
            } else {
                path = "/"
            }
        }
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        if let fragment = path.firstIndex(of: "#") { path = String(path[..<fragment]) }

        let contentLength = max(0, Int(headers["content-length"] ?? "") ?? 0)
        if contentLength > maxBodyBytes {
            return HTTPRequest(method: method, target: target, path: path, contentLength: contentLength, body: Data(), tooLarge: true)
        }
        guard ctx.buffer.count >= headerEndOffset + contentLength else { return nil }

        let bodyStart = ctx.buffer.index(ctx.buffer.startIndex, offsetBy: headerEndOffset)
        let bodyEnd = ctx.buffer.index(bodyStart, offsetBy: contentLength)
        let body = ctx.buffer.subdata(in: bodyStart..<bodyEnd)
        return HTTPRequest(method: method, target: target, path: path, contentLength: contentLength, body: body, tooLarge: false)
    }

    // MARK: 路由

    private func process(_ request: HTTPRequest, _ ctx: MCPConnection) {
        if request.tooLarge {
            respond(ctx,
                    status: 413,
                    reason: "Payload Too Large",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"request body exceeds 1 MB\"}".utf8))
            return
        }
        switch request.method {
        case "OPTIONS":
            respond(ctx,
                    status: 204,
                    reason: "No Content",
                    contentType: nil,
                    body: Data(),
                    extraHeaders: [("Allow", "POST, GET, DELETE, OPTIONS")])
        case "GET":
            guard request.path == Self.endpointPath else { return notFound(ctx) }
            respond(ctx,
                    status: 405,
                    reason: "Method Not Allowed",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"SSE stream not supported; POST JSON-RPC to /mcp\"}".utf8),
                    extraHeaders: [("Allow", "POST, DELETE, OPTIONS")])
        case "DELETE":
            guard request.path == Self.endpointPath else { return notFound(ctx) }
            DebugLog.shared.log("mcp", "DELETE /mcp (session reset)")
            respond(ctx,
                    status: 200,
                    reason: "OK",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{}".utf8))
        case "POST":
            guard request.path == Self.endpointPath else { return notFound(ctx) }
            handleMCP(body: request.body, ctx: ctx)
        default:
            respond(ctx,
                    status: 405,
                    reason: "Method Not Allowed",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"method not allowed\"}".utf8),
                    extraHeaders: [("Allow", "POST, GET, DELETE, OPTIONS")])
        }
    }

    private func notFound(_ ctx: MCPConnection) {
        respond(ctx,
                status: 404,
                reason: "Not Found",
                contentType: "text/plain; charset=utf-8",
                body: Data("not found".utf8))
    }

    // MARK: MCP / JSON-RPC

    private func handleMCP(body: Data, ctx: MCPConnection) {
        guard let object = try? JSONSerialization.jsonObject(with: body, options: []),
              let message = object as? [String: Any] else {
            DebugLog.shared.log("mcp", "POST /mcp → -32700 parse error (\(body.count) bytes)")
            respondJSON(ctx, object: [
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32700, "message": "Parse error: body is not a JSON object"],
            ])
            return
        }

        let hasID = message.keys.contains("id")
        let rawID = message["id"]
        let idValue: Any = Self.jsonRPCID(rawID)
        guard let method = message["method"] as? String, !method.isEmpty else {
            DebugLog.shared.log("mcp", "POST /mcp → -32600 invalid request")
            respondJSON(ctx, object: [
                "jsonrpc": "2.0",
                "id": hasID ? idValue : NSNull(),
                "error": ["code": -32600, "message": "Invalid Request: missing method"],
            ])
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]

        if !hasID {
            // 通知（notifications/initialized 等）不返回 JSON-RPC 响应：HTTP 202 + 空 body
            DebugLog.shared.log("mcp", "notification \(method) → 202")
            respond(ctx, status: 202, reason: "Accepted", contentType: nil, body: Data())
            return
        }

        switch MCPProtocol.handle(method: method, params: params) {
        case .result(let result):
            DebugLog.shared.log("mcp", "\(method) → 200 id=\(Self.describeID(idValue))")
            respondJSON(ctx, object: [
                "jsonrpc": "2.0",
                "id": idValue,
                "result": result,
            ])
        case .error(let code, let message):
            DebugLog.shared.log("mcp", "\(method) → error \(code) id=\(Self.describeID(idValue))")
            respondJSON(ctx, object: [
                "jsonrpc": "2.0",
                "id": idValue,
                "error": ["code": code, "message": message],
            ])
        case .accepted:
            DebugLog.shared.log("mcp", "\(method) accepted (no content)")
            respond(ctx, status: 202, reason: "Accepted", contentType: nil, body: Data())
        }
    }

    /// JSON-RPC 的 id 只能是数字 / 字符串 / null，其他一律降级成 null
    private static func jsonRPCID(_ raw: Any?) -> Any {
        guard let raw else { return NSNull() }
        if raw is NSNull { return NSNull() }
        if let text = raw as? String { return text }
        if let number = raw as? NSNumber { return number }
        return NSNull()
    }

    private static func describeID(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return "?"
    }

    // MARK: 响应

    private func respondJSON(_ ctx: MCPConnection, object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            DebugLog.shared.log("mcp", "response encode failed")
            respond(ctx,
                    status: 500,
                    reason: "Internal Server Error",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"failed to encode response\"}".utf8))
            return
        }
        respond(ctx,
                status: 200,
                reason: "OK",
                contentType: "application/json; charset=utf-8",
                body: data)
    }

    private func respond(_ ctx: MCPConnection,
                         status: Int,
                         reason: String,
                         contentType: String?,
                         body: Data,
                         extraHeaders: [(String, String)] = []) {
        guard !ctx.didRespond else { return }
        ctx.didRespond = true

        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        for (name, value) in extraHeaders { head += "\(name): \(value)\r\n" }
        head += "Mcp-Session-Id: \(sessionID)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"

        var payload = Data(head.utf8)
        payload.append(body)

        ctx.connection.send(content: payload, completion: .contentProcessed { [weak self] error in
            if let error {
                DebugLog.shared.log("mcp", "send error: \(error.localizedDescription)")
            }
            self?.close(ctx)
        })
    }
}

enum MCPHTTPServerError: LocalizedError {
    case invalidPort

    var errorDescription: String? {
        switch self {
        case .invalidPort: return "无效的监听端口"
        }
    }
}

// MARK: - 上层 facade（主线程状态 + 前后台生命周期）

/// App 内的「MCP 调试服务」开关与生命周期管理（只在主线程使用）。
@MainActor
final class MCPDebugServer: ObservableObject {
    static let shared = MCPDebugServer()
    static let port: UInt16 = 18315
    static let endpointPath = "/mcp"
    static let settingKey = "debug.mcpEnabled"

    @Published private(set) var isRunning = false
    @Published private(set) var statusText = "未开启"

    /// App 内固定地址（只监听回环）
    var endpoint: String { "http://127.0.0.1:\(Self.port)\(Self.endpointPath)" }

    private let core = MCPHTTPServer()
    /// 用户是否希望服务在运行（由开关 / UserDefaults 决定）
    private var wantRunning = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private init() {
        core.onStateChange = { [weak self] state in
            Task { @MainActor in
                self?.apply(state)
            }
        }
    }

    /// 开关变化：开启则启动监听，关闭则停止
    func setEnabled(_ enabled: Bool) {
        wantRunning = enabled
        if enabled {
            startIfNeeded()
        } else {
            stopCore()
        }
    }

    /// 按 UserDefaults 里的开关同步状态；已运行且仍启用时不动
    func syncWithSetting() {
        let enabled = UserDefaults.standard.bool(forKey: Self.settingKey)
        wantRunning = enabled
        if enabled {
            if !isRunning { startIfNeeded() }
        } else if isRunning {
            stopCore()
        }
    }

    /// 前后台切换：回到前台重新同步（listener 被系统回收时可重启）；退到后台给约 30 秒存活窗口
    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            endBackgroundTask()
            syncWithSetting()
        case .background:
            if isRunning { beginBackgroundTask() }
        default:
            break
        }
    }

    // MARK: 内部

    private func startIfNeeded() {
        guard !isRunning else { return }
        do {
            try core.start()
            statusText = "启动中…"
        } catch {
            isRunning = false
            statusText = "启动失败：\(error.localizedDescription)"
            DebugLog.shared.log("mcp", "start failed: \(error.localizedDescription)")
        }
    }

    private func stopCore() {
        core.stop()
        if isRunning || statusText == "启动中…" {
            DebugLog.shared.log("mcp", "service stopped by toggle")
        }
        isRunning = false
        statusText = "未开启"
    }

    private func apply(_ state: MCPHTTPServer.State) {
        switch state {
        case .ready:
            if wantRunning {
                isRunning = true
                statusText = "运行中"
            } else {
                // 停止请求发出后 listener 才就绪：立即关掉，避免端口被占住
                core.stop()
                isRunning = false
                statusText = "未开启"
            }
        case .failed(let message):
            isRunning = false
            statusText = "启动失败：\(message)"
            // 失败后不再自动反复重试；用户重新开关或下次回到前台时会再试一次
            wantRunning = false
        case .cancelled:
            isRunning = false
            statusText = wantRunning ? "已停止（回到前台后重启）" : "未开启"
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Pan115MCPDebug") { [weak self] in
            // 过期回调不保证在主线程，回到主线程结束任务
            Task { @MainActor in
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        let task = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }
}
