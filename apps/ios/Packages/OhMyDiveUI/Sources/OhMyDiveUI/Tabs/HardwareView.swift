import OhMyDiveCore
import SwiftUI

public struct HardwareView: View {
    @Bindable private var store: DiveSessionStore
    @State private var ripple1Scale: CGFloat = 0.35
    @State private var ripple1Opacity: Double = 0.0
    @State private var ripple2Scale: CGFloat = 0.35
    @State private var ripple2Opacity: Double = 0.0
    @State private var dialPulse: Bool = false

    public init(store: DiveSessionStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                stopWatchDigitalTwinCard
                telemetryStrip
                demoModeToggleCard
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
                return store.hardwareStatus.isConnected ? "HID 0x0D 就绪" : "等待蓝牙连接"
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
                         : "尚未连接实体 StopWatch · 可开启下方 Demo 演练")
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
                // Soft ambient glow under watch
                Circle()
                    .fill(ringColor.opacity(dialPulse ? 0.28 : 0.14))
                    .frame(width: 176, height: 176)
                    .blur(radius: 18)

                // Top-right Yellow Button A (Approval / Test Tap)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.99, green: 0.78, blue: 0.15), Color(red: 0.85, green: 0.56, blue: 0.04)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 14, height: 28)
                    .rotationEffect(.degrees(-32))
                    .offset(x: 72, y: -44)

                // Bottom-right Blue Button B (Physical Emergency Stop)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinearGradient(colors: [DiveTheme.luminousCyan, DiveTheme.royalBlue], startPoint: .top, endPoint: .bottom))
                    .frame(width: 14, height: 28)
                    .rotationEffect(.degrees(32))
                    .offset(x: 72, y: 44)

                // Brushed dark metal outer bezel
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

                // 466x466 Circular AMOLED face
                Circle()
                    .fill(Color(red: 0.028, green: 0.078, blue: 0.180))
                    .frame(width: 138, height: 138)

                // Luminous outer status ring inside AMOLED
                Circle()
                    .strokeBorder(ringColor, lineWidth: 3.5)
                    .frame(width: 128, height: 128)
                    .shadow(color: ringColor.opacity(0.65), radius: 6)

                // Dial interior content
                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        Text(store.hardwareStatus.isConnected ? "BLE✓" : "BLE…")
                            .foregroundStyle(store.hardwareStatus.isConnected ? DiveTheme.aquaGlow : .secondary)
                        Text(batteryLabel)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))

                    Text(dialBadgeText)
                        .font(.system(size: 10, weight: .bold))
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

                // Radar concentric rings & crosshair
                Circle().stroke(DiveTheme.luminousCyan.opacity(0.14), lineWidth: 1).frame(width: 116, height: 116)
                Circle().stroke(DiveTheme.luminousCyan.opacity(0.20), lineWidth: 1).frame(width: 76, height: 76)
                Rectangle().fill(DiveTheme.luminousCyan.opacity(0.14)).frame(height: 1).padding(.horizontal, 24)
                Rectangle().fill(DiveTheme.luminousCyan.opacity(0.14)).frame(width: 1, height: 116)

                // Dual hit ripples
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

                // Center bullseye target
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
            setupStep(number: 2, title: "开启「辅助功能 → 缩放（1×）」", detail: "保持 1× 不放大即可激活 0x0D 原生绝对坐标，无小白点。", done: store.hardwareStatus.isConnected)
            setupStep(number: 3, title: "测试靶心校准与实体 B 键急停", detail: "随时按下蓝色 B 键可立刻物理锁死输出并震动反馈。", done: store.calibration.passed)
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
