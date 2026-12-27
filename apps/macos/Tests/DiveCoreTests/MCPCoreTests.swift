import Foundation
import Testing
@testable import DiveCore

private final class StubMCPExecutor: MCPToolExecuting, @unchecked Sendable {
    var lastRunRequest: MCPRunTaskRequest?
    var lastInspectRequest: MCPInspectRequest?
    var lastStopClient: String?

    func runDesktopTask(_ request: MCPRunTaskRequest) async -> MCPToolOutcome {
        lastRunRequest = request
        return MCPToolOutcome(
            ok: true,
            text: "已完成：\(request.goal)",
            structured: [
                "phase": .string("completed"),
                "client": .string(request.clientName),
                "app": request.app.map(JSONValue.string) ?? .null
            ]
        )
    }

    func inspectScreen(_ request: MCPInspectRequest) async -> MCPToolOutcome {
        lastInspectRequest = request
        return MCPToolOutcome(
            ok: true,
            text: "窗口：\(request.app ?? "Active")",
            structured: ["app": .string(request.app ?? "Active")],
            image: request.includeScreenshot
                ? MCPImageAttachment(base64Data: "AAAA", mimeType: "image/jpeg", width: 800, height: 600)
                : nil
        )
    }

    func stopTask(reason: String?, clientName: String) async -> MCPToolOutcome {
        lastStopClient = clientName
        return MCPToolOutcome(ok: true, text: "已停止", structured: ["stopped": .bool(true)])
    }
}

struct MCPCoreTests {
    @Test func workBuddyInitializeResolvesUAAndIssuesSessionID() async throws {
        let exec = StubMCPExecutor()
        let handler = MCPProtocolHandler(executor: exec)
        let initReq = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"ohmydive","version":"1.0.0"}}}
        """
        let resp = await handler.handlePOST(
            body: Data(initReq.utf8),
            headers: ["user-agent": "WorkBuddy/5.11.4 (Macintosh; arm64)"]
        )
        #expect(resp.status == 200)
        let sid = try #require(resp.headers["mcp-session-id"])
        #expect(!sid.isEmpty)

        let body = try JSONValue.parse(data: resp.body)
        let result = try #require(body.objectValue?["result"]?.objectValue)
        #expect(result["serverInfo"]?.objectValue?["name"]?.stringValue == "ohmydive")
        #expect(result["instructions"]?.stringValue?.contains("run_desktop_task") == true)

        // Subsequent stateless call carrying mcp-session-id preserves WorkBuddy identity even with generic UA.
        let callReq = """
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run_desktop_task","arguments":{"goal":"在计算器算 1+1","app":"Calculator"}}}
        """
        let callResp = await handler.handlePOST(
            body: Data(callReq.utf8),
            headers: ["mcp-session-id": sid, "user-agent": "node/22"]
        )
        #expect(callResp.status == 200)
        #expect(exec.lastRunRequest?.clientName == "WorkBuddy/5.11.4")
        #expect(exec.lastRunRequest?.app == "Calculator")
    }

    @Test func notificationsInitializedReturns202Empty() async {
        let handler = MCPProtocolHandler(executor: StubMCPExecutor())
        let req = """
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        """
        let resp = await handler.handlePOST(body: Data(req.utf8), headers: [:])
        #expect(resp.status == 202)
        #expect(resp.body.isEmpty)
    }

    @Test func toolsListExposesMinimalClosedLoopTools() async throws {
        let handler = MCPProtocolHandler(executor: StubMCPExecutor())
        let req = """
        {"jsonrpc":"2.0","id":"t1","method":"tools/list","params":{}}
        """
        let resp = await handler.handlePOST(body: Data(req.utf8), headers: [:])
        #expect(resp.status == 200)
        let json = try JSONValue.parse(data: resp.body)
        let tools = try #require(json.objectValue?["result"]?.objectValue?["tools"]?.arrayValue)
        let names = tools.compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(names == ["run_desktop_task", "inspect_screen", "stop_task"])
    }

    @Test func originHeaderRejectedAsCSRF() {
        let verdict = MCPSecurityPolicy.authorize(
            path: "/mcp",
            headers: ["origin": "https://evil.example"],
            masterToken: nil,
            tokenStore: nil
        )
        #expect(
            verdict == .denied(
                status: 403,
                code: "origin_forbidden",
                message: "Browser cross-origin requests are not accepted by the local MCP service."
            )
        )
    }

    @Test func perClientTokenAuthAndScope() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ohmydive-tok-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let secret = "omd_tok_workbuddy_secret_123"
        let record = MCPTokenRecord(
            id: "tok_wb1",
            name: "workbuddy-bot",
            hash: MCPTokenStore.sha256Hex(secret),
            prefix: "omd_tok_work",
            allowedApps: ["com.apple.calculator", "Calculator"],
            createdAt: "2026-12-24T00:00:00Z"
        )
        let data = try JSONEncoder().encode(MCPTokenFile(tokens: [record]))
        try data.write(to: tmp)
        let store = MCPTokenStore(fileURL: tmp)

        #expect(
            MCPSecurityPolicy.authorize(path: "/mcp", headers: ["authorization": "Bearer \(secret)"], masterToken: nil, tokenStore: store)
                == .allowedClient(record)
        )
        if case .denied(let status, let code, _) = MCPSecurityPolicy.authorize(path: "/shutdown", headers: ["authorization": "Bearer \(secret)"], masterToken: nil, tokenStore: store) {
            #expect(status == 403)
            #expect(code == "token_scope_denied")
        } else {
            Issue.record("Expected token_scope_denied")
        }
        if case .denied(let status, let code, _) = MCPSecurityPolicy.authorize(path: "/mcp", headers: ["authorization": "Bearer wrong"], masterToken: nil, tokenStore: store) {
            #expect(status == 401)
            #expect(code == "invalid_token")
        } else {
            Issue.record("Expected invalid_token")
        }

        #expect(MCPExternalGuard.checkRunTask(goal: "算一下 12*34", app: "Calculator", token: record) == nil)
        let denied = MCPExternalGuard.checkRunTask(goal: "打开备忘录", app: "Notes", token: record)
        #expect(denied?.code == "app_not_allowed")
    }

    @Test func highRiskAppsBlockedForExternalMCPAgents() async throws {
        let exec = StubMCPExecutor()
        let handler = MCPProtocolHandler(executor: exec)

        let req1 = """
        {"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"run_desktop_task","arguments":{"goal":"跑一下 ls","app":"Terminal"}}}
        """
        let resp1 = await handler.handlePOST(body: Data(req1.utf8), headers: [:])
        let json1 = try JSONValue.parse(data: resp1.body)
        let r1 = try #require(json1.objectValue?["result"]?.objectValue)
        #expect(r1["isError"]?.boolValue == true)
        #expect(r1["structuredContent"]?.objectValue?["error_code"]?.stringValue == "high_risk")
        #expect(exec.lastRunRequest == nil)

        let req2 = """
        {"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"run_desktop_task","arguments":{"goal":"打开终端执行删除命令"}}}
        """
        let resp2 = await handler.handlePOST(body: Data(req2.utf8), headers: [:])
        let json2 = try JSONValue.parse(data: resp2.body)
        let r2 = try #require(json2.objectValue?["result"]?.objectValue)
        #expect(r2["isError"]?.boolValue == true)
        #expect(r2["structuredContent"]?.objectValue?["error_code"]?.stringValue == "high_risk")

        let req3 = """
        {"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"inspect_screen","arguments":{"app":"1Password"}}}
        """
        let resp3 = await handler.handlePOST(body: Data(req3.utf8), headers: [:])
        let json3 = try JSONValue.parse(data: resp3.body)
        let r3 = try #require(json3.objectValue?["result"]?.objectValue)
        #expect(r3["isError"]?.boolValue == true)
        #expect(r3["structuredContent"]?.objectValue?["error_code"]?.stringValue == "high_risk")
    }

    @Test func inspectScreenDualCompatibleOutputIncludesImageAndSizeNote() async throws {
        let handler = MCPProtocolHandler(executor: StubMCPExecutor())
        let req = """
        {"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"inspect_screen","arguments":{"app":"Calculator","include_screenshot":true}}}
        """
        let resp = await handler.handlePOST(body: Data(req.utf8), headers: [:])
        let json = try JSONValue.parse(data: resp.body)
        let result = try #require(json.objectValue?["result"]?.objectValue)
        let content = try #require(result["content"]?.arrayValue)
        #expect(content.count == 3)
        #expect(content[0].objectValue?["type"]?.stringValue == "text")
        #expect(content[1].objectValue?["text"]?.stringValue?.contains("800x600") == true)
        #expect(content[2].objectValue?["type"]?.stringValue == "image")
        #expect(result["structuredContent"]?.objectValue?["ok"]?.boolValue == true)
    }
}
