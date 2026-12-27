import AppKit
import OhMyDiveCore
import OhMyDiveUI
import SwiftUI

/// macOS 桌面端预览入口：
/// - 默认模式：`swift run OhMyDivePreview` 启动真实可交互 iPhone 尺寸 SwiftUI 窗口；
/// - 截图验收模式：`swift run OhMyDivePreview --snapshot <outDir>` 渲染 4 张真实 AppKit/SwiftUI 截图。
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

        // 2) Home with active Demo order & High-Risk Payment Approval card
        let s2 = DiveSessionStore()
        s2.mode = .demo
        s2.hasAcceptedScreenPrivacyConsent = true
        s2.startScreenShareSession()
        s2.recordCapturedFrame(sent: true, width: 540, height: 1170)
        s2.screenMetrics.framesSent = 14
        s2.screenMetrics.framesSkippedStatic = 82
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

        // 3) Skills Bento Gallery
        let s3 = DiveSessionStore()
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

        // 4) Hardware M5Stack StopWatch Digital Twin + Radar Calibration Arena
        let s4 = DiveSessionStore()
        s4.mode = .hardware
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
