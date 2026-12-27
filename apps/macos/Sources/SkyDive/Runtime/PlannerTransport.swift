import DiveCore
import Foundation

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var metricsHandler: (@Sendable (String) -> Void)?

    func setMetricsHandler(_ handler: (@Sendable (String) -> Void)?) {
        lock.lock()
        metricsHandler = handler
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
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
        let dnsMs = ms(tx.domainLookupStartDate, tx.domainLookupEndDate)
        let tcpMs = ms(tx.connectStartDate, tx.secureConnectionStartDate ?? tx.connectEndDate)
        let tlsMs = ms(tx.secureConnectionStartDate, tx.secureConnectionEndDate)
        let line = "NET method=\(method) proto=\(proto) reused=\(reused) dnsMs=\(dnsMs) tcpMs=\(tcpMs) tlsMs=\(tlsMs)"
        lock.lock()
        let handler = metricsHandler
        lock.unlock()
        handler?(line)
    }
}

/// Owns the warm connection pool used by fast decisions and asynchronous review.
@MainActor
final class PlannerTransport {
    // Single shared HTTP/2 multiplexing session for both foreground streaming and background
    // verification, with TLS session resumption preserved and zero disk cache/cookie overhead.
    private let httpDelegate = NoRedirectDelegate()
    let session: URLSession
    private var lastNetworkActivityMs: Double = 0
    private let warmupDebounceMs: Double = 25_000

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: httpDelegate, delegateQueue: nil)
    }

    func recordActivity() { lastNetworkActivityMs = monotonicMs() }

    func setMetricsHandler(_ handler: (@Sendable (String) -> Void)?) {
        httpDelegate.setMetricsHandler(handler)
    }

    func cancel(reason: String) {
        session.getAllTasks { tasks in
            let active = tasks.filter { $0.state == .running || $0.state == .suspended }
            if !active.isEmpty {
                RunLogger.appendLine("CANCEL_INFLIGHT_LLM reason=\(reason) tasks=\(active.count)")
                for task in active {
                    task.cancel()
                }
            }
        }
    }

    /// Lightweight non-billing TLS + HTTP/2 preconnect (debounced to once per 25s of inactivity)
    /// so Step 1 starts on an already-warm HTTP/2 connection instead of paying ~110ms cold handshake.
    func warmupConnections(force: Bool = false) {
        let now = monotonicMs()
        if !force && lastNetworkActivityMs > 0 && (now - lastNetworkActivityMs) < warmupDebounceMs {
            return
        }
        lastNetworkActivityMs = now
        var req = URLRequest(url: DeepSeekClient.endpoint, timeoutInterval: 4)
        req.httpMethod = "HEAD"
        session.dataTask(with: req) { _, _, _ in }.resume()
    }
}
