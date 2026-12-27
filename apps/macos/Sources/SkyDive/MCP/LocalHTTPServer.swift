import Foundation
import Network
import DiveCore

struct LocalHTTPRequest: Sendable {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data
}

/// Minimal HTTP/1.1 loopback-only server built on Network.framework (`NWListener`).
/// Strictly binds to `127.0.0.1`, buffers full HTTP requests (including Content-Length bodies),
/// and closes connections cleanly after each response for predictable stateless Streamable HTTP.
final class LocalHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (LocalHTTPRequest) async -> MCPHTTPResponse

    private let host: String
    private let requestedPort: UInt16
    private let handler: Handler
    private let queue = DispatchQueue(label: "local.skydive.mcp.http", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var _actualPort: UInt16 = 0
    private let log: @Sendable (String) -> Void

    var actualPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _actualPort
    }

    init(
        host: String = MCPProtocol.defaultHost,
        port: UInt16 = MCPProtocol.defaultPort,
        log: @escaping @Sendable (String) -> Void = { _ in },
        handler: @escaping Handler
    ) {
        self.host = host
        self.requestedPort = port
        self.log = log
        self.handler = handler
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options
        ipOptions?.version = .v4
        let nwPort: NWEndpoint.Port = requestedPort == 0 ? .any : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)

        let listener = try NWListener(using: params)
        lock.withLock { self.listener = listener }

        return try await withCheckedThrowingContinuation { cont in
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                private let cont: CheckedContinuation<UInt16, Error>
                init(_ cont: CheckedContinuation<UInt16, Error>) { self.cont = cont }
                func finish(_ result: Result<UInt16, Error>) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    cont.resume(with: result)
                }
            }
            let gate = ResumeGate(cont)

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let bound = listener.port?.rawValue ?? self?.requestedPort ?? 0
                    self?.lock.lock()
                    self?._actualPort = bound
                    self?.lock.unlock()
                    self?.log("MCP HTTP listening on http://\(self?.host ?? "127.0.0.1"):\(bound)/mcp")
                    gate.finish(.success(bound))
                case .failed(let err):
                    self?.log("MCP HTTP listener failed: \(err.localizedDescription)")
                    gate.finish(.failure(err))
                case .cancelled:
                    gate.finish(.failure(CancellationError()))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }

            listener.start(queue: queue)
        }
    }

    func stop() {
        lock.lock()
        let l = listener
        listener = nil
        _actualPort = 0
        lock.unlock()
        l?.cancel()
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn: conn, buffer: Data())
    }

    private func readRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if let error {
                self.log("MCP HTTP read error: \(error.localizedDescription)")
                conn.cancel()
                return
            }
            var nextBuffer = buffer
            if let data, !data.isEmpty {
                nextBuffer.append(data)
            }
            if nextBuffer.count > 16 * 1024 * 1024 {
                self.send(
                    MCPHTTPResponse(status: 413, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"payload_too_large\"}".utf8)),
                    over: conn
                )
                return
            }

            switch Self.tryParseHTTPRequest(from: nextBuffer) {
            case .complete(let request):
                Task {
                    let response = await self.handler(request)
                    self.send(response, over: conn)
                }
            case .incomplete:
                if isComplete {
                    conn.cancel()
                } else {
                    self.readRequest(conn: conn, buffer: nextBuffer)
                }
            case .invalid(let reason):
                self.send(
                    MCPHTTPResponse(status: 400, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"\(reason)\"}".utf8)),
                    over: conn
                )
            }
        }
    }

    private enum ParseResult {
        case incomplete
        case complete(LocalHTTPRequest)
        case invalid(String)
    }

    private static let headerDelimiter = Data([13, 10, 13, 10]) // \r\n\r\n

    private static func tryParseHTTPRequest(from data: Data) -> ParseResult {
        guard let sepRange = data.range(of: headerDelimiter) else {
            return .incomplete
        }
        let headerData = data[..<sepRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid("invalid_headers")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .invalid("missing_request_line") }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return .invalid("bad_request_line") }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty { headers[k] = v }
        }

        let bodySlice = data[sepRange.upperBound...]
        let body: Data
        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            guard let decoded = decodeChunkedBody(Data(bodySlice)) else {
                return .incomplete
            }
            body = decoded
        } else {
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            if bodySlice.count < contentLength {
                return .incomplete
            }
            body = Data(bodySlice.prefix(contentLength))
        }

        let (path, queryItems) = splitTarget(rawTarget)
        return .complete(LocalHTTPRequest(method: method, path: path, queryItems: queryItems, headers: headers, body: body))
    }

    private static func decodeChunkedBody(_ raw: Data) -> Data? {
        var idx = raw.startIndex
        var out = Data()
        let crlf = Data([13, 10])
        while true {
            guard let lineEnd = raw.range(of: crlf, in: idx..<raw.endIndex) else { return nil }
            guard let sizeStr = String(data: raw[idx..<lineEnd.lowerBound], encoding: .ascii)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  let size = Int(sizeStr, radix: 16) else { return nil }
            idx = lineEnd.upperBound
            if size == 0 {
                guard raw.distance(from: idx, to: raw.endIndex) >= 2 else { return nil }
                return out
            }
            guard raw.distance(from: idx, to: raw.endIndex) >= size + 2 else { return nil }
            out.append(raw[idx..<raw.index(idx, offsetBy: size)])
            idx = raw.index(idx, offsetBy: size + 2)
        }
    }

    private static func splitTarget(_ raw: String) -> (String, [String: String]) {
        guard let comps = URLComponents(string: "http://127.0.0.1" + (raw.hasPrefix("/") ? raw : "/" + raw)) else {
            return (raw, [:])
        }
        var items: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            items[item.name] = item.value ?? ""
        }
        return (comps.path.isEmpty ? "/" : comps.path, items)
    }

    private func send(_ response: MCPHTTPResponse, over conn: NWConnection) {
        let reason = Self.reasonPhrase(for: response.status)
        var lines = ["HTTP/1.1 \(response.status) \(reason)"]
        var merged = response.headers
        merged["Content-Length"] = "\(response.body.count)"
        merged["Connection"] = "close"
        merged["Cache-Control"] = "no-store"
        for (k, v) in merged.sorted(by: { $0.key < $1.key }) {
            lines.append("\(k): \(v)")
        }
        var wire = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        wire.append(response.body)
        conn.send(content: wire, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        default: return "OK"
        }
    }
}
