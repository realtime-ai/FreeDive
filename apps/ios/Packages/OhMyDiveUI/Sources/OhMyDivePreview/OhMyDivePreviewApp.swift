import AppKit
import OhMyDiveCore
import OhMyDiveUI
import SwiftUI

/// macOS 桌面端预览入口：
/// - 默认模式：`swift run OhMyDivePreview` 启动真实可交互 iPhone 尺寸 SwiftUI 窗口；
/// - 截图验收模式：`swift run OhMyDivePreview --snapshot <outDir>` 渲染 6 张真实 AppKit/SwiftUI 截图。
@main
struct OhMyDivePreviewApp: App {
    @State private var store = DiveSessionStore()

    init() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--snapshot"), idx + 1 < args.count {
            let outDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            Self.renderSnapshots(to: outDir)
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup("OhMyDive Mobile") {
            OhMyDiveRootView(store: store)
                .frame(width: 402, height: 840)
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        #endif
    }

    @MainActor
    private static func renderSnapshots(to dir: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1) Home Dark (sonar stage + 2x2 Bento)
        let s1 = DiveSessionStore()
        captureHosted(OhMyDiveRootView(store: s1), to: dir.appendingPathComponent("1-dive-home.png"))

        // 2) Home with active Demo order, Global Status Banner & High-Risk Payment Approval card
        let s2 = DiveSessionStore()
        s2.mode = .demo
        s2.hasAcceptedScreenPrivacyConsent = true
        s2.startScreenShareSession()
        s2.recordCapturedFrame(sent: true, width: 540, height: 1170)
        s2.screenMetrics.framesSent = 14
        s2.screenMetrics.framesSkippedStatic = 82
        s2.updateScreenOCR([
            ScreenOCRLine(text: "美团外卖", box: ScreenNormRect(x: 0.1, y: 0.08, width: 0.3, height: 0.04)),
            ScreenOCRLine(text: "少冰美式 ¥38.00", box: ScreenNormRect(x: 0.1, y: 0.45, width: 0.5, height: 0.05)),
            ScreenOCRLine(text: "确认支付 ¥38.00", box: ScreenNormRect(x: 0.6, y: 0.88, width: 0.35, height: 0.06))
        ])
        s2.statusBanner = "高危操作已暂停：支付与财务操作"
        s2.pendingApproval = ApprovalRequest(
            category: .payment,
            appName: "美团外卖",
            actionSummary: "确认支付 ¥38.00",
            reason: "检测到支付/金额相关动作，已暂停 StopWatch 硬件指令，等待你亲自确认。",
            action: .tap(xNorm: 0.8, yNorm: 0.92, label: "确认支付 ¥38.00")
        )
        s2.activePlan = TaskPlan(
            title: "外卖点单（付款前自动停）",
            mode: .demo,
            steps: [
                PlanStep(title: "唤起 Spotlight 打开美团外卖", detail: "Cmd+Space 搜索并打开 · 18ms", state: .done, latencyMs: 18),
                PlanStep(title: "选择少冰美式加入购物车", detail: "绝对坐标点击 (0.78, 0.64) · 21ms", state: .done, latencyMs: 21),
                PlanStep(title: "等待你确认付款", detail: "按 StopWatch 黄色 A 键或点上方允许", state: .waitingApproval)
            ]
        )
        captureHosted(OhMyDiveRootView(store: s2), to: dir.appendingPathComponent("2-dive-approval.png"))

        // 3) Skills Bento Gallery (with custom skill delete button)
        let s3 = DiveSessionStore()
        s3.addCustomSkill(title: "每日财报速读", prompt: "帮我总结当前屏幕里的财报核心数据", requiresHardware: false)
        captureHosted(
            ZStack {
                OceanAtmosphereBackground()
                VStack(spacing: 0) {
                    Text("技能画廊").font(.system(size: 18, weight: .bold)).padding(.top, 18).padding(.bottom, 6)
                    SkillsView(store: s3) { _ in }
                }
            }
            .environment(\.colorScheme, .dark),
            to: dir.appendingPathComponent("3-skills-bento.png")
        )

        // 4) Hardware M5Stack StopWatch Digital Twin + Per-channel HID Diagnostics + Radar Calibration
        let s4 = DiveSessionStore()
        s4.mode = .hardware
        s4.hardwareStatus.isConnected = true
        s4.hardwareStatus.channel = "BLE HID 0x0D + GATT"
        s4.hardwareStatus.batteryPercent = 92
        s4.hardwareStatus.latencyMs = 18
        s4.latestESP32Status = ESP32DeviceStatus(
            bleConnected: true, bleEncrypted: true, hidReady: true,
            subTouch: true, subKeyboard: true, subConsumer: true, subMouse: false,
            gattSubscribed: true, emergencyStopped: false, battery: 92
        )
        s4.calibration.passed = true
        s4.calibration.lastLatencyMs = 18
        captureHosted(
            ZStack {
                OceanAtmosphereBackground()
                VStack(spacing: 0) {
                    Text("M5Stack StopWatch 伴侣").font(.system(size: 18, weight: .bold)).padding(.top, 18).padding(.bottom, 6)
                    HardwareView(store: s4)
                }
            }
            .environment(\.colorScheme, .dark),
            to: dir.appendingPathComponent("4-hardware-stopwatch.png")
        )

        // 5) Demo Virtual Phone Interactive Canvas
        let s5 = DiveSessionStore()
        s5.mode = .demo
        s5.demoCanvas = DemoCanvasState(
            currentScreenTitle: "美团外卖 · 高危拦截中",
            lastTapPoint: ScreenNormPoint(x: 0.80, y: 0.85),
            lastActionBadge: "待确认：确认支付 ¥38.00",
            typedBuffer: "少冰美式 · 不加糖",
            highlightPaymentButton: true,
            rippleSequence: 2,
            actionLog: ["• 快捷键 cmd+space (12ms)", "• 点击「选规格/加购」(18ms)", "🛡 拦截「确认支付 ¥38.00」等待确认"]
        )
        captureHosted(
            ZStack {
                OceanAtmosphereBackground()
                VStack(spacing: 0) {
                    Text("演示模式虚拟屏").font(.system(size: 18, weight: .bold)).padding(.top, 18).padding(.bottom, 6)
                    HardwareView(store: s5)
                }
            }
            .environment(\.colorScheme, .dark),
            to: dir.appendingPathComponent("5-demo-canvas.png")
        )

        // 6) Settings Sheet with Keychain AI Configuration
        let s6 = DiveSessionStore()
        try? s6.saveAPIKey("sk-preview-key")
        captureHosted(
            SettingsSheet(store: s6, isDarkMode: .constant(true))
                .environment(\.colorScheme, .dark),
            to: dir.appendingPathComponent("6-settings-ai.png")
        )
    }

    @MainActor
    private static func captureHosted<V: View>(_ view: V, to url: URL) {
        let size = NSSize(width: 402, height: 840)
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: .darkAqua)

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
        window.orderOut(nil)
    }
}
