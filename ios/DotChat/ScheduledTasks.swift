import SwiftUI

struct ScheduleTemplate: Identifiable, Sendable {
    let emoji, title, prompt, cron: String
    var browser: BrowserAction? = nil
    var id: String { title }

    static let suggestions: [Self] = [
        Self(emoji: "🎬", title: "推荐观看内容",
             prompt: "根据我的喜好推荐三部适合周末看的电影或剧集。注明类型、时长和推荐理由，不要剧透，尽量避免重复。",
             cron: "0 19 * * 5"),
        Self(emoji: "📆", title: "每天帮我签到", prompt: "在授权网站签到", cron: "0 9 * * *", browser: .checkin),
        Self(emoji: "🎁", title: "领取每日免费福利", prompt: "在授权网站领取免费福利", cron: "5 9 * * *", browser: .claim),
        Self(emoji: "🔎", title: "关注网页内容变化", prompt: "检查网页更新", cron: "0 8 * * *", browser: .watch),
        Self(emoji: "📘", title: "帮我找到下一本心仪好书",
             prompt: "结合我的阅读偏好推荐一本还没有推荐过的书。告诉我作者、看点、适合的读者和可以先试读的章节。",
             cron: "0 10 * * 0"),
        Self(emoji: "🎉", title: "帮我找点周末好玩的活动",
             prompt: "为这个周末找三个适合我的活动，列出地点、时段、预算和核实信息的来源。如果不知道我在哪座城市，先问我。无法查证时请明确说明。",
             cron: "0 18 * * 4"),
        Self(emoji: "🧹", title: "帮我收拾家里",
             prompt: "给我一份今天能在 15 分钟内完成的家务清单。每次聚焦一个区域，按顺序列出步骤和预计用时，轮换区域。",
             cron: "0 18 * * *"),
        Self(emoji: "🎴", title: "帮我学习一门语言",
             prompt: "给我一节十分钟的语言课，包含三个实用表达、一段情景对话和一道复习题。如果还不知道目标语言和我的水平，先向我确认。",
             cron: "0 8 * * 1-5"),
        Self(emoji: "🎁", title: "帮我提前做好生日安排",
             prompt: "根据我明确提供的生日信息，提醒我未来两周有哪些生日，建议适合对方的礼物和祝福，并列出准备日期。缺少信息时先问我。",
             cron: "0 9 * * 1"),
        Self(emoji: "📖", title: "帮我找适合周末阅读的好文章",
             prompt: "根据我关注的话题，推荐三篇周末值得读的文章，附上作者、可核实的原文链接和一句推荐理由。没有可靠来源时请说明。",
             cron: "0 9 * * 6"),
        Self(emoji: "👕", title: "根据我的衣橱推荐穿搭",
             prompt: "结合我告诉你的衣物、天气和日程，给我两套今天的穿搭建议。遇到缺少的信息请先询问，别假定能访问我的相册或日历。",
             cron: "30 7 * * *")
    ]
}

struct ScheduleGallery<Existing: View>: View {
    let name: String
    let hasTasks: Bool
    let creationEnabled: Bool
    let create: (ScheduleTemplate?) -> Void
    @ViewBuilder let existing: () -> Existing

    @ScaledMetric(relativeTo: .title) private var headingSize: CGFloat = 26
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if hasTasks {
                    Text("定时任务")
                        .font(.title.bold())
                        .accessibilityAddTraits(.isHeader)
                        .padding(.bottom, 8)
                }
                existing()
                if hasTasks {
                    Text("任务灵感")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 18)
                        .padding(.bottom, 4)
                } else {
                    Text("把需要持续处理的\n任务交给 \(name)")
                        .font(.system(size: headingSize, weight: .semibold))
                        .lineSpacing(3)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 26)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(ScheduleTemplate.suggestions) { suggestion in
                    suggestionButton(suggestion)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, hasTasks ? 12 : 24)
            .padding(.bottom, 12)
        }
        .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
            Button { create(nil) } label: {
                Text("新建任务").font(.headline).padding(.horizontal, 4)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(.blue)
            .disabled(!creationEnabled)
            .padding(.horizontal, 32)
            .padding(.vertical, 6)
        }
    }

    private func suggestionButton(_ item: ScheduleTemplate) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        return Button { create(item) } label: {
            HStack(spacing: 16) {
                if let action = item.browser {
                    Image(systemName: action.symbol).font(.title3).foregroundStyle(.tint)
                        .accessibilityHidden(true)
                } else {
                    Text(item.emoji).font(.title3).accessibilityHidden(true)
                }
                Text(item.title).font(.body).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground), in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.4 : 0.08)) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!creationEnabled)
        .accessibilityHint("使用此模板新建任务")
    }
}
