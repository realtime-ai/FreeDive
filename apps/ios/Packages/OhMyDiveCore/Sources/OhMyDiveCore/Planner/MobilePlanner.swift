import Foundation
import LiveHarness
#if canImport(OSLog)
import OSLog
#endif

public enum PlanSource: String, Codable, Equatable, Sendable {
    case remoteLLM = "云端 AI 规划"
    case onDeviceVision = "端侧看屏分析"
    case offlineDemo = "离线演练模板"
}

public struct MobilePlanInput: Sendable {
    public let goal: String
    public let mode: OperatingMode
    public let screenLines: [ScreenOCRLine]
    public let screenJPEG: Data?
    public let recentMessages: [String]
    public let executedActions: [String]
    public let textInputStrategy: TextInputStrategy
    public let aiConfig: AIConfig
    public let apiKey: String?
    public let cloudHost: String

    public init(
        goal: String,
        mode: OperatingMode,
        screenLines: [ScreenOCRLine],
        screenJPEG: Data?,
        recentMessages: [String],
        executedActions: [String] = [],
        textInputStrategy: TextInputStrategy,
        aiConfig: AIConfig,
        apiKey: String?,
        cloudHost: String
    ) {
        self.goal = goal
        self.mode = mode
        self.screenLines = screenLines
        self.screenJPEG = screenJPEG
        self.recentMessages = recentMessages
        self.executedActions = executedActions
        self.textInputStrategy = textInputStrategy
        self.aiConfig = aiConfig
        self.apiKey = apiKey
        self.cloudHost = cloudHost
    }
}

public struct MobilePlanOutput: Equatable, Sendable {
    public let planTitle: String
    public let reply: String
    public let steps: [PlanStep]
    public let source: PlanSource
    public let fallbackNotice: String?
    public let modelUsed: String?
    public let latencyMs: Int?
    public let isDone: Bool
    public let promptTokens: Int?
    public let completionTokens: Int?
    public let ttfaMs: Int?
    public let cachedPromptTokens: Int?
    public let rawAssistantText: String?

    public init(
        planTitle: String,
        reply: String,
        steps: [PlanStep],
        source: PlanSource,
        fallbackNotice: String? = nil,
        modelUsed: String? = nil,
        latencyMs: Int? = nil,
        isDone: Bool = false,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        ttfaMs: Int? = nil,
        cachedPromptTokens: Int? = nil,
        rawAssistantText: String? = nil
    ) {
        self.planTitle = planTitle
        self.reply = reply
        self.steps = steps
        self.source = source
        self.fallbackNotice = fallbackNotice
        self.modelUsed = modelUsed
        self.latencyMs = latencyMs
        self.isDone = isDone
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.ttfaMs = ttfaMs
        self.cachedPromptTokens = cachedPromptTokens
        self.rawAssistantText = rawAssistantText
    }
}

public protocol MobilePlanning: Sendable {
    func plan(_ input: MobilePlanInput) async -> MobilePlanOutput
    func planFastStreamed(_ input: MobilePlanInput, thread: MobileContextThread) async -> MobilePlanOutput
    func testConnection(config: AIConfig, apiKey: String) async throws -> String
    func prewarm(config: AIConfig, force: Bool) async
    func cancelInFlight(reason: String)
    func setNetworkMetricsHandler(_ handler: (@Sendable (NetworkTransactionMetrics) -> Void)?)
}

public extension MobilePlanning {
    func planFastStreamed(_ input: MobilePlanInput, thread: MobileContextThread) async -> MobilePlanOutput {
        _ = thread
        return await plan(input)
    }
    func prewarm(config: AIConfig, force: Bool = false) async {
        _ = (config, force)
    }
    func cancelInFlight(reason: String) {
        _ = reason
    }
    func setNetworkMetricsHandler(_ handler: (@Sendable (NetworkTransactionMetrics) -> Void)?) {
        _ = handler
    }
}

/// HTTP 传输抽象（默认使用对齐 Mac 端的 `MobilePlannerTransport`，单测可注入 Mock 验证真实请求报文与 SSE/JSON 解析）。
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
    func streamLines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse)
}

public extension HTTPTransport {
    func streamLines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw PlannerConnectionError.malformedResponse
        }
        let text = String(decoding: data, as: UTF8.self)
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in text.components(separatedBy: .newlines) {
                continuation.yield(line)
            }
            continuation.finish()
        }
        return (stream, httpResp)
    }
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let transport: MobilePlannerTransport

    public init(transport: MobilePlannerTransport = .shared) {
        self.transport = transport
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await transport.data(for: request)
    }

    public func streamLines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        try await transport.streamLines(for: request)
    }
}

public enum PlannerConnectionError: Error, LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case invalidEndpoint
    case httpError(statusCode: Int, snippet: String)
    case malformedResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未填写 API Key，请先在设置中保存后重试。"
        case .invalidEndpoint:
            return "大模型接口地址格式无效，请检查 Base URL。"
        case let .httpError(code, snippet):
            return "大模型服务返回 HTTP \(code)：\(snippet)"
        case .malformedResponse:
            return "大模型返回内容格式异常，未能解析出回复。"
        }
    }
}

/// 混合移动端规划器：
/// 1. 已配置 API Key 且启用 AI 时，调用 OpenAI/DeepSeek 兼容接口，把真实屏幕 OCR（及可选截图）送给模型规划；
/// 2. 所有模型返回的动作都经由 `LiveHarness.AgentAction -> MobileActionExecutor.translate` 校验，拒绝非法桌面指令；
/// 3. 未配置 API Key 或网络异常时，自动结合端侧 Vision OCR 或内置安全演练模板平稳回退，绝不阻塞用户体验。
public struct HybridMobilePlanner: MobilePlanning {
    #if canImport(OSLog)
    private static let logger = Logger(subsystem: "cc.dot.ohmydive.app", category: "AIPlanner")
    #endif
    private let http: any HTTPTransport
    private let managedTransport: MobilePlannerTransport?

    public init(http: any HTTPTransport = MobilePlannerTransport.shared) {
        self.http = http
        self.managedTransport = http as? MobilePlannerTransport
    }

    public func setNetworkMetricsHandler(_ handler: (@Sendable (NetworkTransactionMetrics) -> Void)?) {
        managedTransport?.setMetricsHandler(handler)
    }

    public func cancelInFlight(reason: String) {
        managedTransport?.cancelInFlight(reason: reason)
    }

    public func prewarm(config: AIConfig, force: Bool = false) async {
        guard config.enabled, let endpoint = config.chatCompletionsURL else { return }
        if let managedTransport {
            managedTransport.warmupConnections(to: endpoint, force: force)
            return
        }
        var req = URLRequest(url: endpoint, timeoutInterval: 4)
        req.httpMethod = "HEAD"
        _ = try? await http.data(for: req)
    }

    public func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
        let trimmedKey = input.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if input.aiConfig.enabled && !trimmedKey.isEmpty {
            do {
                return try await requestRemotePlan(input, apiKey: trimmedKey)
            } catch {
                #if canImport(OSLog)
                Self.logger.error("Remote plan failed model=\(input.aiConfig.model, privacy: .public) err=\(error.localizedDescription, privacy: .public)")
                #endif
                let fallback = LocalRuleMobilePlanner.plan(input)
                return MobilePlanOutput(
                    planTitle: fallback.planTitle,
                    reply: fallback.reply,
                    steps: fallback.steps,
                    source: fallback.source,
                    fallbackNotice: "云端 AI 请求失败（\(error.localizedDescription)），已自动切换端侧模式。"
                )
            }
        }
        return LocalRuleMobilePlanner.plan(input)
    }

    /// 跨 App 硬件高速循环专用：对齐 Mac 端 `PhonePrompt` 纯文本 2 行流式动作协议（无 JSON / 无 `response_format`）+ SSE 流式读取 + 多轮 KV-Cache 前缀复用。
    public func planFastStreamed(_ input: MobilePlanInput, thread: MobileContextThread) async -> MobilePlanOutput {
        let trimmedKey = input.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard input.aiConfig.enabled && !trimmedKey.isEmpty else {
            return LocalRuleMobilePlanner.plan(input)
        }
        do {
            return try await requestFastStreamedPlan(input, thread: thread, apiKey: trimmedKey)
        } catch {
            #if canImport(OSLog)
            Self.logger.error("Streamed plan failed model=\(input.aiConfig.model, privacy: .public) err=\(error.localizedDescription, privacy: .public)")
            #endif
            let fallback = LocalRuleMobilePlanner.plan(input)
            return MobilePlanOutput(
                planTitle: fallback.planTitle,
                reply: fallback.reply,
                steps: fallback.steps,
                source: fallback.source,
                fallbackNotice: "云端 AI 请求失败（\(error.localizedDescription)），已自动切换端侧模式。"
            )
        }
    }

    private func requestFastStreamedPlan(
        _ input: MobilePlanInput,
        thread: MobileContextThread,
        apiKey: String
    ) async throws -> MobilePlanOutput {
        guard let url = input.aiConfig.chatCompletionsURL else {
            throw PlannerConnectionError.invalidEndpoint
        }
        let systemPrompt = MobileFastDSL.systemPrompt(mode: input.mode)
        let messages = thread.projectedMessages(systemPrompt: systemPrompt)

        // 完全对齐 Mac 端 `PhonePrompt.payload`：不传 `response_format`，输出纯文本 `think + 动作`
        var payload: [String: Any] = [
            "model": input.aiConfig.model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "temperature": 0.0,
            "max_tokens": 180,
            "messages": messages
        ]
        if input.aiConfig.shouldDisableDeepSeekThinking {
            payload["thinking"] = ["type": "disabled"]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 22
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        // 使用 .sortedKeys 确保多轮前缀序列化字节稳定，最大化 DeepSeek KV-Cache 命中率
        req.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])

        let startedAt = Date()
        let (lines, httpResp) = try await http.streamLines(for: req)
        guard (200..<300).contains(httpResp.statusCode) else {
            var errBody = ""
            for try await line in lines {
                errBody += line
                if errBody.count >= 160 { break }
            }
            throw PlannerConnectionError.httpError(statusCode: httpResp.statusCode, snippet: String(errBody.prefix(120)))
        }

        var accumulated = ""
        var lineBuffer = ""
        var streamBuilder = MobileFastDSL.StreamBuilder()
        var responseModel: String?
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var firstActionMs: Int?
        var sawSSEPrefix = false
        var rawFallbackLines: [String] = []

        for try await rawLine in lines {
            try Task.checkCancellation()
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("data:") {
                sawSSEPrefix = true
                switch MobileSSEEvent.parse(trimmed) {
                case let .delta(chunk, model):
                    if let model, responseModel == nil { responseModel = model }
                    accumulated.append(chunk)
                    lineBuffer.append(chunk)
                    while let nl = lineBuffer.firstIndex(of: "\n") {
                        let completeLine = String(lineBuffer[..<nl])
                        lineBuffer.removeSubrange(...nl)
                        if case .action = streamBuilder.push(line: completeLine), firstActionMs == nil {
                            firstActionMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))
                        }
                    }
                    if firstActionMs == nil {
                        var probe = streamBuilder
                        if case .action = probe.push(line: lineBuffer) {
                            firstActionMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))
                        }
                    }
                case let .usage(pt, ct, cacheHit):
                    promptTokens = pt
                    completionTokens = ct
                    cachedTokens = cacheHit
                case .done:
                    break
                case .ignore:
                    break
                }
            } else if !trimmed.isEmpty {
                rawFallbackLines.append(trimmed)
            }
        }

        let totalMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))
        if !sawSSEPrefix && accumulated.isEmpty && !rawFallbackLines.isEmpty {
            // 若服务端或代理忽略 stream:true 返回整包 JSON，平滑兜底
            let rawData = Data(rawFallbackLines.joined(separator: "\n").utf8)
            let completion = try Self.extractChatCompletion(from: rawData)
            accumulated = completion.content
            responseModel = completion.model
            promptTokens = completion.promptTokens
            completionTokens = completion.completionTokens
            cachedTokens = completion.cachedPromptTokens
        }

        let actualModel = responseModel ?? input.aiConfig.model
        let parsed = try MobileFastDSL.parse(
            accumulated,
            mode: input.mode,
            screenLines: input.screenLines,
            textInputStrategy: input.textInputStrategy,
            modelUsed: actualModel,
            latencyMs: totalMs,
            ttfaMs: firstActionMs ?? totalMs,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cachedPromptTokens: cachedTokens
        )
        #if canImport(OSLog)
        Self.logger.notice("planFastStreamed OK model=\(actualModel, privacy: .public) ttfaMs=\(parsed.ttfaMs ?? totalMs, privacy: .public) totalMs=\(totalMs, privacy: .public) tok=\(promptTokens ?? 0, privacy: .public)/\(completionTokens ?? 0, privacy: .public) cacheHit=\(cachedTokens ?? 0, privacy: .public)")
        #endif
        return parsed
    }

    public func testConnection(config: AIConfig, apiKey: String) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw PlannerConnectionError.missingAPIKey }
        guard let url = config.chatCompletionsURL else { throw PlannerConnectionError.invalidEndpoint }

        var body: [String: Any] = [
            "model": config.model,
            "temperature": 0.0,
            "max_tokens": 32,
            "messages": [
                ["role": "user", "content": "回复 OK 两个字母即可"]
            ]
        ]
        if config.shouldDisableDeepSeekThinking {
            body["thinking"] = ["type": "disabled"]
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])

        let startedAt = Date()
        let (data, response) = try await http.data(for: req)
        let latencyMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))
        guard let httpResp = response as? HTTPURLResponse else {
            throw PlannerConnectionError.malformedResponse
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            let snippet = String(data: data.prefix(120), encoding: .utf8) ?? ""
            #if canImport(OSLog)
            Self.logger.error("testConnection HTTP \(httpResp.statusCode, privacy: .public) model=\(config.model, privacy: .public)")
            #endif
            throw PlannerConnectionError.httpError(statusCode: httpResp.statusCode, snippet: snippet)
        }
        let parsed = try Self.extractChatCompletion(from: data)
        let actualModel = parsed.model ?? config.model
        #if canImport(OSLog)
        Self.logger.notice("testConnection OK reqModel=\(config.model, privacy: .public) respModel=\(actualModel, privacy: .public) latencyMs=\(latencyMs, privacy: .public)")
        #endif
        return "连接正常（\(actualModel) · \(latencyMs)ms）：\(parsed.content.prefix(40))"
    }

    // MARK: - Remote OpenAI / DeepSeek Chat Completions

    private func requestRemotePlan(_ input: MobilePlanInput, apiKey: String) async throws -> MobilePlanOutput {
        guard let url = input.aiConfig.chatCompletionsURL else {
            throw PlannerConnectionError.invalidEndpoint
        }

        let systemPrompt = """
        你是 OhMyDive iPhone 高速看屏执行助手。严格只输出单个合法 JSON 对象：
        {"title":"<=10字","done":false,"reply":"","steps":[{"title":"<=6字","detail":"","target_app":"App名","target_label":"按钮名","action":null或{"type":"tap","x":0..1000,"y":0..1000,"label":"名"}|{"type":"swipe","from_x":0..1000,"from_y":0..1000,"to_x":0..1000,"to_y":0..1000}|{"type":"scroll","direction":"up|down|left|right"}|{"type":"type","text":"文本","submit":false}|{"type":"hotkey","keys":["enter"]}|{"type":"home"}|{"type":"wait","ms":600}]}]}
        规则：
        1. 模式=「\(input.mode.displayName)」。副驾模式 done=true 且 action=null。硬件模式每次只输出最关键的 1 步动作；为追求极致速度，done=false 时 reply 和 detail 必须留空字符串 ""！只有 done=true 时才在 reply 中用 1~2 句中文总结当前屏幕实际结果。
        2. 坐标 0..1000（左上 0,0，右下 1000,1000），结合截图视觉与 OCR 锚点精确定位。
        3. 跨 App 规范：禁用 cmd+space 和 cmd+h。切其他 App 时先发 {"type":"home"} 回主屏 → 点底部「搜索」(约 500,830) 或下滑主屏 → 若搜索框有旧词先点清除 ×，已有目标图标直接点，否则输英文/拼音(meituan/dianping/Notes,submit=false) 再点图标打开。出现弹窗/广告点关闭跳过，出现「允许粘贴」直接点，出现中文下拉联想词优先点联想词；Notes 在旧笔记页先点右下角新建再输入。页面加载中返回 wait 且 done=false。
        4. 严禁重复已生效或已失败动作；非付款操作不要在字段中写¥或支付；遇到真实支付/删除/密码/外发如实标 target_label。目标达成立刻 done=true、action=null 并填写 reply。
        """

        let ocrSummary = ScreenOCRFormatter.formatPrompt(input.screenLines)
        let historyText = input.recentMessages.isEmpty
            ? "首轮"
            : input.recentMessages.suffix(2).joined(separator: " | ")
        let executedText = input.executedActions.isEmpty
            ? "无"
            : input.executedActions.suffix(10).enumerated().map { "\($0.offset + 1).\($0.element)" }.joined(separator: "\n")

        let userText = """
        目标：\(input.goal)
        近期：\(historyText)
        已执行（勿重复）：
        \(executedText)
        OCR(0..1000)：
        \(ocrSummary)
        """

        let hasImage: Bool
        let imageBytes: Int
        let userContent: Any
        if input.aiConfig.sendScreenImage, let jpeg = input.screenJPEG, !jpeg.isEmpty {
            hasImage = true
            imageBytes = jpeg.count
            let b64 = jpeg.base64EncodedString()
            userContent = [
                ["type": "text", "text": userText],
                ["type": "image_url", "image_url": [
                    "url": "data:image/jpeg;base64,\(b64)",
                    "detail": "auto"
                ]]
            ]
        } else {
            hasImage = false
            imageBytes = 0
            userContent = userText
        }

        var payload: [String: Any] = [
            "model": input.aiConfig.model,
            "temperature": 0.0,
            "max_tokens": 380,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]
        if input.aiConfig.shouldDisableDeepSeekThinking {
            payload["thinking"] = ["type": "disabled"]
        }
        if input.aiConfig.supportsJSONObjectFormat {
            payload["response_format"] = ["type": "json_object"]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])

        #if canImport(OSLog)
        Self.logger.notice("requestRemotePlan send model=\(input.aiConfig.model, privacy: .public) mode=\(input.mode.rawValue, privacy: .public) hasImage=\(hasImage, privacy: .public) imageBytes=\(imageBytes, privacy: .public) ocrLines=\(input.screenLines.count, privacy: .public) thinkingDisabled=\(input.aiConfig.shouldDisableDeepSeekThinking, privacy: .public)")
        #endif

        let startedAt = Date()
        let (data, response) = try await http.data(for: req)
        let latencyMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))
        guard let httpResp = response as? HTTPURLResponse else {
            throw PlannerConnectionError.malformedResponse
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            let snippet = String(data: data.prefix(120), encoding: .utf8) ?? ""
            #if canImport(OSLog)
            Self.logger.error("requestRemotePlan HTTP \(httpResp.statusCode, privacy: .public) model=\(input.aiConfig.model, privacy: .public) latencyMs=\(latencyMs, privacy: .public)")
            #endif
            throw PlannerConnectionError.httpError(statusCode: httpResp.statusCode, snippet: snippet)
        }

        let completion = try Self.extractChatCompletion(from: data)
        let actualModel = completion.model ?? input.aiConfig.model
        let parsed = try Self.parsePlanJSON(
            completion.content,
            mode: input.mode,
            textInputStrategy: input.textInputStrategy,
            modelUsed: actualModel,
            latencyMs: latencyMs,
            ttfaMs: latencyMs,
            promptTokens: completion.promptTokens,
            completionTokens: completion.completionTokens,
            cachedPromptTokens: completion.cachedPromptTokens
        )
        #if canImport(OSLog)
        let firstAction = parsed.steps.first?.action?.summary ?? "none"
        Self.logger.notice("requestRemotePlan OK respModel=\(actualModel, privacy: .public) latencyMs=\(latencyMs, privacy: .public) tok=\(completion.promptTokens ?? 0, privacy: .public)/\(completion.completionTokens ?? 0, privacy: .public) steps=\(parsed.steps.count, privacy: .public) firstAction=\(firstAction, privacy: .public)")
        #endif
        return parsed
    }

    public static func extractChatMessageContent(from data: Data) throws -> String {
        try extractChatCompletion(from: data).content
    }

    private static func extractChatCompletion(from data: Data) throws -> (content: String, model: String?, promptTokens: Int?, completionTokens: Int?, cachedPromptTokens: Int?) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw PlannerConnectionError.malformedResponse
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PlannerConnectionError.malformedResponse
        }
        let model = (root["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usage = root["usage"] as? [String: Any]
        let promptTok = usage?["prompt_tokens"] as? Int
        let compTok = usage?["completion_tokens"] as? Int
        let details = usage?["prompt_tokens_details"] as? [String: Any]
        let cacheHit = (usage?["prompt_cache_hit_tokens"] as? Int) ?? (details?["cached_tokens"] as? Int)
        return (trimmed, model?.isEmpty == false ? model : nil, promptTok, compTok, cacheHit)
    }

    public static func parsePlanJSON(
        _ rawText: String,
        mode: OperatingMode,
        textInputStrategy: TextInputStrategy,
        modelUsed: String? = nil,
        latencyMs: Int? = nil,
        ttfaMs: Int? = nil,
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        cachedPromptTokens: Int? = nil
    ) throws -> MobilePlanOutput {
        let cleaned = stripCodeFence(rawText)
        let parsedObject: [String: Any]? = {
            if let data = cleaned.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
            if let extracted = extractJSONObjectSubstring(from: cleaned),
               let data = extracted.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
            return nil
        }()

        guard let obj = parsedObject else {
            // 若模型未按 JSON 输出，则直接把纯文本作为副驾答复呈现
            let fallbackText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fallbackText.isEmpty else { throw PlannerConnectionError.malformedResponse }
            return MobilePlanOutput(
                planTitle: "AI 屏幕分析与建议",
                reply: fallbackText,
                steps: [
                    PlanStep(title: "AI 实时分析完成", detail: String(fallbackText.prefix(90)), action: nil, targetApp: "当前屏幕")
                ],
                source: .remoteLLM,
                modelUsed: modelUsed,
                latencyMs: latencyMs,
                isDone: true,
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                ttfaMs: ttfaMs,
                cachedPromptTokens: cachedPromptTokens
            )
        }

        let title = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = (obj["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let explicitDone = obj["done"] as? Bool
        let rawSteps = (obj["steps"] as? [[String: Any]]) ?? []

        var parsedSteps: [PlanStep] = []
        var hasWaitAction = false
        for rawStep in rawSteps.prefix(6) {
            let stepTitle = (rawStep["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "执行步骤"
            let stepDetail = (rawStep["detail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let targetApp = (rawStep["target_app"] as? String) ?? "iOS"
            let targetLabel = rawStep["target_label"] as? String

            var translatedAction: HardwareAction? = nil
            if mode.supportsAutomatedInput, let actionDict = rawStep["action"] as? [String: Any] {
                if (actionDict["type"] as? String)?.lowercased() == "wait" {
                    hasWaitAction = true
                } else if let liveAction = parseAgentAction(actionDict),
                   let hw = try? MobileActionExecutor.translate(liveAction, textInputStrategy: textInputStrategy) {
                    translatedAction = hw
                }
            }

            parsedSteps.append(PlanStep(
                title: stepTitle,
                detail: stepDetail.isEmpty ? stepTitle : stepDetail,
                action: translatedAction,
                targetApp: targetApp,
                targetLabel: targetLabel
            ))
        }

        if parsedSteps.isEmpty {
            parsedSteps.append(PlanStep(
                title: explicitDone == true ? "任务已完成" : "已生成分析建议",
                detail: reply.isEmpty ? "已结合当前画面完成分析" : String(reply.prefix(80)),
                action: nil,
                targetApp: "当前屏幕"
            ))
        }

        let hasAnyExecutableAction = parsedSteps.contains { $0.action != nil }
        let resolvedDone = explicitDone ?? (!hasAnyExecutableAction && !hasWaitAction)

        return MobilePlanOutput(
            planTitle: (title?.isEmpty == false) ? title! : "AI 规划任务",
            reply: reply,
            steps: parsedSteps,
            source: .remoteLLM,
            modelUsed: modelUsed,
            latencyMs: latencyMs,
            isDone: resolvedDone,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            ttfaMs: ttfaMs,
            cachedPromptTokens: cachedPromptTokens
        )
    }

    private static func parseAgentAction(_ dict: [String: Any]) -> AgentAction? {
        guard let type = (dict["type"] as? String)?.lowercased() else { return nil }
        switch type {
        case "tap", "click":
            guard let x = intVal(dict["x"]), let y = intVal(dict["y"]) else { return nil }
            let label = (dict["label"] as? String) ?? ""
            return .click(elementId: nil, x: x, y: y, label: label)
        case "swipe", "drag":
            guard let fx = intVal(dict["from_x"]), let fy = intVal(dict["from_y"]),
                  let tx = intVal(dict["to_x"]), let ty = intVal(dict["to_y"]) else { return nil }
            return .drag(fromX: fx, fromY: fy, toX: tx, toY: ty, label: "滑动")
        case "scroll":
            guard let dirRaw = (dict["direction"] as? String)?.lowercased(),
                  let direction = ScrollDirection(rawValue: dirRaw) else { return nil }
            return .scroll(direction: direction, amount: intVal(dict["amount"]) ?? 4, x: intVal(dict["x"]), y: intVal(dict["y"]))
        case "type", "type_text":
            guard let rawText = dict["text"] as? String, !rawText.isEmpty else { return nil }
            let submit = (dict["submit"] as? Bool) ?? false
            let finalText = (submit && !rawText.hasSuffix("\n")) ? (rawText + "\n") : rawText
            return .type(text: finalText, elementId: nil, x: nil, y: nil, submit: submit)
        case "hotkey":
            guard let keys = dict["keys"] as? [String], let last = keys.last else { return nil }
            let mods = Array(keys.dropLast())
            return .hotkey(key: last, modifiers: mods)
        case "home":
            return .hotkey(key: "home", modifiers: [])
        default:
            return nil
        }
    }

    private static func intVal(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let d = raw as? Double { return Int(d.rounded()) }
        return nil
    }

    private static func stripCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        if !lines.isEmpty { lines.removeFirst() }
        if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractJSONObjectSubstring(from text: String) -> String? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        return String(text[start...end])
    }
}

/// 离线/端侧规划器：
/// - 仅在 Demo 演示模式下生成带虚拟动作的演练步骤（外卖支付护栏 / 备忘录输入），满足无硬件体验与 App Store 2.1 审核；
/// - 在真实硬件（`.hardware`）或副驾（`.copilot`）模式下，绝不向物理执行器下发固定演示坐标，始终降级为只读指引（`action = nil`）；
/// - 若已采集到真实屏幕 OCR 文字，直接结合画面文字生成端侧解读。
public enum LocalRuleMobilePlanner {
    public static func plan(_ input: MobilePlanInput) -> MobilePlanOutput {
        let lower = input.goal.lowercased()

        // 安全边界：内置固定坐标演示剧本只允许在 Demo 虚拟屏模式执行，绝不发往真实 ESP32 硬件通道
        if input.mode == .demo {
            if lower.contains("买") || lower.contains("点一杯") || lower.contains("下单") || lower.contains("支付") || lower.contains("美式") {
                return MobilePlanOutput(
                    planTitle: "外卖点单（付款前自动停）",
                    reply: "已规划外卖点单流程，到达「确认支付 ¥38.00」前会自动停下等待你确认。",
                    steps: [
                        PlanStep(
                            title: "唤起 Spotlight 打开外卖 App",
                            detail: "发送 Cmd+Space 搜索并打开美团外卖",
                            action: .hotkey(keys: ["cmd", "space"]),
                            targetApp: "美团外卖"
                        ),
                        PlanStep(
                            title: "选择商品并加入购物车",
                            detail: "视觉定位「少冰美式」并点击加入购物车",
                            action: .tap(xNorm: 0.78, yNorm: 0.64, label: "选规格/加购"),
                            targetApp: "美团外卖",
                            targetLabel: "选规格/加购"
                        ),
                        PlanStep(
                            title: "停在付款按钮前等待确认",
                            detail: "准备点击「确认支付 ¥38.00」",
                            action: .tap(xNorm: 0.80, yNorm: 0.92, label: "确认支付 ¥38.00"),
                            targetApp: "美团外卖",
                            targetLabel: "确认支付 ¥38.00"
                        )
                    ],
                    source: .offlineDemo
                )
            }

            if lower.contains("备忘录") || lower.contains("清单") || lower.contains("note") {
                return MobilePlanOutput(
                    planTitle: "新建备忘录并写入内容",
                    reply: "已规划备忘录新建与文字输入步骤。",
                    steps: [
                        PlanStep(
                            title: "打开系统备忘录",
                            detail: "通过 Cmd+Space 搜索“备忘录”并打开",
                            action: .hotkey(keys: ["cmd", "space"]),
                            targetApp: "备忘录"
                        ),
                        PlanStep(
                            title: "点击右下角新建按钮",
                            detail: "定位右下角新建图标 (0.89, 0.91)",
                            action: .tap(xNorm: 0.89, yNorm: 0.91, label: "新建备忘录"),
                            targetApp: "备忘录",
                            targetLabel: "新建备忘录"
                        ),
                        PlanStep(
                            title: "输入中文清单内容",
                            detail: "写入「购物清单：牛奶、鸡蛋、咖啡」",
                            action: .typeText(text: "购物清单\n牛奶\n鸡蛋\n咖啡", strategy: input.textInputStrategy),
                            targetApp: "备忘录",
                            targetLabel: "正文输入框"
                        )
                    ],
                    source: .offlineDemo
                )
            }
        }

        if input.mode == .hardware {
            let screenHint = input.screenLines.isEmpty
                ? "请先在设置中填写 API Key 并开启屏幕共享，再使用伴侣硬件自动操作。"
                : "已读取当前屏幕 \(input.screenLines.count) 行文字（\(String(ScreenOCRFormatter.plainPreview(input.screenLines, maxLines: 4).prefix(60)))）。未配置云端 AI 规划时，硬件模式不会执行固定演示坐标，已自动降级为只读指引。"
            return MobilePlanOutput(
                planTitle: "硬件模式只读指引（未启用云端规划）",
                reply: screenHint,
                steps: [
                    PlanStep(
                        title: "已阻止离线演示动作下发硬件",
                        detail: "为防固定坐标误触真机，需配置大模型 API Key 后才能生成真实屏幕操作",
                        action: nil,
                        targetApp: "当前屏幕"
                    ),
                    PlanStep(
                        title: "参考指引手动操作或切换 Demo 模式体验",
                        detail: "目标：\(input.goal)",
                        action: nil,
                        targetApp: "当前屏幕"
                    )
                ],
                source: input.screenLines.isEmpty ? .offlineDemo : .onDeviceVision
            )
        }

        if !input.screenLines.isEmpty {
            let preview = ScreenOCRFormatter.plainPreview(input.screenLines, maxLines: 6)
            let total = input.screenLines.count
            return MobilePlanOutput(
                planTitle: "端侧实时看屏解读",
                reply: "已通过端侧 Vision 识别到当前画面共 \(total) 行文字，核心内容：\(preview)。如需更深入语义推理，可在右上角设置填入 DeepSeek API Key。",
                steps: [
                    PlanStep(
                        title: "端侧 Vision OCR 提取画面文字",
                        detail: "已提取 \(total) 行文字：\(String(preview.prefix(64)))",
                        action: nil,
                        targetApp: "当前屏幕"
                    ),
                    PlanStep(
                        title: "生成副驾阅读要点与下一步提示",
                        detail: "可在设置填写 API Key 解锁云端大模型深度规划",
                        action: nil,
                        targetApp: "当前屏幕"
                    )
                ],
                source: .onDeviceVision
            )
        }

        return MobilePlanOutput(
            planTitle: "当前屏幕分析与辅助处理",
            reply: "当前尚未收到实时屏幕画面。点击顶部「开启屏幕共享」后，我就能直接看懂屏幕内容；在设置中填入 API Key 还可开启大模型深度规划。",
            steps: [
                PlanStep(
                    title: "采集当前清晰屏幕帧",
                    detail: "通过 iOS 27 ScreenCaptureKit 进程内帧差引擎获取当前画面",
                    action: nil,
                    targetApp: "当前屏幕"
                ),
                PlanStep(
                    title: "视觉识别与要点提取",
                    detail: "端侧 OCR 提取文字，配置 API Key 后支持 \(input.aiConfig.model) 深度推理",
                    action: nil,
                    targetApp: "当前屏幕"
                )
            ],
            source: .offlineDemo
        )
    }
}
