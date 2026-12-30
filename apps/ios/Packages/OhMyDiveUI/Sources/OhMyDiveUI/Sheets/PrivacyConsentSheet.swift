import OhMyDiveCore
import SwiftUI

/// App Store Guideline 5.1.2 合规：拉起系统屏幕共享前必须显式展示并获得用户知情同意。
public struct PrivacyConsentSheet: View {
    @Bindable private var store: DiveSessionStore
    @State private var agreed: Bool = false

    public init(store: DiveSessionStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            OceanAtmosphereBackground()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(DiveTheme.accentGradient)
                                .frame(width: 46, height: 46)
                            Image(systemName: "hand.raised.shield.fill")
                                .font(.title2.weight(.bold))
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("开启屏幕共享前的隐私说明")
                                .font(.system(size: 17, weight: .bold))
                            Text("透明告知画面去向与随时急停方式")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 13) {
                        consentRow(icon: "record.circle", tint: DiveTheme.crimsonStop, title: "仅在你手动开启时采集", detail: "系统顶部会持续显示红色共享提示条，App 无法在后台悄悄看屏。")
                        consentRow(icon: "lock.shield.fill", tint: DiveTheme.luminousCyan, title: "加密实时理解、不留存录像", detail: "变化画面经 TLS 加密发往 \(store.cloudConfig.mqttHost) 实时识别，任务结束即丢弃。")
                        consentRow(icon: "exclamationmark.triangle.fill", tint: DiveTheme.amberWarn, title: "高危操作强制由你确认", detail: "遇到付款、删除、密码或验证码自动暂停硬件输出，绝不越权执行。")
                        consentRow(icon: "octagon.fill", tint: DiveTheme.aquaGlow, title: "随时一秒物理急停", detail: "点顶部红条、灵动岛停止键，或按下 StopWatch 蓝色 B 键立刻中止。")
                    }
                    .diveCard(cornerRadius: 20, padding: 16)

                    Toggle(isOn: $agreed) {
                        Text("我已了解并同意将共享期间的屏幕画面加密发送至 AI 服务进行实时理解")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .tint(DiveTheme.aquaGlow)
                    .diveCard(cornerRadius: 16, padding: 13)

                    HStack(spacing: 10) {
                        Button {
                            store.showPrivacyConsentSheet = false
                        } label: {
                            Text("暂不开启")
                                .font(.system(size: 13.5, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(DiveTheme.cardStroke, lineWidth: 1))
                        }
                        .buttonStyle(TactileScaleButtonStyle())

                        Button {
                            store.acceptPrivacyConsentAndStartShare(deferNativeStart: true)
                        } label: {
                            Text("同意并开启看屏")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    agreed ? AnyShapeStyle(DiveTheme.accentGradient) : AnyShapeStyle(Color.secondary.opacity(0.3)),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                )
                        }
                        .buttonStyle(TactileScaleButtonStyle())
                        .disabled(!agreed)
                    }
                }
                .padding(20)
            }
        }
    }

    private func consentRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .bold))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
        }
    }
}
