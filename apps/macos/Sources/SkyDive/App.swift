import LiveHarness
import AppKit
import ScreenCaptureKit
import DiveCore

@main
struct SkyDiveApp {
    @MainActor
    static func main() {
        let args = CommandLine.arguments

        if args.count == 2 && args[1] == "--help" {
            print("""
            OhMyDive — macOS 实时桌面 Computer Use (DeepSeek 异步快慢决策 + 8 FPS 变化门控 + 本地记忆)
            用法:
              SkyDive                         启动悬浮面板应用
              SkyDive --voice-check <合成.wav>  静音验证本地语音链路，仅可打开计算器
              SkyDive --check-coordinates     仅采集自建窗口，核对双屏坐标，不点击、不联网
              SkyDive --check-stream          仅采集本应用的测试窗口并模拟停流，不读取麦克风
              SkyDive --test-capture          实测 4 FPS ScreenCaptureKit 采集、多显示器与无障碍树（可附 --pid N 指定应用、--query "任务" 查看控件排序）
              SkyDive --run-task "<指令>"     端到端运行真实任务并打印完整日志（可附 --max-steps N）
              SkyDive --sim <目录>            使用夹具截图与控件清单验证 DeepSeek 流式快决策（不采集屏幕、不点击）
              SkyDive --preview-overlay <png>  离线渲染运行光标与点击涟漪预览
              SkyDive --preview-completion <png> 离线渲染任务完成结果胶囊与光标对勾预览
              SkyDive --preview-phone <目录>    离线渲染 iPhone 窗口的各个状态，不需要连接 iPhone
              SkyDive --check-phone-live [--actions] [--goal "<指令>"] 实测 USB iPhone 真机画面、OCR、触控与 AI 闭环
              SkyDive --live-overlay <目录>     真实显示运行光标与点击涟漪并抓取本进程窗口截图
              SkyDive --panel-selfcheck [--voice] 进程内检查悬浮面板交互与语音控制台（锁屏时也可用）
              SkyDive --click-effect-check <目录> 走真实 InputController 点击链路验证点击涟漪
              SkyDive --drag-effect-check     走真实 InputController 拖拽/轨迹链路验证画布绘制与防误接管
              SkyDive --p0-actions-check      走真实 InputController 验证 hover/定点scroll/三击/中键/修饰键点击/replace
              SkyDive --mcp-server [--port N] [--mock] 启动无界面本地 Streamable HTTP MCP 服务（默认 18791，--mock 走模拟执行器）
              SkyDive --mcp-stdio [--url URL] 启动 stdio MCP 代理并透传到运行中的 OhMyDive MCP 服务
            """)
            return
        }

        if args.count >= 2 && args[1] == "--mcp-stdio" {
            let urlStr = args.firstIndex(of: "--url").flatMap { i in i + 1 < args.count ? args[i + 1] : nil }
                ?? ProcessInfo.processInfo.environment["OHMYDIVE_MCP_URL"]
                ?? "http://127.0.0.1:\(MCPProtocol.defaultPort)/mcp"
            guard let endpoint = URL(string: urlStr) else {
                fputs("Invalid MCP URL: \(urlStr)\n", stderr)
                exit(1)
            }
            let token = ProcessInfo.processInfo.environment["OHMYDIVE_MCP_TOKEN"]
            let client = args.firstIndex(of: "--client").flatMap { i in i + 1 < args.count ? args[i + 1] : nil } ?? "ohmydive-stdio"
            let sem = DispatchSemaphore(value: 0)
            var code: Int32 = 0
            Task.detached {
                code = await MCPStdioProxy.run(endpointURL: endpoint, token: token, clientName: client)
                sem.signal()
            }
            sem.wait()
            exit(code)
        }

        if args.count >= 2 && args[1] == "--mcp-server" {
            let port: UInt16 = args.firstIndex(of: "--port").flatMap { i in i + 1 < args.count ? UInt16(args[i + 1]) : nil }
                ?? MCPBridgeHost.configuredPort()
            let mock = args.contains("--mock")
            let tokenFile = args.firstIndex(of: "--tokens-file").flatMap { i in i + 1 < args.count ? URL(fileURLWithPath: args[i + 1]) : nil }
                ?? MCPTokenStore.defaultURL()
            let writeStatus = !args.contains("--no-status-file")
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let overlay = ScreenOverlay()
            let takeover = TakeoverMonitor()
            let session = mock ? nil : SkyDiveSession(overlay: overlay, takeover: takeover)
            let executor: MCPToolExecuting = mock ? MockMCPExecutor() : LiveMCPExecutor(session: session!)
            let host = MCPBridgeHost(
                executor: executor,
                port: port,
                tokenStore: MCPTokenStore(fileURL: tokenFile),
                isMock: mock,
                log: { line in
                    fputs("[ohmydive-mcp] \(line)\n", stderr)
                }
            )
            Task { @MainActor in
                do {
                    let bound = try await host.start(writeStatusFile: writeStatus)
                    setbuf(stdout, nil)
                    print("OHMYDIVE_MCP_READY http://127.0.0.1:\(bound)/mcp")
                } catch {
                    fputs("Failed to start MCP server: \(error.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            withExtendedLifetime((host, session)) {
                app.run()
            }
            return
        }

        if args.count >= 2 && args[1] == "--panel-selfcheck" {
            let app = NSApplication.shared
            let controller = AppController()
            app.setActivationPolicy(.regular)
            app.delegate = controller
            let voice = args.contains("--voice")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                Task { @MainActor in
                    let ok = await PanelSelfCheck.run(voice: voice)
                    controller.shutdownForCheck()
                    exit(ok ? 0 : 1)
                }
            }
            withExtendedLifetime(controller) { app.run() }
            return
        }

        if args.count >= 2 && args[1] == "--p0-actions-check" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                let ok = await P0ActionsCheck.run()
                exit(ok ? 0 : 1)
            }
            app.run()
            return
        }

        if args.count >= 2 && args[1] == "--drag-effect-check" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                let ok = await DragEffectCheck.run()
                exit(ok ? 0 : 1)
            }
            app.run()
            return
        }

        if args.count >= 3 && args[1] == "--click-effect-check" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                let ok = await ClickEffectCheck.run(outDir: args[2])
                exit(ok ? 0 : 1)
            }
            app.run()
            return
        }

        if args.count >= 3 && args[1] == "--live-overlay" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                let ok = await OverlayLiveCheck.run(outDir: args[2])
                exit(ok ? 0 : 1)
            }
            app.run()
            return
        }

        if args.count >= 3 && args[1] == "--preview-overlay" {
            Task { @MainActor in
                OverlayPreview.render(to: args[2])
                exit(0)
            }
            RunLoop.main.run()
            return
        }

        if args.count >= 3 && args[1] == "--preview-completion" {
            Task { @MainActor in
                OverlayPreview.renderCompletion(to: args[2])
                exit(0)
            }
            RunLoop.main.run()
            return
        }

        if args.count >= 3 && args[1] == "--preview-phone" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                exit(await PhoneWindowPreview.render(to: args[2]) ? 0 : 1)
            }
            app.run()
            return
        }

        if args.count >= 2 && args[1] == "--check-phone-live" {
            let doActions = args.contains("--actions")
            let goal = args.firstIndex(of: "--goal").flatMap { i in i + 1 < args.count ? args[i + 1] : nil }
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            Task { @MainActor in
                exit(await PhoneLiveCheck.run(doActions: doActions, goal: goal) ? 0 : 1)
            }
            app.run()
            return
        }

        if args.count >= 2 && (args[1] == "--check-coordinates" || args[1] == "--check-stream" || args[1] == "--test-capture" || args[1] == "--run-task" || args[1] == "--sim") {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                if args[1] == "--check-coordinates" {
                    do { try await CoordinateCheck.run(); exit(0) }
                    catch { print(error.localizedDescription); exit(1) }
                } else if args[1] == "--check-stream" {
                    do { try await VoiceDiagnostics.checkStream(); exit(0) }
                    catch { print(error.localizedDescription); exit(1) }
                } else if args[1] == "--test-capture" {
                    let pidArg = args.firstIndex(of: "--pid").flatMap { i in i + 1 < args.count ? Int32(args[i + 1]) : nil }
                    let queryArg = args.firstIndex(of: "--query").flatMap { i in i + 1 < args.count ? args[i + 1] : nil }
                    let ok = await runCaptureDiagnostic(pid: pidArg, query: queryArg ?? "")
                    exit(ok ? 0 : 1)
                } else if args[1] == "--sim" {
                    let dir = args.firstIndex(of: "--sim").flatMap { i in i + 1 < args.count ? args[i + 1] : nil }
                        ?? "fixtures/stream-sim"
                    let out = args.firstIndex(of: "--out").flatMap { i in i + 1 < args.count ? args[i + 1] : nil }
                        ?? "reports/stream-sim/sim-result.json"
                    let ok = await SimRunner.run(directory: dir, outPath: out)
                    exit(ok ? 0 : 1)
                } else {
                    let ok = await runCLITask(args: args)
                    exit(ok ? 0 : 1)
                }
            }
            app.run()
            return
        }

        let app = NSApplication.shared
        let controller = AppController()
        app.setActivationPolicy(.regular)
        app.delegate = controller
        withExtendedLifetime(controller) {
            app.run()
        }
    }

    @MainActor
    private static func runCaptureDiagnostic(pid: pid_t? = nil, query: String = "") async -> Bool {
        let logger = RunLogger(echoStdout: true)
        logger.log("DIAG AXIsProcessTrusted=\(AXIsProcessTrusted()) CGPreflightScreenCaptureAccess=\(CGPreflightScreenCaptureAccess())")
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            logger.log("DIAG Displays count=\(content.displays.count)")
            for d in content.displays {
                logger.log("DIAG   displayID=\(d.displayID) frame=\(d.frame) size=\(d.width)x\(d.height)")
            }
            let target = try await WindowLocator.resolveCaptureTarget(preferredWindowID: nil, lastExternalPID: pid)
            logger.log("DIAG Target app=\(target.descriptor.appName) pid=\(target.descriptor.pid) title=\"\(target.descriptor.title)\" displayID=\(target.display.displayID) displayFrame=\(target.display.frame)")

            let axStart = monotonicMs()
            let ax = AccessibilityReader.snapshot(pid: target.descriptor.pid, fallbackRect: target.display.frame, query: query)
            let promptTree = ax.elements.map(\.model.promptLine).joined(separator: "\n")
            logger.log("DIAG AX elements=\(ax.elements.count) crawlMs=\(Int(monotonicMs() - axStart)) promptChars=\(promptTree.count) legacyChars=\(ax.elements.map(\.model.summaryLine).joined(separator: "\n").count)")
            for el in ax.elements {
                logger.log("DIAG   \(el.inWeb ? "web" : "chrome") \(el.model.summaryLine)")
            }

            let stream = ScreenChangeStream(pixelDeltaThreshold: 28, changedRatioThreshold: 0.025)
            try await stream.start(display: target.display, excludingApp: target.selfApp)
            try await Task.sleep(for: .milliseconds(2000))
            let stats = stream.currentStats
            let liveHash = stream.latestLiveFrame?.metrics.screenHash ?? 0
            let sigHash = stream.lastCapturedFrame?.metrics.screenHash ?? 0
            let err = stream.lastError
            await stream.stop()
            logger.log("DIAG 4FPS(2s) total=\(stats.totalFrames) sig=\(stats.significantFrames) skipped=\(stats.skippedFrames) liveHash=\(liveHash) sigHash=\(sigHash) error=\(err?.localizedDescription ?? "none")")
            return stats.totalFrames > 0 && err == nil
        } catch {
            logger.log("DIAG FAILED \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    private static func runCLITask(args: [String]) async -> Bool {
        guard args.count >= 3 else {
            print("请提供任务指令，例如：OhMyDive --run-task \"打开计算器并计算 12 加 34\"")
            return false
        }
        let goal = args[2]
        var maxSteps: Int? = nil
        var reflectMode: ReflectMode = .onDemand
        if let i = args.firstIndex(of: "--max-steps"), i + 1 < args.count, let n = Int(args[i + 1]) {
            maxSteps = max(1, n)
        }
        if let i = args.firstIndex(of: "--reflect"), i + 1 < args.count {
            switch args[i + 1] {
            case "always": reflectMode = .always
            case "off": reflectMode = .off
            default: reflectMode = .onDemand
            }
        }

        let key: String? = ModelCredentials.apiKey
        let overlay = ScreenOverlay()
        let takeover = TakeoverMonitor()
        let memory = ComputerMemory(storageURL: ComputerMemory.defaultStorageURL())
        let engine = AgentEngine(overlay: overlay, takeover: takeover, memory: memory)
        engine.warmupConnections()
        let logger = RunLogger(echoStdout: true)
        let config = EngineConfig(
            policy: TaskPolicy(
                mode: .act,
                decisionMode: .automatic,
                reflectMode: reflectMode,
                useComputerMemory: true,
                maxSteps: maxSteps
            ),
            capture: MacCaptureSettings(
                changeRatioThreshold: 0.025,
                captureScope: .auto,
                lastExternalPID: nil
            )
        )

        var completed = false
        var hitConfirmation = false
        do {
            try await engine.run(
                goal: goal,
                apiKey: key,
                config: config,
                logger: logger,
                emit: { event in
                    switch event {
                    case .completed(let msg):
                        completed = true
                        logger.log("DONE \(msg)")
                    case .suspended(let msg):
                        logger.log("SUSPENDED \(msg)")
                    case .failed(let msg):
                        logger.log("FAILED \(msg)")
                    case .interrupted(let msg):
                        logger.log("INTERRUPTED \(msg)")
                    case .planUpdated(let plan):
                        logger.log("PLAN \(plan)")
                    case .progressBoardUpdated(let board):
                        logger.log("PROGRESS_BOARD v\(board.version) \(board.compactBanner)")
                    case .reflectionNote(let rec, _):
                        logger.log("ASYNC_REFLECT \(rec.summary) | \(rec.thought)")
                    default:
                        break
                    }
                },
                setCompact: { _ in },
                confirm: { req in
                    hitConfirmation = true
                    logger.log("SAFETY_CONFIRM_REQUIRED action=\(req.targetLabel) reason=\(req.reason) (auto-denied in CLI test mode)")
                    return false
                },
                waitForGuideAdvance: {},
                onTakeover: { reason in
                    logger.log("ON_TAKEOVER \(reason)")
                }
            )
            return completed || hitConfirmation
        } catch {
            logger.log("ERROR \(error.localizedDescription)")
            return hitConfirmation
        }
    }
}
