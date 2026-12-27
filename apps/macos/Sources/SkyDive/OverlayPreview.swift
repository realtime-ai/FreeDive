import AppKit
import SwiftUI

/// Renders the Bibata Modern Classic cursor and water-ripple click effect at 2× Retina
/// on light and dark backgrounds for quick visual verification.
@MainActor
enum OverlayPreview {
    private struct PanelSpec {
        let title: String
        let background: Color
        let labelColor: Color
        let showRipple: Bool
        let rippleProgress: CGFloat
    }

    static func render(to path: String) {
        let panels: [PanelSpec] = [
            PanelSpec(
                title: "浅色 · Bibata 光标",
                background: Color(red: 0.98, green: 0.985, blue: 0.995),
                labelColor: Color(red: 0.25, green: 0.28, blue: 0.34),
                showRipple: false,
                rippleProgress: 0
            ),
            PanelSpec(
                title: "深色 · Bibata 光标",
                background: Color(red: 0.09, green: 0.11, blue: 0.16),
                labelColor: Color(red: 0.78, green: 0.82, blue: 0.90),
                showRipple: false,
                rippleProgress: 0
            ),
            PanelSpec(
                title: "浅色 · 点击水波纹",
                background: Color(red: 0.95, green: 0.97, blue: 1.0),
                labelColor: Color(red: 0.20, green: 0.26, blue: 0.36),
                showRipple: true,
                rippleProgress: 0.42
            ),
            PanelSpec(
                title: "深色 · 点击水波纹",
                background: Color(red: 0.08, green: 0.10, blue: 0.15),
                labelColor: Color(red: 0.78, green: 0.84, blue: 0.94),
                showRipple: true,
                rippleProgress: 0.42
            )
        ]

        let tipOffsetX = ScreenOverlay.runningCursorSize.width / 2 - ScreenOverlay.runningCursorTipInset
        let tipOffsetY = ScreenOverlay.runningCursorSize.height / 2 - ScreenOverlay.runningCursorTipInset

        let card = HStack(spacing: 0) {
            ForEach(0..<panels.count, id: \.self) { index in
                let panel = panels[index]
                ZStack {
                    panel.background
                    if panel.showRipple {
                        ClickRippleView(
                            color: ScreenOverlay.Style.acting.color,
                            initialProgress: panel.rippleProgress
                        )
                    }
                    RunningCursorView()
                        .offset(x: tipOffsetX, y: tipOffsetY)
                }
                .overlay(alignment: .bottom) {
                    Text(panel.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(panel.labelColor)
                        .padding(.bottom, 12)
                }
                .frame(width: 170, height: 170)
            }
        }

        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            print("OVERLAY_PREVIEW FAILED")
            return
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("OVERLAY_PREVIEW wrote \(path)")
        } catch {
            print("OVERLAY_PREVIEW FAILED \(error.localizedDescription)")
        }
    }

    /// Renders Option A completion feedback showcase:
    /// top Dynamic-Island result capsules (completed + interrupted/failed)
    /// and the animated cursor green checkmark badge on light & dark surfaces.
    static func renderCompletion(to path: String) {
        let tipOffsetX = ScreenOverlay.runningCursorSize.width / 2 - ScreenOverlay.runningCursorTipInset
        let tipOffsetY = ScreenOverlay.runningCursorSize.height / 2 - ScreenOverlay.runningCursorTipInset

        let showcase = VStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("顶部灵动结果胶囊（完成后 4.5s 自动收起，悬停暂停；失败/接管常驻）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.30, green: 0.34, blue: 0.42))
                CompactResultCapsuleView(
                    phase: .completed,
                    message: "已绘制马：椭圆马身、头颈、四腿、耳、眼、鬃毛与尾巴。",
                    subtitle: "已完成 · 11 步 · 24.3s",
                    onExpand: {},
                    onDismiss: {}
                )
                CompactResultCapsuleView(
                    phase: .interrupted,
                    message: "检测到键盘输入，已立即接管并停止",
                    subtitle: "已接管 · 4 步 · 6.2s",
                    onExpand: {},
                    onDismiss: {}
                )
            }

            HStack(spacing: 14) {
                ForEach(0..<2, id: \.self) { idx in
                    let isDark = idx == 1
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(isDark ? Color(red: 0.09, green: 0.11, blue: 0.16) : Color(red: 0.96, green: 0.98, blue: 1.0))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))
                            )
                        RunningCursorView()
                            .offset(x: tipOffsetX - 10, y: tipOffsetY - 8)
                        CompletionCheckmarkView(initialProgress: 0.48)
                            .offset(x: 14, y: 14)
                    }
                    .overlay(alignment: .bottom) {
                        Text(isDark ? "深色 · 光标完成对勾" : "浅色 · 光标完成对勾")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isDark ? Color.white.opacity(0.75) : Color(red: 0.25, green: 0.30, blue: 0.38))
                            .padding(.bottom, 10)
                    }
                    .frame(width: 215, height: 132)
                }
            }
        }
        .padding(22)
        .background(Color(red: 0.93, green: 0.95, blue: 0.98))

        let renderer = ImageRenderer(content: showcase)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            print("COMPLETION_PREVIEW FAILED")
            return
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("COMPLETION_PREVIEW wrote \(path)")
        } catch {
            print("COMPLETION_PREVIEW FAILED \(error.localizedDescription)")
        }
    }
}
