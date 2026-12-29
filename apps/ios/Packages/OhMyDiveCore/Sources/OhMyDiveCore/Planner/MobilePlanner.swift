import Foundation
import LiveHarness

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

    public init(
        planTitle: String,
        reply: String,
        steps: [PlanStep],
        source: PlanSource,
        fallbackNotice: String? = nil
    ) {
        self.planTitle = planTitle
        self.reply = reply
        self.steps = steps
        self.source = source
        self.fallbackNotice = fallbackNotice
    }
}

public protocol MobilePlanning: Sendable {
    func plan(_ input: MobilePlanInput) async -> MobilePlanOutput
    func testConnection(config: AIConfig, apiKey: String) async throws -> String
}

/// HTTP 传输抽象（默认使用 URLSession.shared，单测可注入 Mock 验证真实请求报文与 JSON 解析）。
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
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
    private let http: any HTTPTransport

    public init(http: any HTTPTransport = URLSessionHTTPTransport()) {
        self.http = http
    }

    public func plan(_ input: MobilePlanInput) async -> MobilePlanOutput {
        let trimmedKey = input.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if input.aiConfig.enabled && !trimmedKey.isEmpty {
            do {
                return try await requestRemotePlan(input, apiKey: trimmedKey)
            } catch {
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

    public func testConnection(config: AIConfig, apiKey: String) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw PlannerConnectionError.missingAPIKey }
        guard let url = config.chatCompletionsURL else { throw PlannerConnectionError.invalidEndpoint }

        let body: [String: Any] = [
            "model": config.model,
            "temperature": 0.0,
            "max_tokens": 24,
            "messages": [
                ["role": "user", "content": "回复 OK 两个字母即可"]
            ]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await http.data(for: req)
        guard let httpResp = response as? HTTPURLResponse else {
            throw PlannerConnectionError.malformedResponse
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            let snippet = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw PlannerConnectionError.httpError(statusCode: httpResp.statusCode, snippet: snippet)
        }
        let content = try Self.extractChatMessageContent(from: data)
        return "连接正常（\(config.model)）：\(content.prefix(40))"
    }

    // MARK: - Remote OpenAI / DeepSeek Chat Completions

    private func requestRemotePlan(_ input: MobilePlanInput, apiKey: String) async throws -> MobilePlanOutput {
        guard let url = input.aiConfig.chatCompletionsURL else {
            throw PlannerConnectionError.invalidEndpoint
        }

        let systemPrompt = """
        你是 OhMyDive iPhone 实时看屏与安全操作助手。请用浅显易懂的中文回答，严格输出一个 JSON 对象（不要加多余解释），字段如下：
        {
          "title": "简短任务标题(<=16字)",
          "reply": "给用户看的一两句清晰结论或分步建议",
          "steps": [
            {
              "title": "步骤标题",
              "detail": "简短说明",
              "target_app": "目标 App 名",
              "target_label": "目标按钮或文字(可选)",
              "action": null 或以下之一:
                {"type":"tap","x":0..1000,"y":0..1000,"label":"按钮名"}
                {"type":"swipe","from_x":0..1000,"from_y":0..1000,"to_x":0..1000,"to_y":0..1000}
                {"type":"type","text":"要输入的文字"}
                {"type":"hotkey","keys":["cmd","space"]}
                {"type":"home"}
            }
          ]
        }
        规则：
        1. 当前模式为「\(input.mode.displayName)」。若是副驾模式（纯指引），action 全部设为 null，只在 steps 中写清晰的人工操作指引。
        2. 若是硬件/演示模式且用户要求操作手机，优先参考屏幕 OCR 给出的 (x,y) 千分比坐标；每次最多规划 1~4 步。
        3. 绝对不要生成桌面命令（shell/右键）。遇到支付、删除、密码或外发，仍如实标明 target_label，客户端安全护栏会自动拦截。
        """

        let ocrSummary = ScreenOCRFormatter.formatPrompt(input.screenLines)
        let historyText = input.recentMessages.isEmpty
            ? "（首轮对话）"
            : input.recentMessages.suffix(4).joined(separator: "\n")

        let userText = """
        用户需求：\(input.goal)
        近期对话：
        \(historyText)
        当前屏幕文字识别（0..1000 网格坐标）：
        \(ocrSummary)
        """

        let userContent: Any
        if input.aiConfig.sendScreenImage, let jpeg = input.screenJPEG, !jpeg.isEmpty {
            let b64 = jpeg.base64EncodedString()
            userContent = [
                ["type": "text", "text": userText],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]]
            ]
        } else {
            userContent = userText
        }

        let payload: [String: Any] = [
            "model": input.aiConfig.model,
            "temperature": 0.2,
            "max_tokens": 900,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await http.data(for: req)
        guard let httpResp = response as? HTTPURLResponse else {
            throw PlannerConnectionError.malformedResponse
        }
        guard (200..<300).contains(httpResp.statusCode) else {
            let snippet = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw PlannerConnectionError.httpError(statusCode: httpResp.statusCode, snippet: snippet)
        }

        let content = try Self.extractChatMessageContent(from: data)
        return try Self.parsePlanJSON(content, mode: input.mode, textInputStrategy: input.textInputStrategy)
    }

    public static func extractChatMessageContent(from data: Data) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw PlannerConnectionError.malformedResponse
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parsePlanJSON(
        _ rawText: String,
        mode: OperatingMode,
        textInputStrategy: TextInputStrategy
    ) throws -> MobilePlanOutput {
        let cleaned = stripCodeFence(rawText)
        guard let jsonData = cleaned.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            // 若模型未按 JSON 输出，则直接把纯文本作为副驾答复呈现
            let fallbackText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fallbackText.isEmpty else { throw PlannerConnectionError.malformedResponse }
            return MobilePlanOutput(
                planTitle: "AI 屏幕分析与建议",
                reply: fallbackText,
                steps: [
                    PlanStep(title: "AI 实时分析完成", detail: String(fallbackText.prefix(90)), action: nil, targetApp: "当前屏幕")
                ],
                source: .remoteLLM
            )
        }

        let title = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = (obj["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawSteps = (obj["steps"] as? [[String: Any]]) ?? []

        var parsedSteps: [PlanStep] = []
        for rawStep in rawSteps.prefix(6) {
            let stepTitle = (rawStep["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "执行步骤"
            let stepDetail = (rawStep["detail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let targetApp = (rawStep["target_app"] as? String) ?? "iOS"
            let targetLabel = rawStep["target_label"] as? String

            var translatedAction: HardwareAction? = nil
            if mode.supportsAutomatedInput, let actionDict = rawStep["action"] as? [String: Any] {
                if let liveAction = parseAgentAction(actionDict),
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
                title: "已生成分析建议",
                detail: reply.isEmpty ? "已结合当前画面完成分析" : String(reply.prefix(80)),
                action: nil,
                targetApp: "当前屏幕"
            ))
        }

        return MobilePlanOutput(
            planTitle: (title?.isEmpty == false) ? title! : "AI 规划任务",
            reply: reply,
            steps: parsedSteps,
            source: .remoteLLM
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
        case "type", "type_text":
            guard let text = dict["text"] as? String, !text.isEmpty else { return nil }
            return .type(text: text, elementId: nil, x: nil, y: nil, submit: false)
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
