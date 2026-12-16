import SwiftUI
import WidgetKit

/// Claude and Codex plan usage on the Home Screen, from what Bit last heard from the Mac.
@main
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
