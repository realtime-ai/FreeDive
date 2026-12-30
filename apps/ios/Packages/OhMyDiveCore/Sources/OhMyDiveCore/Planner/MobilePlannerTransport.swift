import Foundation

/// 捕获每次请求的底层网络协议、连接复用与 DNS/TCP/TLS 耗时（对齐 Mac 端 `PlannerTransport`）。
public struct NetworkTransactionMetrics: Equatable, Sendable {
    public let method: String
    public let networkProtocol: String
    public let isReusedConnection: Bool
    public let dnsMs: Int
    public let tcpMs: Int
    public let tlsMs: Int

    public var logLine: String {
        "NET method=\(method) proto=\(networkProtocol) reused=\(isReusedConnection) dnsMs=\(dnsMs) tcpMs=\(tcpMs) tlsMs=\(tlsMs)"
    }
}

private final class NoRedirectMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var metricsHandler: (@Sendable (NetworkTransactionMetrics) -> Void)?
    private var lastMetrics: NetworkTransactionMetrics?

    func setMetricsHandler(_ handler: (@Sendable (NetworkTransactionMetrics) -> Void)?) {
        lock.lock()
        metricsHandler = handler
        lock.unlock()
    }

    func latestMetrics() -> NetworkTransactionMetrics? {
        lock.lock()
        defer { lock.unlock() }
        return lastMetrics
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let tx = metrics.transactionMetrics.last else { return }
        let method = tx.request.httpMethod ?? "GET"
        let proto = tx.networkProtocolName ?? "unknown"
        let reused = tx.isReusedConnection
        func ms(_ start: Date?, _ end: Date?) -> Int {
            guard let start, let end else { return 0 }
            return max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
        }
        let snapshot = NetworkTransactionMetrics(
            method: method,
            networkProtocol: proto,
            isReusedConnection: reused,
            dnsMs: ms(tx.domainLookupStartDate, tx.domainLookupEndDate),
            tcpMs: ms(tx.connectStartDate, tx.secureConnectionStartDate ?? tx.connectEndDate),
            tlsMs: ms(tx.secureConnectionStartDate, tx.secureConnectionEndDate)
        )
        lock.lock()
        lastMetrics = snapshot
        let handler = metricsHandler
        lock.unlock()
        handler?(snapshot)
    }
}

/// 移动端专用 HTTP/2 长连接传输池（对齐 Mac 端 `apps/macos/Sources/SkyDive/Runtime/PlannerTransport.swift`）：
/// 1. 使用 `.default` 配置但关闭缓存与 Cookie，保留 TLS 1.3 会话票据复用与 HTTP/2 多路复用；
/// 2. 对实际 Chat Completions 接口发 `HEAD` 预热，25 秒内自动防抖合并；
/// 3. 采集 `URLSessionTaskMetrics` 验证 `h2` 复用与冷/热握手耗时，并支持急停即时取消在途请求。
public final class MobilePlannerTransport: HTTPTransport, @unchecked Sendable {
    public static let shared = MobilePlannerTransport()

    private let httpDelegate = NoRedirectMetricsDelegate()
    public let session: URLSession
    private let lock = NSLock()
    private var lastNetworkActivity: Date?
    private let warmupDebounceSeconds: TimeInterval

    public init(warmupDebounceSeconds: TimeInterval = 25.0) {
        self.warmupDebounceSeconds = warmupDebounceSeconds
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: cfg, delegate: httpDelegate, delegateQueue: nil)
    }

    public func setMetricsHandler(_ handler: (@Sendable (NetworkTransactionMetrics) -> Void)?) {
        httpDelegate.setMetricsHandler(handler)
    }

    public var latestMetrics: NetworkTransactionMetrics? {
        httpDelegate.latestMetrics()
    }

    public func recordActivity(at date: Date = Date()) {
        lock.lock()
        lastNetworkActivity = date
        lock.unlock()
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        recordActivity()
        return try await session.data(for: request)
    }

    public func streamLines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        recordActivity()
        let (bytes, response) = try await session.bytes(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw PlannerConnectionError.malformedResponse
        }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (stream, httpResp)
    }

    /// 轻量无计费 TLS + HTTP/2 预连接：直接命中实际 `chat/completions` 路径，25 秒内合并防抖。
    public func warmupConnections(to endpoint: URL, force: Bool = false) {
        let now = Date()
        lock.lock()
        if !force, let last = lastNetworkActivity, now.timeIntervalSince(last) < warmupDebounceSeconds {
            lock.unlock()
            return
        }
        lastNetworkActivity = now
        lock.unlock()

        var req = URLRequest(url: endpoint, timeoutInterval: 4)
        req.httpMethod = "HEAD"
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    public func cancelInFlight(reason: String) {
        _ = reason
        session.getAllTasks { tasks in
            for task in tasks where task.state == .running || task.state == .suspended {
                task.cancel()
            }
        }
    }
}
