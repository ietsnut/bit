import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct Widgets: WidgetBundle {
    var body: some Widget {
        UsageWidget()
        LiveWidget()
    }
}

/// Claude and Codex plan usage on the Home Screen, from what Bit last heard from the Mac.
struct UsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "usage", provider: Provider()) { entry in
            UsageView(entry: entry).containerBackground(Color.surface, for: .widget)
        }
        .configurationDisplayName("Usage")
        .description("Claude, Codex and Antigravity plan usage.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct Entry: TimelineEntry {
    let date: Date
    let usage: [Usage]
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry {
        Entry(date: Date(), usage: [Usage(id: "a", agent: .claude, label: "Weekly limit", percent: 42), Usage(id: "b", agent: .codex, label: "Weekly limit", percent: 64)])
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: Date(), usage: Shared.usage.isEmpty ? placeholder(in: context).usage : Shared.usage))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: Date(), usage: Shared.usage)], policy: .after(Date().addingTimeInterval(1800))))
    }
}

struct UsageView: View {
    @Environment(\.widgetFamily) private var family
    let entry: Entry

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemLarge ? 14 : 8) {
            ForEach(Agent.allCases) { a in
                let meters = entry.usage.filter { $0.agent == a && $0.percent != nil }
                HStack(alignment: .center, spacing: 10) {
                    Image(a.rawValue).resizable().scaledToFit().frame(width: family == .systemLarge ? 34 : 26)
                    if family == .systemSmall {
                        meter(meters.first, a)
                    } else {
                        HStack(spacing: 14) {
                            ForEach(meters.prefix(2)) { meter($0, a) }
                            if meters.isEmpty { meter(nil, a) }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func meter(_ u: Usage?, _ a: Agent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(u?.percent.map { "\(Int($0.rounded()))%" } ?? "–").font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
                if family != .systemSmall, let u { Text(u.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill((u?.percent ?? 0) >= 90 ? Color.red : Color.primary).frame(width: max(4, g.size.width * min(1, (u?.percent ?? 0) / 100)))
                }
            }
            .frame(height: 5)
            if family == .systemLarge, let r = u?.resets { Text(r, style: .relative).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

// MARK: Live Activity

/// The agents at work, on the Lock Screen and in the Dynamic Island.
struct LiveWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: Live.self) { context in
            LiveList(state: context.state)
                .padding(Space.l)
                .activityBackgroundTint(Color.surface)
                .activitySystemActionForegroundColor(Color.ink)
                .widgetURL(context.state.rows.first?.url)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                // The camera takes the middle of the top, so one chat's icon and mark sit beside it and the words go below.
                DynamicIslandExpandedRegion(.leading) {
                    if let one = state.single { LiveIcon(agent: one.agent, size: 32).padding(.leading, Space.xs) }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let one = state.single { LiveMark(state: one.state, size: 24).frame(height: 32).padding(.trailing, Space.xs) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let one = state.single {
                        VStack(alignment: .leading, spacing: Space.m) {
                            LiveText(row: one)
                            if !one.choices.isEmpty { LiveChoices(row: one) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Space.xs)
                    } else {
                        LiveList(state: state, tight: true).padding(.horizontal, Space.xs)
                    }
                }
            } compactLeading: {
                HStack(spacing: 3) { ForEach(state.agents) { LiveIcon(agent: $0, size: state.agents.count > 2 ? 18 : 22) } }
            } compactTrailing: {
                LiveMark(state: state.state, size: 22)
            } minimal: {
                if state.state == .asking { LiveMark(state: .asking, size: 22) }
                else { Image("Mark").resizable().scaledToFit().frame(width: 20, height: 20) }
            }
            .keylineTint(Color.brand)
            .widgetURL(state.rows.first?.url)
        }
    }
}

extension Live.ContentState {
    /// The one chat to show large: the only one, or the one whose question can be answered here.
    var single: Live.Row? { question ?? (rows.count == 1 ? rows.first : nil) }
}

/// Every chat on a line; a question with buttons gets the space to itself.
struct LiveList: View {
    let state: Live.ContentState
    /// Titles only, for the Dynamic Island: three chats have to fit under the camera.
    var tight = false

    var body: some View {
        VStack(spacing: tight ? Space.s : Space.m) {
            ForEach(state.question.map { [$0] } ?? state.rows) { row in
                Link(destination: row.url) {
                    HStack(spacing: Space.m) {
                        LiveIcon(agent: row.agent, size: tight ? 24 : 32)
                        LiveText(row: row, line: !tight)
                        Spacer(minLength: Space.s)
                        LiveMark(state: row.state, size: 24)
                    }
                }
            }
            if let q = state.question { LiveChoices(row: q) }
        }
    }
}

struct LiveText: View {
    let row: Live.Row
    var line = true

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(row.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.ink).lineLimit(1)
            if line, let line = row.line {
                Text(line).font(.system(size: 13)).foregroundStyle(Color.muted).lineLimit(row.choices.isEmpty ? 1 : 2)
            }
        }
    }
}

struct LiveIcon: View {
    let agent: Agent
    let size: CGFloat

    // Its own small copies: iOS doesn't show a Live Activity whose images are larger than it is.
    var body: some View { Image("\(agent.rawValue)-live").resizable().scaledToFit().frame(width: size, height: size) }
}

/// Bit's typing dots, a question mark, a check or a cross.
struct LiveMark: View {
    let state: Live.Row.State
    let size: CGFloat

    var body: some View {
        Group {
            switch state {
            case .working: dots
            case .asking: symbol("questionmark", Color.brand)
            case .done: symbol("checkmark", Color.success)
            case .failed: symbol("xmark", Color.danger)
            }
        }
        .frame(width: size, height: size)
    }

    private func symbol(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).font(.system(size: size * 0.7, weight: .semibold)).foregroundStyle(color).contentTransition(.symbolEffect(.replace))
    }

    /// The app's bounce, held mid-way: iOS doesn't run endless animations here.
    private var dots: some View {
        HStack(spacing: size * 0.12) {
            ForEach(0..<3) { i in
                Circle().fill(Color.ink).frame(width: size * 0.2, height: size * 0.2).opacity([1, 0.7, 0.45][i]).offset(y: i == 0 ? -size * 0.1 : 0)
            }
        }
    }
}

struct LiveChoices: View {
    let row: Live.Row

    var body: some View {
        HStack(spacing: Space.s) {
            ForEach(row.choices, id: \.self) { c in
                // Allow stands out from Deny; the options of a question are equals.
                let main = c.key == nil && c.accept
                Button(intent: AnswerIntent(row, c)) {
                    Text(c.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(main ? Color.surface : Color.ink)
                        .padding(.horizontal, Space.s)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(main ? Color.accent : Color.fill, in: .capsule)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
