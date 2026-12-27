import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ScreenCaptureKit
import DiveCore

// MARK: - Live OhMyDive MCP Tool Executor

final class LiveMCPExecutor: MCPToolExecuting, @unchecked Sendable {
    private weak var session: SkyDiveSession?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(session: SkyDiveSession) {
        self.session = session
    }

    func runDesktopTask(_ request: MCPRunTaskRequest) async -> MCPToolOutcome {
        guard let session else {
            return MCPToolOutcome(
                ok: false,
                text: "OhMyDive session is unavailable.",
                structured: ["error": .string("session_unavailable")],
                errorCode: "session_unavailable"
            )
        }

        // Interrupt, wait, or reject if another task is running.
        let busy = await MainActor.run { session.isWorking }
        if busy {
            if request.interruptIfBusy {
                await MainActor.run {
                    session.stop(reason: "已被新的外部指令打断并切换", expandPanel: false)
                }
                await session.waitForPreviousRun()
            } else if !request.waitIfBusy {
                return MCPToolOutcome(
                    ok: false,
                    text: "OhMyDive is currently running another desktop task. Wait for it to finish, pass interrupt_if_busy=true, or call stop_task first.",
                    structured: ["error": .string("task_busy")],
                    errorCode: "task_busy"
                )
            } else {
                await session.waitForPreviousRun()
            }
        }

        // Optional app launch in background if requested and not yet running.
        if let appName = request.app, !appName.isEmpty {
            await Self.ensureAppRunningIfInstalled(appName)
        }

        let composedGoal = Self.composeGoal(request)
        let result = await session.runExternalMCPTask(
            goal: composedGoal,
            clientName: request.clientName,
            maxSteps: request.maxSteps,
            continueConversation: request.continueConversation || request.interruptIfBusy
        )

        var screenshot: MCPImageAttachment? = nil
        if request.includeScreenshot {
            screenshot = await captureScreenshot(app: request.app, maxWidth: 1024)
        }

        var summaryLines: [String] = []
        summaryLines.append(result.ok ? "已完成：\(result.message)" : "未完成（\(result.phase)）：\(result.message)")
        if result.steps > 0 {
            summaryLines.append("执行步数：\(result.steps) 步 · 耗时：\(result.durationMs) ms")
        }
        if !result.stepSummaries.isEmpty {
            let tail = result.stepSummaries.suffix(8).enumerated().map { "  \($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            summaryLines.append("关键步骤：\n\(tail)")
        }

        return MCPToolOutcome(
            ok: result.ok,
            text: summaryLines.joined(separator: "\n"),
            structured: [
                "phase": .string(result.phase),
                "message": .string(result.message),
                "client": .string(request.clientName),
                "steps": .int(result.steps),
                "duration_ms": .int(result.durationMs),
                "tokens": .int(result.tokens),
                "trajectory": .array(result.stepSummaries.map(JSONValue.string))
            ],
            image: screenshot,
            errorCode: result.ok ? nil : result.errorCode
        )
    }

    func inspectScreen(_ request: MCPInspectRequest) async -> MCPToolOutcome {
        guard CGPreflightScreenCaptureAccess() else {
            return MCPToolOutcome(
                ok: false,
                text: "OhMyDive 缺少「屏幕录制」权限，请在系统设置中授权后重试。",
                structured: ["error": .string("screen_recording_permission_required")],
                errorCode: "permission_denied"
            )
        }

        do {
            let snapshot = try await WindowLocator.listDisplaysAndWindows()
            let myPID = ProcessInfo.processInfo.processIdentifier
            let externalWindows = snapshot.windows.filter { $0.pid != myPID }

            var targetWindow: WindowDescriptor?
            if let appFilter = request.app, !appFilter.isEmpty {
                let norm = MCPExternalGuard.normalizeAppIdentifier(appFilter)
                targetWindow = externalWindows.first { w in
                    MCPExternalGuard.normalizeAppIdentifier(w.appName) == norm ||
                    w.appName.lowercased().contains(norm) ||
                    (NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier?.lowercased() == norm)
                }
            }
            if targetWindow == nil {
                let lastPID = await MainActor.run { session?.lastExternalPID }
                if let lastPID {
                    targetWindow = externalWindows.first(where: { $0.pid == lastPID })
                }
            }
            if targetWindow == nil {
                targetWindow = externalWindows.first
            }

            let openWindowList = externalWindows.prefix(12).map { w -> String in
                w.title.isEmpty ? w.appName : "\(w.appName): \"\(w.title)\""
            }

            var axLines: [String] = []
            var visibleSummary = ""
            if let win = targetWindow, AXIsProcessTrusted() {
                let ax = await Task.detached(priority: .userInitiated) {
                    AccessibilityReader.snapshot(
                        pid: win.pid,
                        fallbackRect: win.frame,
                        maxElements: 60,
                        query: request.query ?? "",
                        budgetMs: 220
                    )
                }.value
                visibleSummary = ax.visibleTextSummary
                axLines = ax.elements.prefix(40).map(\.model.promptLine)
            }

            var image: MCPImageAttachment? = nil
            if request.includeScreenshot {
                image = await captureScreenshot(app: request.app, preferredWindowID: targetWindow?.id, maxWidth: request.maxWidth)
            }

            var lines: [String] = []
            if let win = targetWindow {
                lines.append("当前观察窗口：\(win.appName)\(win.title.isEmpty ? "" : " — \(win.title)")")
            } else {
                lines.append("当前未发现可观察的外部应用窗口。")
            }
            if !openWindowList.isEmpty {
                lines.append("桌面窗口列表（前台优先）：\(openWindowList.joined(separator: " | "))")
            }
            if !visibleSummary.isEmpty {
                lines.append("可见文本摘要：\n\(visibleSummary.prefix(2000))")
            }
            if !axLines.isEmpty {
                lines.append("关键界面控件（前 \(axLines.count) 项）：\n\(axLines.joined(separator: "\n"))")
            } else if !AXIsProcessTrusted() {
                lines.append("提示：未授予辅助功能权限，仅返回窗口列表与截图。")
            }

            return MCPToolOutcome(
                ok: true,
                text: lines.joined(separator: "\n\n"),
                structured: [
                    "app": targetWindow.map { .string($0.appName) } ?? .null,
                    "window_title": targetWindow.map { .string($0.title) } ?? .null,
                    "windows": .array(openWindowList.map(JSONValue.string)),
                    "visible_text": .string(String(visibleSummary.prefix(4000))),
                    "elements_count": .int(axLines.count),
                    "ax_trusted": .bool(AXIsProcessTrusted()),
                    "client": .string(request.clientName)
                ],
                image: image
            )
        } catch {
            return MCPToolOutcome(
                ok: false,
                text: "屏幕读取失败：\(error.localizedDescription)",
                structured: ["error": .string(error.localizedDescription)],
                errorCode: "inspect_failed"
            )
        }
    }

    func stopTask(reason: String?, clientName: String) async -> MCPToolOutcome {
        guard let session else {
            return MCPToolOutcome(
                ok: false,
                text: "OhMyDive session is unavailable.",
                structured: ["stopped": .bool(false)],
                errorCode: "session_unavailable"
            )
        }
        let wasWorking = await MainActor.run { () -> Bool in
            let working = session.isWorking
            if working {
                let msg = (reason?.isEmpty == false) ? reason! : "已由外部 Agent（\(clientName)）停止任务"
                session.stop(reason: msg, expandPanel: false)
            }
            return working
        }
        return MCPToolOutcome(
            ok: true,
            text: wasWorking ? "已立即停止当前正在运行的 OhMyDive 任务。" : "当前没有正在运行的任务。",
            structured: [
                "stopped": .bool(wasWorking),
                "client": .string(clientName)
            ]
        )
    }

    private func captureScreenshot(app: String?, preferredWindowID: CGWindowID? = nil, maxWidth: Int) async -> MCPImageAttachment? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let myPID = ProcessInfo.processInfo.processIdentifier

            let filter: SCContentFilter
            let width: Int
            let height: Int

            if let winID = preferredWindowID,
               let scWin = content.windows.first(where: { $0.windowID == winID }) {
                filter = SCContentFilter(desktopIndependentWindow: scWin)
                width = max(1, Int(scWin.frame.width * 2))
                height = max(1, Int(scWin.frame.height * 2))
            } else if let app, !app.isEmpty,
                      let scWin = content.windows.first(where: { w in
                          guard w.owningApplication?.processID != myPID else { return false }
                          let name = w.owningApplication?.applicationName ?? ""
                          let bid = w.owningApplication?.bundleIdentifier ?? ""
                          let norm = MCPExternalGuard.normalizeAppIdentifier(app)
                          return MCPExternalGuard.normalizeAppIdentifier(name) == norm ||
                                 bid.lowercased() == norm ||
                                 name.lowercased().contains(norm)
                      }) {
                filter = SCContentFilter(desktopIndependentWindow: scWin)
                width = max(1, Int(scWin.frame.width * 2))
                height = max(1, Int(scWin.frame.height * 2))
            } else if let display = content.displays.first {
                let excluded = content.applications.filter { $0.processID == myPID }
                filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
                width = max(1, display.width)
                height = max(1, display.height)
            } else {
                return nil
            }

            let cfg = SCStreamConfiguration()
            let scale = min(1.0, Double(maxWidth) / Double(max(1, width)))
            cfg.width = max(1, Int(Double(width) * scale))
            cfg.height = max(1, Int(Double(height) * scale))
            cfg.showsCursor = false

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let jpeg = try CapturedFrame.encodeJPEG(
                image: cgImage,
                context: ciContext,
                maxWidth: CGFloat(maxWidth),
                quality: 0.72
            )
            return MCPImageAttachment(
                base64Data: jpeg.base64EncodedString(),
                mimeType: "image/jpeg",
                width: cgImage.width,
                height: cgImage.height
            )
        } catch {
            RunLogger.appendLine("MCP screenshot failed: \(error.localizedDescription)")
            return nil
        }
    }

    private static func composeGoal(_ request: MCPRunTaskRequest) -> String {
        var parts: [String] = []
        if let app = request.app, !app.isEmpty {
            parts.append("目标应用：\(app)")
        }
        parts.append(request.goal)
        if let ctx = request.context, !ctx.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("补充信息：\n\(ctx)")
        }
        return parts.joined(separator: "\n")
    }

    private static func ensureAppRunningIfInstalled(_ appNameOrID: String) async {
        let lower = appNameOrID.lowercased()
        let alreadyRunning = NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier?.lowercased() == lower ||
            app.localizedName?.lowercased() == lower
        }
        if alreadyRunning { return }

        let url: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appNameOrID)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: appNameOrID.lowercased())
        if let url {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            try? await Task.sleep(for: .milliseconds(250))
            return
        }

        // Fall back to `open -g -a <name>` in background.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-a", appNameOrID]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        if (try? proc.run()) != nil {
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}

// MARK: - Deterministic Mock Executor (for WorkBuddy Simulator & CI Verification)

actor MockMCPExecutor: MCPToolExecuting {
    private var activeTaskRef: Task<Void, Never>?
    private var activeGoal: String?

    /// Minimal valid 1x1 JPEG base64 for protocol verification without touching the real screen.
    private static let tinyJPEGBase64 =
        "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA="

    func runDesktopTask(_ request: MCPRunTaskRequest) async -> MCPToolOutcome {
        if activeTaskRef != nil && !request.waitIfBusy {
            return MCPToolOutcome(
                ok: false,
                text: "Mock executor is busy running another task.",
                structured: ["error": .string("task_busy")],
                errorCode: "task_busy"
            )
        }

        let slowMs = request.goal.lowercased().contains("sleep:")
            ? Int(request.goal.components(separatedBy: "sleep:").last?.split(separator: " ").first ?? "0") ?? 0
            : 40

        let worker = Task {
            if slowMs > 0 {
                try? await Task.sleep(for: .milliseconds(min(slowMs, 5000)))
            }
        }
        activeTaskRef = worker
        activeGoal = request.goal

        await worker.value
        let cancelled = worker.isCancelled

        if activeTaskRef == worker {
            activeTaskRef = nil
            activeGoal = nil
        }

        if cancelled {
            return MCPToolOutcome(
                ok: false,
                text: "任务已被外部请求中止（模拟模式）。",
                structured: [
                    "phase": .string("interrupted"),
                    "client": .string(request.clientName),
                    "mock": .bool(true)
                ],
                errorCode: "interrupted"
            )
        }

        let answer: String
        if request.goal.contains("12") && request.goal.contains("34") && request.goal.contains("5") {
            answer = "已在计算器中计算 12 × 34 + 5，结果为 413。"
        } else {
            answer = "已完成桌面任务（模拟模式）：\(request.goal)"
        }

        let img = request.includeScreenshot
            ? MCPImageAttachment(base64Data: Self.tinyJPEGBase64, mimeType: "image/jpeg", width: 1, height: 1)
            : nil

        return MCPToolOutcome(
            ok: true,
            text: answer,
            structured: [
                "phase": .string("completed"),
                "message": .string(answer),
                "app": request.app.map(JSONValue.string) ?? .null,
                "client": .string(request.clientName),
                "steps": .int(3),
                "duration_ms": .int(slowMs),
                "mock": .bool(true)
            ],
            image: img
        )
    }

    func inspectScreen(_ request: MCPInspectRequest) async -> MCPToolOutcome {
        let appName = request.app ?? "Calculator"
        let img = request.includeScreenshot
            ? MCPImageAttachment(base64Data: Self.tinyJPEGBase64, mimeType: "image/jpeg", width: 1, height: 1)
            : nil
        return MCPToolOutcome(
            ok: true,
            text: "当前观察窗口：\(appName)（模拟模式）\n可见文本摘要：Display = 413",
            structured: [
                "app": .string(appName),
                "window_title": .string(appName),
                "windows": .array([.string(appName), .string("Notes")]),
                "visible_text": .string("Display = 413"),
                "client": .string(request.clientName),
                "mock": .bool(true)
            ],
            image: img
        )
    }

    func stopTask(reason: String?, clientName: String) async -> MCPToolOutcome {
        let task = activeTaskRef
        activeTaskRef = nil
        activeGoal = nil
        task?.cancel()
        return MCPToolOutcome(
            ok: true,
            text: task != nil ? "已停止正在运行的模拟任务。" : "当前没有正在运行的任务。",
            structured: [
                "stopped": .bool(task != nil),
                "reason": reason.map(JSONValue.string) ?? .null,
                "client": .string(clientName),
                "mock": .bool(true)
            ]
        )
    }
}

// MARK: - MCP Bridge Host (Lifecycle + /health + /mcp Routing)

final class MCPBridgeHost: @unchecked Sendable {
    private let server: LocalHTTPServer
    private let handler: MCPProtocolHandler
    private let tokenStore: MCPTokenStore
    private let masterToken: String?
    private let isMock: Bool
    private let startedAt = ISO8601DateFormatter().string(from: Date())
    private let statusFileURL: URL
    private let log: @Sendable (String) -> Void

    var port: UInt16 { server.actualPort }

    init(
        executor: MCPToolExecuting,
        port: UInt16 = MCPBridgeHost.configuredPort(),
        masterToken: String? = ProcessInfo.processInfo.environment["OHMYDIVE_MCP_TOKEN"],
        tokenStore: MCPTokenStore = MCPTokenStore(),
        isMock: Bool = false,
        log: @escaping @Sendable (String) -> Void = { RunLogger.appendLine($0) }
    ) {
        self.tokenStore = tokenStore
        self.masterToken = masterToken
        self.isMock = isMock
        self.log = log
        self.statusFileURL = MCPBridgeHost.defaultStatusFileURL()
        let handler = MCPProtocolHandler(executor: executor, auditLog: log)
        self.handler = handler

        let started = self.startedAt
        let store = self.tokenStore
        let master = self.masterToken
        let mockFlag = self.isMock

        self.server = LocalHTTPServer(host: MCPProtocol.defaultHost, port: port, log: log) { req in
            let auth = MCPSecurityPolicy.authorize(
                path: req.path,
                headers: req.headers,
                masterToken: master,
                tokenStore: store
            )
            if case .denied(let status, let code, let message) = auth {
                let body = (try? JSONValue.object([
                    "ok": .bool(false),
                    "error": .object(["code": .string(code), "message": .string(message)])
                ]).serialize()) ?? Data("{}".utf8)
                return MCPHTTPResponse(status: status, headers: ["Content-Type": "application/json; charset=utf-8"], body: body)
            }

            let clientToken: MCPTokenRecord? = {
                if case .allowedClient(let rec) = auth { return rec }
                return nil
            }()

            if req.path == "/health" && req.method == "GET" {
                let payload: JSONValue = .object([
                    "ok": .bool(true),
                    "name": .string(MCPProtocol.serverName),
                    "version": .string(MCPProtocol.serverVersion),
                    "protocol_version": .string(MCPProtocol.protocolVersion),
                    "started_at": .string(started),
                    "mock": .bool(mockFlag),
                    "ax_trusted": .bool(AXIsProcessTrusted()),
                    "screen_recording_granted": .bool(CGPreflightScreenCaptureAccess()),
                    "tools": .array(MCPToolName.allCases.map { .string($0.rawValue) })
                ])
                let data = (try? payload.serialize()) ?? Data("{}".utf8)
                return MCPHTTPResponse(status: 200, headers: ["Content-Type": "application/json; charset=utf-8"], body: data)
            }

            if req.path == "/mcp" {
                switch req.method {
                case "POST":
                    return await handler.handlePOST(
                        body: req.body,
                        headers: req.headers,
                        queryClient: req.queryItems["client"],
                        token: clientToken
                    )
                case "GET":
                    // Stateless Streamable HTTP server does not open GET SSE streams; return 405 per MCP spec.
                    return MCPHTTPResponse(
                        status: 405,
                        headers: ["Allow": "POST, DELETE", "Content-Type": "application/json; charset=utf-8"],
                        body: Data("{\"error\":\"method_not_allowed\",\"message\":\"Use POST /mcp for Streamable HTTP JSON-RPC.\"}".utf8)
                    )
                case "DELETE":
                    if let sid = MCPClientResolver.headerValue(req.headers, "mcp-session-id") {
                        handler.resolver.removeSession(sid)
                    }
                    return MCPHTTPResponse(status: 200, headers: ["Content-Type": "application/json; charset=utf-8"], body: Data("{\"ok\":true}".utf8))
                default:
                    return MCPHTTPResponse(status: 405, headers: ["Allow": "POST, DELETE"], body: Data())
                }
            }

            return MCPHTTPResponse(status: 404, headers: ["Content-Type": "application/json; charset=utf-8"], body: Data("{\"error\":\"not_found\"}".utf8))
        }
    }

    static func configuredPort() -> UInt16 {
        if let raw = ProcessInfo.processInfo.environment["OHMYDIVE_MCP_PORT"], let n = UInt16(raw) {
            return n
        }
        return MCPProtocol.defaultPort
    }

    static func defaultStatusFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("SkyDive/mcp-server.json")
    }

    @discardableResult
    func start(writeStatusFile: Bool = true) async throws -> UInt16 {
        let bound = try await server.start()
        if writeStatusFile {
            writeStatus(port: bound)
        }
        return bound
    }

    func stop(removeStatusFile: Bool = true) {
        server.stop()
        if removeStatusFile {
            try? FileManager.default.removeItem(at: statusFileURL)
        }
    }

    private func writeStatus(port: UInt16) {
        let dir = statusFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "host": MCPProtocol.defaultHost,
            "port": Int(port),
            "url": "http://\(MCPProtocol.defaultHost):\(port)/mcp",
            "health_url": "http://\(MCPProtocol.defaultHost):\(port)/health",
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "started_at": startedAt,
            "mock": isMock
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: statusFileURL, options: .atomic)
        }
    }
}

// MARK: - Stdio Proxy (for Claude Code / Codex / OpenCode / Antigravity)

enum MCPStdioProxy {
    static func run(endpointURL: URL, token: String?, clientName: String = "ohmydive-stdio") async -> Int32 {
        var sessionId: String? = nil
        let session = URLSession(configuration: .ephemeral)
        setbuf(stdout, nil)

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let body = trimmed.data(using: .utf8) else { continue }

            var req = URLRequest(url: endpointURL)
            req.httpMethod = "POST"
            req.httpBody = body
            req.timeoutInterval = 300
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue(clientName, forHTTPHeaderField: "User-Agent")
            if let sid = sessionId {
                req.setValue(sid, forHTTPHeaderField: "mcp-session-id")
            }
            if let token, !token.isEmpty {
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }

            do {
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse {
                    if let sid = http.value(forHTTPHeaderField: "mcp-session-id"), !sid.isEmpty {
                        sessionId = sid
                    }
                    if http.statusCode == 202 || data.isEmpty {
                        continue
                    }
                }
                if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    print(text)
                }
            } catch {
                let idVal: JSONValue = (try? JSONValue.parse(data: body).objectValue?["id"]) ?? .null
                let errPayload: JSONValue = .object([
                    "jsonrpc": .string("2.0"),
                    "id": idVal,
                    "error": .object([
                        "code": .int(-32000),
                        "message": .string("OhMyDive MCP service unreachable at \(endpointURL.absoluteString): \(error.localizedDescription). Make sure OhMyDive.app is running.")
                    ])
                ])
                if let errData = try? errPayload.serialize(), let text = String(data: errData, encoding: .utf8) {
                    print(text)
                }
            }
        }
        return 0
    }
}
