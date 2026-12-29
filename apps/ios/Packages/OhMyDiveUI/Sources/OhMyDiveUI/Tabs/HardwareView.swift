import OhMyDiveCore
import SwiftUI

public struct HardwareView: View {
    @Bindable private var store: DiveSessionStore
    private let onLaunchDemoTask: ((String) -> Void)?
    @State private var ripple1Scale: CGFloat = 0.35
    @State private var ripple1Opacity: Double = 0.0
    @State private var ripple2Scale: CGFloat = 0.35
    @State private var ripple2Opacity: Double = 0.0
    @State private var dialPulse: Bool = false

    public init(store: DiveSessionStore, onLaunchDemoTask: ((String) -> Void)? = nil) {
        self.store = store
        self.onLaunchDemoTask = onLaunchDemoTask
    }

    public var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                stopWatchDigitalTwinCard
                if let espStatus = store.latestESP32Status {
                    esp32ChannelStatusCard(espStatus)
                }
                telemetryStrip
                demoModeToggleCard
                if store.mode == .demo {
                    virtualDemoPhoneCanvas
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                precisionCalibrationArena
                onboardingStepsCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 22)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 2.0).repeatForever(autoreverses: true)) {
                dialPulse = true
            }
        }
    }

    // MARK: - M5Stack StopWatch 466x466 Circular AMOLED Digital Twin

    private var stopWatchDigitalTwinCard: some View {
        let ringColor: Color = {
            if store.hardwareEmergencyStopped { return DiveTheme.crimsonStop }
            switch store.mode {
            case .hardware: return store.hardwareStatus.isConnected ? DiveTheme.aquaGlow : DiveTheme.electricBlue
            case .demo: return DiveTheme.amberWarn
            case .copilot: return DiveTheme.electricBlue
            }
        }()

        let batteryLabel: String = {
            if let pct = store.hardwareStatus.batteryPercent { return "\(pct)%" }
            return store.mode == .demo ? "100%" : "--%"
        }()

        let dialBadgeText: String = {
            if store.hardwareEmergencyStopped { return "物理急停锁定" }
            if store.mode == .hardware {
                return store.hardwareStatus.isConnected ? "HID 0x0D 就绪" : store.blePhase.displayText
            }
            return store.mode == .demo ? "仿真器运行中" : "等待蓝牙配对"
        }()

        return VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.hardwareStatus.deviceName)
                        .font(.system(size: 15.5, weight: .bold))
                    Text(store.hardwareStatus.isConnected
                         ? "M5Stack StopWatch · \(store.hardwareStatus.channel)"
                         : "\(store.blePhase.displayText) · 可开启下方 Demo 演练")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(store.hardwareStatus.isConnected ? "已连接" : "免 MFi")
                    .font(.system(size: 10.5, weight: .bold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(ringColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(ringColor)
            }

            // Realistic round M5Stack StopWatch render with Yellow Button A & Blue Button B
            ZStack {
                Circle()
                    .fill(ringColor.opacity(dialPulse ? 0.28 : 0.14))
                    .frame(width: 176, height: 176)
                    .blur(radius: 18)

                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.99, green: 0.78, blue: 0.15), Color(red: 0.85, green: 0.56, blue: 0.04)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 14, height: 28)
                    .rotationEffect(.degrees(-32))
                    .offset(x: 72, y: -44)

                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinearGradient(colors: [DiveTheme.luminousCyan, DiveTheme.royalBlue], startPoint: .top, endPoint: .bottom))
                    .frame(width: 14, height: 28)
                    .rotationEffect(.degrees(32))
                    .offset(x: 72, y: 44)

                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.30), Color(white: 0.10), Color(white: 0.22)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 154, height: 154)
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 6)

                Circle()
                    .fill(Color(red: 0.028, green: 0.078, blue: 0.180))
                    .frame(width: 138, height: 138)

                Circle()
                    .strokeBorder(ringColor, lineWidth: 3.5)
                    .frame(width: 128, height: 128)
                    .shadow(color: ringColor.opacity(0.65), radius: 6)

                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        Text(store.hardwareStatus.isConnected ? "BLE✓" : "BLE…")
                            .foregroundStyle(store.hardwareStatus.isConnected ? DiveTheme.aquaGlow : .secondary)
                        Text(batteryLabel)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))

                    Text(dialBadgeText)
                        .font(.system(size: 9.5, weight: .bold))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ringColor, in: Capsule())
                        .foregroundStyle(DiveTheme.abyssNight)

                    Text("OhMyDive")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)

                    HStack(spacing: 8) {
                        Text("A 测试点")
                            .foregroundStyle(Color(red: 0.99, green: 0.85, blue: 0.38))
                        Text(store.hardwareEmergencyStopped ? "B 恢复" : "B 急停")
                            .foregroundStyle(Color(red: 0.99, green: 0.55, blue: 0.55))
                    }
                    .font(.system(size: 9, weight: .bold))
                }
            }
            .frame(height: 174)
            .onTapGesture {
                triggerRipple()
                Task { await store.runCalibrationTap() }
            }

            HStack(spacing: 8) {
                if store.hardwareEmergencyStopped {
                    Button {
                        Task { await store.resumeHardwareEmergencyStop() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "play.circle.fill")
                            Text("解除 StopWatch 急停锁定")
                                .font(.system(size: 12.5, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(DiveTheme.crimsonStop, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(TactileScaleButtonStyle())
                } else if !store.hardwareStatus.isConnected || store.mode == .copilot {
                    Button {
                        store.requestBLEScan()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                            Text("扫描并连接 OhMyDive Click")
                                .font(.system(size: 12.5, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(DiveTheme.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(TactileScaleButtonStyle())
                }
            }
        }
        .diveCard(cornerRadius: 22, padding: 16)
    }

    // MARK: - Per-Channel BLE HID Subscription Diagnostics

    private func esp32ChannelStatusCard(_ status: ESP32DeviceStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("BLE HID 通道订阅状态")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(.secondary)

            HStack(spacing: 7) {
                channelPill("加密", active: status.bleEncrypted)
                channelPill("触控 0x0D", active: status.subTouch ?? status.hidReady)
                channelPill("键盘", active: status.subKeyboard ?? status.hidReady)
                channelPill("Home", active: status.subConsumer ?? status.hidReady)
            }

            if status.needsAssistiveTouchHint {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DiveTheme.amberWarn)
                        .font(.system(size: 12))
                    Text("检测到触控通道尚未订阅：请打开 iPhone「设置 → 辅助功能 → 触控 → 辅助触控 (AssistiveTouch)」，即可启用 0x0D 绝对坐标点击与滑动。")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .background(DiveTheme.amberWarn.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .diveCard(cornerRadius: 18, padding: 14)
    }

    private func channelPill(_ title: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(active ? DiveTheme.aquaGlow : DiveTheme.amberWarn)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: 10.5, weight: .bold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background((active ? DiveTheme.aquaGlow : DiveTheme.amberWarn).opacity(0.12), in: Capsule())
        .foregroundStyle(active ? DiveTheme.aquaGlow : DiveTheme.amberWarn)
    }

    private var telemetryStrip: some View {
        HStack(spacing: 9) {
            telemetryCell(icon: "hand.tap.fill", title: "触控协议", value: store.hardwareStatus.touchMode == .digitizer0x0D ? "0x0D 绝对" : "蓝牙鼠标", tint: DiveTheme.luminousCyan)
            telemetryCell(icon: "character.textbox", title: "中文输入", value: store.textInputStrategy == .hidUnicode ? "Unicode" : "扩展键盘", tint: DiveTheme.aquaGlow)
            telemetryCell(icon: "bolt.horizontal.fill", title: "往返延迟", value: store.hardwareStatus.latencyMs.map { "\($0) ms" } ?? "待配对", tint: DiveTheme.amberWarn)
        }
    }

    private func telemetryCell(icon: String, title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .diveCard(cornerRadius: 15, padding: 11)
    }

    private var demoModeToggleCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DiveTheme.amberGradient)
                    .frame(width: 36, height: 36)
                Image(systemName: "sparkles.tv.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("硬件演示模拟器（Demo）")
                    .font(.system(size: 13.5, weight: .bold))
                Text("无实体 StopWatch 时体验全自动闭环与审核测试")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { store.mode == .demo },
                set: { enabled in
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        store.mode = enabled ? .demo : .copilot
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(DiveTheme.aquaGlow)
        }
        .diveCard(cornerRadius: 18, padding: 13)
    }

    // MARK: - Interactive Virtual Phone Demo Canvas (App Store Guideline 2.1)

    private var virtualDemoPhoneCanvas: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("虚拟手机互动演示屏")
                        .font(.system(size: 14, weight: .bold))
                    Text(store.demoCanvas.currentScreenTitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("Demo 闭环")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DiveTheme.amberWarn.opacity(0.18), in: Capsule())
                    .foregroundStyle(DiveTheme.amberWarn)
            }

            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(DiveTheme.abyssNight.opacity(0.92))

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("9:41")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                            Spacer()
                            Capsule()
                                .fill(Color.black)
                                .frame(width: 58, height: 14)
                            Spacer()
                            Text("5G 100%")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DiveTheme.aquaGlow)
                        }

                        Text(store.demoCanvas.lastActionBadge)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(DiveTheme.luminousCyan)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(DiveTheme.electricBlue.opacity(0.22), in: Capsule())

                        if !store.demoCanvas.typedBuffer.isEmpty {
                            Text(store.demoCanvas.typedBuffer)
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .lineLimit(3)
                        }

                        Spacer()

                        HStack {
                            Text("模拟界面按钮")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.5))
                            Spacer()
                            Text("确认支付 ¥38.00")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    store.demoCanvas.highlightPaymentButton
                                        ? AnyShapeStyle(DiveTheme.amberGradient)
                                        : AnyShapeStyle(Color.white.opacity(0.14)),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            store.demoCanvas.highlightPaymentButton ? DiveTheme.amberWarn : .clear,
                                            lineWidth: 1.5
                                        )
                                )
                        }
                    }
                    .padding(12)

                    if let pt = store.demoCanvas.lastTapPoint {
                        let px = CGFloat(pt.x) * geo.size.width
                        let py = CGFloat(pt.y) * geo.size.height
                        ZStack {
                            Circle()
                                .stroke(DiveTheme.aquaGlow, lineWidth: 2)
                                .frame(width: 28, height: 28)
                            Circle()
                                .fill(DiveTheme.luminousCyan)
                                .frame(width: 10, height: 10)
                        }
                        .position(x: min(max(px, 16), geo.size.width - 16), y: min(max(py, 16), geo.size.height - 16))
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: store.demoCanvas.rippleSequence)
                    }
                }
            }
            .frame(height: 158)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(DiveTheme.amberWarn.opacity(0.35), lineWidth: 1)
            )

            if !store.demoCanvas.actionLog.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(store.demoCanvas.actionLog.suffix(3).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    let prompt = "帮我点一杯少冰美式，到确认支付前停下等我确认"
                    if let onLaunchDemoTask {
                        onLaunchDemoTask(prompt)
                    } else {
                        Task { await store.submitUserPrompt(prompt) }
                    }
                } label: {
                    Text("演练付款拦截")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(DiveTheme.amberGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(TactileScaleButtonStyle())

                Button {
                    let prompt = "在备忘录新建“购物清单”，写入牛奶、鸡蛋、咖啡"
                    if let onLaunchDemoTask {
                        onLaunchDemoTask(prompt)
                    } else {
                        Task { await store.submitUserPrompt(prompt) }
                    }
                } label: {
                    Text("演练备忘录输入")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(DiveTheme.mintGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(TactileScaleButtonStyle())
            }
        }
        .diveCard(cornerRadius: 20, padding: 15)
    }

    // MARK: - Precision Polar Radar Calibration Arena

    private var precisionCalibrationArena: some View {
        let hidX = HardwareAction.toHIDCoordinate(store.calibration.targetX)
        let hidY = HardwareAction.toHIDCoordinate(store.calibration.targetY)

        return VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("雷达坐标校准台")
                        .font(.system(size: 14, weight: .bold))
                    Text("归一化 (0.50, 0.50) → HID (\(String(hidX)), \(String(hidY)))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.calibration.passed, let ms = store.calibration.lastLatencyMs {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.seal.fill")
                        Text("0.0px · \(ms)ms")
                    }
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(DiveTheme.aquaGlow)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(DiveTheme.aquaGlow.opacity(0.14), in: Capsule())
                }
            }

            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(DiveTheme.abyssNight.opacity(0.92))
                    .frame(height: 146)

                Circle().stroke(DiveTheme.luminousCyan.opacity(0.14), lineWidth: 1).frame(width: 116, height: 116)
                Circle().stroke(DiveTheme.luminousCyan.opacity(0.20), lineWidth: 1).frame(width: 76, height: 76)
                Rectangle().fill(DiveTheme.luminousCyan.opacity(0.14)).frame(height: 1).padding(.horizontal, 24)
                Rectangle().fill(DiveTheme.luminousCyan.opacity(0.14)).frame(width: 1, height: 116)

                Circle()
                    .stroke(DiveTheme.aquaGlow, lineWidth: 2)
                    .frame(width: 40, height: 40)
                    .scaleEffect(ripple1Scale)
                    .opacity(ripple1Opacity)
                Circle()
                    .stroke(DiveTheme.luminousCyan, lineWidth: 1.5)
                    .frame(width: 40, height: 40)
                    .scaleEffect(ripple2Scale)
                    .opacity(ripple2Opacity)

                ZStack {
                    Circle()
                        .stroke(store.calibration.passed ? DiveTheme.aquaGlow : DiveTheme.luminousCyan, lineWidth: 2.5)
                        .frame(width: 42, height: 42)
                    Circle()
                        .fill(store.calibration.passed ? DiveTheme.aquaGlow : DiveTheme.luminousCyan)
                        .frame(width: 12, height: 12)
                        .shadow(color: store.calibration.passed ? DiveTheme.aquaGlow : DiveTheme.luminousCyan, radius: 8)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(DiveTheme.luminousCyan.opacity(0.25), lineWidth: 1)
            )

            Button {
                triggerRipple()
                Task { await store.runCalibrationTap() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "scope")
                    Text("发送绝对坐标测试点击")
                        .font(.system(size: 13, weight: .bold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10.5)
                .background(DiveTheme.accentGradient, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .shadow(color: DiveTheme.electricBlue.opacity(0.35), radius: 8, y: 3)
            }
            .buttonStyle(TactileScaleButtonStyle())
        }
        .diveCard(cornerRadius: 20, padding: 15)
    }

    private var onboardingStepsCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("StopWatch 首次接入 3 步引导")
                .font(.system(size: 13.5, weight: .bold))

            setupStep(number: 1, title: "蓝牙配对「OhMyDive Click」", detail: "标准 BLE HID 复合外设，配对一次后自动加密回连。", done: store.hardwareStatus.isConnected)
            setupStep(number: 2, title: "开启「辅助功能 → 触控 → 辅助触控」", detail: "真机验证需要开启 AssistiveTouch，iOS 才会订阅 0x0D 绝对坐标触控通道。", done: store.latestESP32Status?.subTouch ?? store.hardwareStatus.isConnected)
            setupStep(number: 3, title: "测试靶心校准与实体 B 键急停", detail: "屏幕旋转后会自动要求重新校准；随时按蓝色 B 键可立刻物理锁死输出。", done: store.calibration.passed)
        }
        .diveCard(cornerRadius: 18, padding: 15)
    }

    private func setupStep(number: Int, title: String, detail: String, done: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(done ? DiveTheme.aquaGlow.opacity(0.2) : DiveTheme.electricBlue.opacity(0.16))
                    .frame(width: 24, height: 24)
                if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(DiveTheme.aquaGlow)
                } else {
                    Text("\(number)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(DiveTheme.luminousCyan)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func triggerRipple() {
        ripple1Scale = 0.35
        ripple1Opacity = 0.95
        ripple2Scale = 0.35
        ripple2Opacity = 0.75
        withAnimation(.easeOut(duration: 0.65)) {
            ripple1Scale = 2.7
            ripple1Opacity = 0.0
        }
        withAnimation(.easeOut(duration: 0.9).delay(0.1)) {
            ripple2Scale = 3.2
            ripple2Opacity = 0.0
        }
    }
}
