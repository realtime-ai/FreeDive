import OhMyDiveCore
import SwiftUI

public struct SkillsView: View {
    public enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case copilot = "纯副驾"
        case hardware = "伴侣硬件"

        public var id: String { rawValue }
    }

    @Bindable private var store: DiveSessionStore
    private let onRunPrompt: (String) -> Void

    @State private var filter: Filter = .all
    @State private var showAddSheet: Bool = false
    @State private var newTitle: String = ""
    @State private var newPrompt: String = ""
    @State private var newRequiresHardware: Bool = false
    @Namespace private var filterNS

    public init(store: DiveSessionStore, onRunPrompt: @escaping (String) -> Void) {
        self.store = store
        self.onRunPrompt = onRunPrompt
    }

    private var filteredSkills: [SkillItem] {
        store.skills.filter { item in
            switch filter {
            case .all: return true
            case .copilot: return !item.requiresHardware
            case .hardware: return item.requiresHardware
            }
        }
    }

    public var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                featuredSpotlightCard
                segmentedFilterBar

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 11), GridItem(.flexible(), spacing: 11)], spacing: 11) {
                    ForEach(filteredSkills) { skill in
                        skillBentoCard(skill)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 20)
        }
        .sheet(isPresented: $showAddSheet) {
            addSkillSheet
        }
    }

    private var featuredSpotlightCard: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(0.18))
                    .frame(width: 48, height: 48)
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("一句话沉淀为常用技能")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(.white)
                Text("可挂到锁屏组件、Siri 或 Action Button 一键直达")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.84))
            }
            Spacer()
            Button {
                showAddSheet = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(DiveTheme.deepOcean)
                    .frame(width: 34, height: 34)
                    .background(.white, in: Circle())
            }
            .buttonStyle(TactileScaleButtonStyle())
            .accessibilityLabel("新建技能")
        }
        .padding(16)
        .background(DiveTheme.heroGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: DiveTheme.royalBlue.opacity(0.28), radius: 14, y: 6)
    }

    private var segmentedFilterBar: some View {
        HStack(spacing: 4) {
            ForEach(Filter.allCases) { f in
                let active = filter == f
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                        filter = f
                    }
                } label: {
                    Text(f.rawValue)
                        .font(.system(size: 12, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .contentShape(Capsule())
                        .foregroundStyle(active ? .white : .secondary)
                        .background {
                            if active {
                                Capsule()
                                    .fill(DiveTheme.accentGradient)
                                    .matchedGeometryEffect(id: "skillFilter", in: filterNS)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(DiveTheme.cardStroke, lineWidth: 1))
    }

    private func skillBentoCard(_ skill: SkillItem) -> some View {
        let tint: LinearGradient = skill.requiresHardware ? DiveTheme.mintGradient : DiveTheme.accentGradient
        let accent: Color = skill.requiresHardware ? DiveTheme.aquaGlow : DiveTheme.luminousCyan

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(tint)
                        .frame(width: 34, height: 34)
                    Image(systemName: skill.icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Spacer()
                Button {
                    onRunPrompt(skill.prompt)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(tint, in: Circle())
                }
                .buttonStyle(TactileScaleButtonStyle())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(skill.title)
                    .font(.system(size: 13.5, weight: .bold))
                    .lineLimit(1)
                Text(skill.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(minHeight: 28, alignment: .topLeading)
            }

            HStack {
                Text(skill.requiresHardware ? "需伴侣硬件" : "副驾即用")
                    .font(.system(size: 9.5, weight: .bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(accent)
                Spacer()
                if skill.isCustom {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            store.deleteCustomSkill(id: skill.id)
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除自定义技能")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .diveCard(cornerRadius: 18, padding: 13)
    }

    private var addSkillSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("技能名称")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        TextField("例如：帮我整理今日待办", text: $newTitle)
                            .textFieldStyle(.plain)
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("执行指令（自然语言）")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        TextField("详细描述你想让 OhMyDive 完成什么…", text: $newPrompt, axis: .vertical)
                            .textFieldStyle(.plain)
                            .lineLimit(3...6)
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    Toggle("需要伴侣硬件自动点击/输入", isOn: $newRequiresHardware)
                        .diveCard(cornerRadius: 14, padding: 13)
                }
                .padding(18)
            }
            .navigationTitle("新建常用技能")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAddSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.addCustomSkill(title: newTitle, prompt: newPrompt, requiresHardware: newRequiresHardware)
                        newTitle = ""
                        newPrompt = ""
                        newRequiresHardware = false
                        showAddSheet = false
                    }
                    .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty || newPrompt.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
