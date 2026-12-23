import SwiftUI
#if os(iOS)
import VisionKit
#else
import CoreImage.CIFilterBuiltins
#endif

extension Agent {
    var icon: String { rawValue }
}

struct Root: View {
    @State private var store = Store.shared
    /// `-usage` (with `-demo`) opens the usage panel at launch, for screenshots.
    @State private var usage = Store.demo && ProcessInfo.processInfo.arguments.contains("-usage")
    #if os(iOS)
    @State private var path: [String] = []
    @State private var scanning = false
    @State private var creating = false
    #else
    @State var pick: String?
    @State private var code = false
    @State private var creating = false
    #endif

    var body: some View {
        #if os(iOS)
        if store.paired {
            NavigationStack(path: $path) {
                Sessions { path.append($0) }
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: String.self) { id in
                        if id == Terminal.id { Terminal() }
                        else if id.hasPrefix(Files.prefix) { Files(path: String(id.dropFirst(Files.prefix.count))) { path.append($0) } }
                        else { Chat(pick: id) { path = [$0] } }
                    }
                    .safeAreaBar(edge: .bottom) { bar }
            }
            .tint(Color.ink)
            .onChange(of: store.target, initial: true) { if let t = store.target { path = [t]; store.target = nil } }
            .sheet(isPresented: $usage) { UsageSheet() }
            .sheet(isPresented: $creating) { NewSheet { path = [$0] } }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    Pair { scanning = false }
                        .navigationTitle("Pair")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
                }
            }
        } else {
            Pair {}
        }
        #else
        HStack(spacing: 0) {
            Side(pick: $pick, delete: delete)
                .overlay(alignment: .topTrailing) { actions }
                .frame(width: 300)
            VStack(spacing: 0) {
                ZStack {
                    if let pick {
                        Chat(pick: pick) { self.pick = $0 }.id(pick)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color.surface)
        }
        .ignoresSafeArea(edges: .top)
        .onDeleteCommand { if let pick, !pick.hasPrefix("new") { delete(pick) } }
        .onChange(of: store.target, initial: true) { if let t = store.target { pick = t; store.target = nil } }
        .sheet(isPresented: $code) { Code { code = false } }
        .sheet(isPresented: $creating) { NewSheet { pick = $0 } }
        #endif
    }
}


#if os(macOS)
extension Root {
    /// The app's actions, at the top of the sidebar across from the window buttons.
    var actions: some View {
        HStack(spacing: 2) {
            Icon(name: "plus", help: "New session") { creating = true }.keyboardShortcut("n")
            Icon(name: "gauge.with.dots.needle.33percent", help: "Usage") { usage.toggle() }
                .popover(isPresented: $usage, arrowEdge: .bottom) { UsagePopover() }
            Icon(name: "qrcode", help: "Pair iPhone") { code = true }
        }
        // Lined up with the folders' + buttons below.
        .padding(.trailing, Space.m)
        .frame(height: 52)
    }
}

/// One plain icon button; every icon button on the Mac is this one.
struct Icon: View {
    let name: String
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(hover ? Color.ink : Color.muted)
                .frame(width: 30, height: 30)
                .background(hover ? Color.fill : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.tap)
        .onHover { hover = $0 }
        .help(help)
    }
}

/// The Mac sidebar: the iPhone's grouped sections, as rounded cards per folder.
struct Side: View {
    @Binding var pick: String?
    let delete: (String) -> Void
    private var store: Store { .shared }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xs) {
                if store.metas.isEmpty {
                    Text("No sessions").foregroundStyle(Color.faint).frame(maxWidth: .infinity).padding(.top, 40)
                }
                ForEach(groups(store), id: \.dir) { g in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(folder(g.dir))
                            Spacer()
                            Icon(name: "plus", help: "New session in \(folder(g.dir))") {
                                pick = "new:\(UserDefaults.standard.string(forKey: "agent") ?? "claude"):" + g.dir
                            }
                        }
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(Color.faint)
                        .padding(.leading, Space.s)
                        .frame(height: 24)
                        VStack(spacing: 2) {
                            ForEach(g.metas) { m in
                                Item(meta: m, on: pick == m.id, delete: { delete(m.id) }) { pick = m.id }
                            }
                        }

                    }
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.top, Space.xs)
            .padding(.bottom, Space.l)
        }
        .scrollIndicators(.never)
        .safeAreaInset(edge: .top, spacing: 0) { Color.side.frame(height: 58) }
        .background(Color.side.ignoresSafeArea())
    }

    struct Item: View {
        let meta: Meta
        let on: Bool
        let delete: () -> Void
        let tap: () -> Void
        @State private var hover = false
        @State private var editing = false
        @State private var text = ""
        @FocusState private var field: Bool

        var body: some View {
            Button(action: tap) {
                SwiftUI.Group {
                    if editing {
                        // Double-click to rename in place: Return keeps it, Escape or clicking away drops it.
                        HStack(spacing: Space.m) {
                            Badge(agent: meta.agent, height: 17)
                            TextField("", text: $text)
                                .textFieldStyle(.plain)
                                .focused($field)
                                .onSubmit {
                                    Store.shared.send(.rename(id: meta.id, title: text))
                                    editing = false
                                }
                                .onExitCommand { editing = false }
                                .onChange(of: field) { if !field { editing = false } }
                        }
                    } else {
                        Line(meta: meta)
                    }
                }
                    .padding(.trailing, hover && !editing ? 26 : 0)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.ink)
                    .padding(.horizontal, 8)
                    .frame(height: 34)
                    .background(on ? Color.primary.opacity(0.13) : hover ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay {
                        if on {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(LinearGradient(colors: [Color.primary.opacity(0.3), Color.primary.opacity(0.08)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        }
                    }
                    .contentShape(.rect)
            }
            .buttonStyle(.tap)
            .simultaneousGesture(TapGesture(count: 2).onEnded { rename() })
            .contextMenu {
                Button("Rename") { rename() }
                Button("Delete", role: .destructive, action: delete)
            }
            .overlay(alignment: .trailing) {
                if hover && !editing {
                    Button(action: delete) {
                        Image(systemName: "trash").font(.system(size: 12)).foregroundStyle(Color.muted)
                            .frame(width: 26, height: 26).contentShape(.rect)
                    }
                    .buttonStyle(.tap)
                    .help("Delete")
                    .padding(.trailing, 4)
                }
            }
            .onHover { hover = $0 }
        }

        private func rename() {
            text = meta.title
            editing = true
            Task { @MainActor in field = true }
        }
    }
}
#endif

#if os(iOS)
extension Root {
    /// Floating glass controls at the bottom of the list, Rex style.
    @ViewBuilder var bar: some View {
        GlassEffectContainer(spacing: Space.m) {
            HStack(spacing: Space.m) {
                circle("qrcode.viewfinder") { scanning = true }
                Spacer()
                // One glass capsule for the actions, like the system's grouped toolbar buttons.
                HStack(spacing: 0) {
                    pill("apple.terminal") { path.append(Terminal.id) }
                    pill("folder") { path.append(Files.prefix) }
                    pill("gauge.with.dots.needle.33percent") { usage = true }
                    pill("plus") { creating = true }
                }
                .padding(.horizontal, 4)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .padding(.horizontal, Space.margin)
            .padding(.bottom, Space.xs)
        }
    }

    private func pill(_ icon: String, _ color: Color = Color.ink, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { glyph(icon, color, 18).frame(width: 48, height: 48).contentShape(.rect) }
            .buttonStyle(.tap)
    }

    private func circle(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { glyph(icon, Color.ink, 18).frame(width: 48, height: 48) }
            .buttonStyle(.tap)
            .glassEffect(.regular.interactive(), in: .circle)
    }
}
#endif

#if os(macOS)
extension Root {
    func delete(_ id: String) {
        if pick == id { pick = nil }
        store.send(.delete(id: id))
    }
}
#endif

// MARK: New

/// Where a new session starts: the agent, then a folder.
struct NewSheet: View {
    let start: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("agent") private var agent = Agent.claude
    @State private var query = ""
    private var store: Store { .shared }

    private var dirs: [String] {
        query.isEmpty ? store.dirs : store.dirs.filter { folder($0).localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                ForEach(Agent.allCases) { a in
                    Button { agent = a } label: {
                        HStack(spacing: Space.s) {
                            Badge(agent: a, height: 16)
                            Text(a.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        }
                        .foregroundStyle(agent == a ? Color.ink : Color.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(agent == a ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.tap)
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(store.dirs, id: \.self) { d in Pick(dir: d) { dismiss(); start("new:\(agent.rawValue):\(d)") } }
                }
            }
            .scrollIndicators(.never)
            HStack {
                Spacer()
                // Escape works too, wherever the focus is.
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).controlSize(.large)
            }
        }
        .padding(Space.m)
        .frame(width: 480, height: 480)
        .background(Color.surface)
        .onExitCommand { dismiss() }
        #else
        NavigationStack {
            List {
                Section {
                    HStack(spacing: Space.s) {
                        ForEach(Agent.allCases) { a in
                            Button { agent = a } label: {
                                VStack(spacing: Space.s) {
                                    Badge(agent: a, height: 34)
                                    Text(a.name).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(agent == a ? Color.ink : Color.faint)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, Space.m)
                                .background(agent == a ? Color.fill : .clear, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous).strokeBorder(agent == a ? Color.brand : .clear, lineWidth: 2))
                                .contentShape(.rect)
                            }
                            .buttonStyle(.tap)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: Space.s, leading: Space.s, bottom: Space.s, trailing: Space.s))
                }
                Section("Folder") {
                    ForEach(dirs, id: \.self) { d in
                        Button {
                            dismiss()
                            start("new:\(agent.rawValue):\(d)")
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(folder(d)).foregroundStyle(Color.ink)
                                    Text((d as NSString).deletingLastPathComponent.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.caption).foregroundStyle(Color.faint)
                                }
                            } icon: {
                                Image(systemName: "folder").foregroundStyle(Color.brand)
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Folders")
            .navigationTitle("New session")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        #endif
    }

    #if os(macOS)
    struct Pick: View {
        let dir: String
        let tap: () -> Void
        @State private var hover = false

        var body: some View {
            Button(action: tap) {
                HStack(spacing: Space.m) {
                    Image(systemName: "folder").font(.system(size: 13)).foregroundStyle(Color.muted).frame(width: 18)
                    Text(folder(dir)).font(.system(size: 13)).foregroundStyle(Color.ink)
                    Text((dir as NSString).deletingLastPathComponent.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.system(size: 12)).foregroundStyle(Color.faint).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Space.s)
                .frame(height: 32)
                .background(hover ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(.rect)
            }
            .buttonStyle(.tap)
            .onHover { hover = $0 }
        }
    }
    #endif
}

// MARK: Usage

struct UsageSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var store: Store { .shared }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.margin) {
                    ForEach(Agent.metered) { a in
                        let meters = store.usage.filter { $0.agent == a }
                        VStack(alignment: .leading, spacing: Space.m) {
                            HStack(spacing: Space.m) {
                                Badge(agent: a, height: 28)
                                Text(a.name).font(Fonts.title)
                            }
                            if meters.isEmpty {
                                Text("No usage reported yet").font(Fonts.small).foregroundStyle(Color.faint)
                            }
                            ForEach(meters) { Meter(usage: $0) }
                        }
                        .padding(Space.l)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.raised, in: RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
                    }
                }
                .padding(Space.l)
            }
            .background(Color.surface.ignoresSafeArea())
            .navigationTitle("Usage")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onAppear { store.send(.hello) }
        #if os(macOS)
        .frame(width: 420, height: 440)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}

#if os(macOS)
/// The Mac's usage: a popover under its button, one section per agent with the system's bars.
struct UsagePopover: View {
    private var store: Store { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(Agent.metered) { a in
                let meters = store.usage.filter { $0.agent == a }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Badge(agent: a, height: 18)
                        Text(a.name).font(.headline)
                    }
                    if meters.isEmpty {
                        Text("No usage reported yet").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(meters) { m in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(m.label).font(.callout)
                                Spacer()
                                if let p = m.percent { Text("\(Int(p.rounded()))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary) }
                            }
                            if let p = m.percent {
                                ProgressView(value: min(1, p / 100)).progressViewStyle(.linear).tint(p >= 90 ? Color.danger : Color.brand).controlSize(.small)
                            }
                            let detail = [m.note, m.resets.map { "Resets \($0.formatted(.relative(presentation: .named)))" }].compactMap { $0 }.joined(separator: " · ")
                            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 300)
        .onAppear { store.send(.hello) }
    }
}
#endif

struct Meter: View {
    let usage: Usage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(usage.label).font(Fonts.body.weight(.medium))
                Spacer()
                if let p = usage.percent { Text("\(Int(p.rounded()))%").font(Fonts.body.monospacedDigit()).foregroundStyle(Color.muted) }
            }
            if let p = usage.percent {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.fill)
                        Capsule().fill(p >= 90 ? Color.danger : Color.brand).frame(width: max(6, g.size.width * min(1, p / 100)))
                    }
                }
                .frame(height: 6)
            }
            let detail = [usage.note, usage.resets.map { "Resets \(when($0))" }].compactMap { $0 }.joined(separator: " · ")
            if !detail.isEmpty { Text(detail).font(Fonts.small).foregroundStyle(Color.faint) }
        }
    }

    private func when(_ d: Date) -> String {
        d.formatted(.relative(presentation: .named))
    }
}

// MARK: Subagents

/// A session's running subagents; finished ones never show.
@MainActor func runningSubs(_ meta: Meta?) -> [Sub] { (meta?.subagents ?? []).filter { !$0.done } }

/// The pill above the composer: how many subagents are running. On iPhone it grows into a card with the list,
/// as wide as the composer; on the Mac it opens a popover.
struct SubsPill: View {
    let list: [Sub]
    @Binding var open: Bool

    #if os(iOS)
    var body: some View {
        VStack(spacing: 0) {
            Button { withAnimation(Self.grow) { open.toggle() } } label: { label }
                .buttonStyle(.tap)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xs) { ForEach(list) { SubLine(sub: $0) } }
                        .padding(.horizontal, Space.l)
                        .padding(.bottom, Space.m)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 280)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
            }
        }
        .font(Fonts.body)
        .clipShape(shape)
        // One shape throughout: at the pill's height these corners make a capsule, and open they match the composer's.
        .glassEffect(.regular.tint(open ? Color.raised.opacity(0.6) : nil).interactive(!open), in: shape)
        .animation(.snappy, value: list)
        .column(Space.s)
    }

    private static let grow = Animation.spring(duration: 0.4, bounce: 0.18)
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.large, style: .continuous) }
    #else
    var body: some View {
        Button { open.toggle() } label: { label }
        .buttonStyle(.tap)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(.snappy, value: list.count)
        .popover(isPresented: $open, arrowEdge: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(list) { SubLine(sub: $0).padding(.horizontal, Space.xs) }
                }
                .padding(Space.m)
            }
            .frame(width: 360)
            .frame(maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            .animation(.snappy, value: list)
        }
    }
    #endif

    private var label: some View {
        HStack(spacing: Space.s) {
            Lava(size: compact ? 16 : 14, grid: true)
            Text("\(list.count) \(list.count == 1 ? "subagent" : "subagents") running")
                .font(.system(size: compact ? 15 : 13, weight: .medium)).monospacedDigit()
                .contentTransition(.numericText())
            if compact, open { Spacer(minLength: 0) }
            Image(systemName: compact ? "chevron.up" : "chevron.right")
                .font(.system(size: compact ? 12 : 10, weight: .semibold)).foregroundStyle(Color.faint)
                .rotationEffect(.degrees(compact && open ? 180 : 0))
                .padding(.leading, 2)
        }
        .foregroundStyle(list.contains { $0.waiting == true } ? Color.brand : Color.ink)
        .padding(.horizontal, compact ? 16 : 14)
        .frame(height: compact ? 44 : 34)
        .contentShape(.capsule)
    }
}

/// One subagent: a turning mark while it works, what it's on, and how long it's been at it.
struct SubLine: View {
    let sub: Sub

    var body: some View {
        HStack(spacing: Space.m) {
            SwiftUI.Group {
                if sub.waiting == true {
                    Image(systemName: "questionmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.brand)
                } else if !sub.done {
                    Lava(size: 20)
                } else if sub.end != nil {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Color.faint)
                } else {
                    Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Color.faint)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(sub.name).lineLimit(2).foregroundStyle(sub.done ? Color.muted : Color.ink)
                if let line = detail {
                    Text(line).font(.system(size: 13)).foregroundStyle(Color.faint).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: Space.s)
            if let started = sub.started {
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    Text(Thinking.span((sub.ended ?? t.date).timeIntervalSince(started)))
                        .font(.system(size: 13)).monospacedDigit().foregroundStyle(Color.faint)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var detail: String? {
        if sub.waiting == true { return "Waiting for you" }
        if !sub.done, let a = sub.activity { return a }
        if let end = sub.end { return end.capitalized }
        return sub.about
    }
}

// MARK: Sessions

#if os(iOS)
/// The sessions from the bottom up: the newest sits right above the buttons, where your thumb is.
struct Sessions: View {
    let open: (String) -> Void
    /// The empty space above a list shorter than the screen, which puts it at the bottom.
    @State private var gap: CGFloat = 0
    /// Scrolled to the bottom, or about there: it stays there as sessions come and move.
    @State private var low = true
    /// A little above the bottom edge, so the list goes all the way down, its margin included.
    private static let end = UnitPoint(x: 0.5, y: 0.8)
    /// Sent down once; coming back from a chat keeps your place.
    @State private var settled = false
    private var store: Store { .shared }

    var body: some View {
        ScrollViewReader { scroll in
            list
                // A list doesn't take a default scroll anchor, so it's sent down once its rows are there.
                .task {
                    guard !settled else { return }
                    for _ in 0..<10 {
                        if let id = store.metas.first?.id { scroll.scrollTo(id, anchor: Self.end) }
                        try? await Task.sleep(for: .milliseconds(30))
                    }
                    settled = true
                }
                .onChange(of: store.metas.first?.id) { _, id in
                    if low, let id { withAnimation(.snappy) { scroll.scrollTo(id, anchor: Self.end) } }
                }
        }
    }

    private var list: some View {
        List {
            if store.metas.isEmpty || !store.online {
                Section {
                    Label(store.online ? "No sessions yet" : "Mac offline", systemImage: store.online ? "bubble.left" : "laptopcomputer.slash")
                        .foregroundStyle(Color.faint)
                }
            }
            ForEach(groups, id: \.dir) { g in
                Group(dir: g.dir, metas: g.metas.reversed(), open: open)
            }
        }
        .contentMargins(.top, gap, for: .scrollContent)
        .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY < 120 } action: { _, new in low = new }
        .onScrollGeometryChange(for: CGFloat.self) { g in
            (g.containerSize.height - g.contentSize.height - g.contentInsets.top - g.contentInsets.bottom).rounded()
        } action: { _, free in
            // A list counts its margins as content, so this is what's left on top of the gap it already has.
            let new = max(0, gap + free)
            if new != gap { gap = new }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 44)
        .environment(\.defaultMinListHeaderHeight, 0)
        // An empty row between the newest session and the buttons.
        .contentMargins(.bottom, Space.l + 54, for: .scrollContent)
        .refreshable { store.send(.hello) }
    }

    private var groups: [(dir: String, metas: [Meta])] { Bit.groups(store).reversed() }
}
#endif

/// Sessions by project folder, the most recently used folder first.
@MainActor func groups(_ store: Store) -> [(dir: String, metas: [Meta])] {
    var order: [String] = [], by: [String: [Meta]] = [:]
    for m in store.metas {
        if by[m.dir] == nil { order.append(m.dir) }
        by[m.dir, default: []].append(m)
    }
    return order.map { ($0, by[$0]!) }
}

#if os(iOS)
/// One project folder as a native section: its name, a + for a new session there, and a chevron to fold it.
/// A short swipe to the right, set off as soon as it's gone far enough. It only starts on a rightward, mostly
/// horizontal drag, so scrolling and the left swipe to delete work as before, and it runs alongside the row's own swipe.
struct RightSwipe: UIGestureRecognizerRepresentable {
    let action: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var fired = false
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            return v.x > 0 && abs(v.x) > abs(v.y) * 1.5
        }
        /// Alongside the list's own swipe, so the row still slides open with its button.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let g = UIPanGestureRecognizer()
        g.delegate = context.coordinator
        return g
    }

    func handleUIGestureRecognizerAction(_ g: UIPanGestureRecognizer, context: Context) {
        switch g.state {
        case .began: context.coordinator.fired = false
        case .changed:
            guard !context.coordinator.fired, g.translation(in: g.view).x > 40 else { return }
            context.coordinator.fired = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        default: break
        }
    }
}

struct Group: View {
    let dir: String
    let metas: [Meta]
    let open: (String) -> Void
    @State private var renaming: Meta?
    @State private var newTitle = ""

    var body: some View {
        Section {
            ForEach(metas) { m in
                NavigationLink(value: m.id) { Line(meta: m) }
                    .listRowInsets(EdgeInsets(top: 12, leading: Space.l, bottom: 12, trailing: Space.l))
                    .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { Store.shared.send(.delete(id: m.id)) }.tint(.red) }
                    // The usual swipe and button, but any swipe to the right renames at once; no need to tap it.
                    .swipeActions(edge: .leading) {
                        Button("Rename", systemImage: "pencil") { newTitle = m.title; renaming = m }.tint(.blue)
                    }
                    .gesture(RightSwipe { newTitle = m.title; renaming = m })
            }
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { m in
                TextField("Title", text: $newTitle)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { Store.shared.send(.rename(id: m.id, title: newTitle)) }
            }
        } header: {
            HStack(spacing: Space.l) {
                Text(folder(dir))
                Spacer()
                Button { open("new:\(UserDefaults.standard.string(forKey: "agent") ?? "claude"):" + dir) } label: { Image(systemName: "plus").font(.system(size: 15, weight: .semibold)) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.faint)
            .textCase(nil)
            .padding(.top, Space.s)
            .buttonStyle(.tap)
        }
    }
}

#endif

/// An agent's app icon, square.
struct Badge: View {
    let agent: Agent
    let height: CGFloat

    var body: some View {
        Image(agent.icon).resizable().scaledToFit().frame(width: height * 1.25, height: height * 1.25)
    }
}

struct Line: View {
    let meta: Meta

    var body: some View {
        HStack(spacing: Space.m) {
            Badge(agent: meta.agent, height: compact ? 24 : 17)
                .overlay(alignment: .topTrailing) {
                    if !meta.busy, meta.ask == nil, Store.shared.unread(meta) {
                        let d: CGFloat = compact ? 12 : 9
                        Circle().fill(Color.blue).frame(width: d, height: d)
                            .overlay(Circle().strokeBorder(Color.surface, lineWidth: compact ? 2 : 1.5))
                            .offset(x: d / 3, y: -d / 3)
                    }
                }
            Text(meta.title).lineLimit(1)
            Spacer(minLength: Space.s)
            // How many subagents are working, beside the session's own state.
            let subs = runningSubs(meta).count
            if subs > 0 {
                Text("\(subs)").font(.system(size: compact ? 13 : 11, weight: .medium)).monospacedDigit().foregroundStyle(Color.faint)
                    .contentTransition(.numericText())
            }
            if meta.ask != nil {
                Image(systemName: "questionmark").font(.system(size: compact ? 15 : 13, weight: .semibold)).foregroundStyle(Color.brand)
            } else if meta.busy {
                Lava(size: compact ? 20 : 17)
            }
        }
    }
}

func folder(_ path: String) -> String { (path as NSString).lastPathComponent }

// MARK: Chat

struct Chat: View {
    let id: String?
    var folder: String?
    var start: Agent?
    let opened: (String) -> Void

    /// A session id, or `new:<agent>:<folder>` for one that starts with the first message.
    init(pick: String, opened: @escaping (String) -> Void) {
        self.opened = opened
        if pick.hasPrefix("new:") {
            let parts = pick.dropFirst(4).split(separator: ":", maxSplits: 1).map(String.init)
            id = nil
            start = Agent(rawValue: parts.first ?? "")
            folder = parts.count > 1 ? parts[1] : nil
        } else {
            id = pick
        }
    }
    /// What you're writing. Only the composer reads it, so typing doesn't redraw the chat above.
    @State private var box = Draft()
    @State private var agent = Agent.claude
    @State private var dir = ""
    @State private var viewing: File?
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var far = false
    /// The composer is folded into its button, so the way down sits beside it instead of above.
    @State private var folded = false
    @State private var subs = false
    #if os(iOS)
    @State private var web: Web?
    #endif
    @State private var renaming = false
    @State private var newTitle = ""
    private var store: Store { .shared }

    private var meta: Meta? { store.metas.first { $0.id == id } }
    private var items: [Item] { Chat.strips((id.flatMap { store.items[$0] } ?? []).filter { $0.kind != .tool }) }

    /// An agent's images back to back (replies holding only images) become one reply, shown as one sideways strip.
    static func strips(_ items: [Item]) -> [Item] {
        func pictures(_ i: Item) -> Bool { i.kind == .text && i.text.isEmpty && !(i.files ?? []).isEmpty && (i.files ?? []).allSatisfy(\.shown) }
        var out: [Item] = []
        for item in items {
            if pictures(item), let last = out.last, pictures(last) { out[out.count - 1].files! += item.files! } else { out.append(item) }
        }
        return out
    }
    /// Every image in the chat, in order, so the viewer can step through them.
    private var pictures: [File] { items.flatMap { ($0.files ?? []).filter(\.shown) } }
    private var running: Bool { meta?.running ?? false }
    /// Codex only waits on its subagents: the pill already says so, so the status line under the chat goes.
    private var waiting: Bool { ["Wait for agent activity", "wait"].contains(meta?.activity) && !runningSubs(meta).isEmpty }
    private var title: String { meta?.title ?? "New session" }
    private var subtitle: String { Bit.folder(meta?.dir ?? dir) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.l) {
                let last = running ? items.last?.id : nil
                ForEach(items) { item in Bubble(item: item, live: item.id == last) { viewing = $0 }.equatable() }
                ForEach(Array((meta?.queued ?? []).enumerated()), id: \.offset) { i, q in
                    Button {
                        guard let id else { return }
                        store.send(.unqueue(id: id, index: i))
                        box.text = box.text.isEmpty ? q : q + "\n" + box.text
                    } label: {
                    Text(q)
                        .lineLimit(3)
                        .padding(.horizontal, Space.m)
                        .padding(.vertical, Space.s)
                        .foregroundStyle(Color.faint)
                        .overlay(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous).strokeBorder(Color.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.bottom, Space.s)
                        .contentShape(.rect)
                    }
                    .buttonStyle(Press())
                }
                if meta?.ask == nil, running, !waiting {
                    Thinking(started: meta?.started, activity: meta?.activity)
                }
            }
            .column()
            .padding(.vertical, Space.l)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(far ? .top : .bottom, for: .sizeChanges)
        .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY > 120 } action: { _, new in
            withAnimation(.snappy) { far = new }
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .font(Fonts.body)
        #if os(iOS)
        // Back to the chat, by a tap or a scroll: the open subagents list folds into its pill again.
        .simultaneousGesture(TapGesture().onEnded { fold() }, isEnabled: subs)
        .onScrollPhaseChange { _, phase in if phase == .interacting { fold() } }
        #endif
        .background(Color.surface.ignoresSafeArea())
        #if os(iOS)
        // Above the open composer; beside it once that's folded (below). Each where it is laid out: outside a
        // view's bounds it would show but not take taps.
        .overlay(alignment: .bottomTrailing) { down(far && !folded).padding(.trailing, Space.s) }
        #else
        .overlay(alignment: .bottom) { down(far).padding(.bottom, Space.s) }
        #endif
        .overlay {
            if id == nil {
                Badge(agent: agent, height: 56)
            }
        }
        #if os(iOS)
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                pill
                bottom.overlay(alignment: .topTrailing) {
                    down(far && folded).padding(.trailing, Space.s).padding(.top, Space.s)
                }
            }
        }
        #else
        // A solid band on the Mac, so nothing scrolls into view beside or below the composer.
        // It starts below the composer's rounded top corners, and no fade, so the chat runs right up to its curved edge.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                pill
                bottom.background(alignment: .bottom) { Color.surface.padding(.top, Space.s + Radius.large) }
            }
        }
        .scrollEdgeEffectHidden(true, for: .bottom)
        #endif
        #if os(iOS)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // On the left, right after the back button.
            ToolbarItem(placement: .topBarLeading) {
                Button { if id != nil { newTitle = title; renaming = true } } label: {
                HStack(spacing: Space.s) {
                    Badge(agent: meta?.agent ?? agent, height: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(subtitle).font(.caption).foregroundStyle(Color.faint).lineLimit(1)
                    }
                }
                .foregroundStyle(Color.ink)
                // Capped so the bar never runs out of room and folds the title into a "…" menu.
                .frame(maxWidth: 270, alignment: .leading)
                .fixedSize()
                }
                .buttonStyle(.tap)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .alert("Rename", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { if let id { store.send(.rename(id: id, title: newTitle)) } }
        }
        #endif
        .dropDestination(for: URL.self) { urls, _ in
            File.load(urls, { f in withAnimation(.snappy) { box.files.append(f) } }, { _ in })
            return !urls.isEmpty
        }
        #if os(iOS)
        .fullScreenCover(item: $viewing) { f in Viewer(files: pictures, file: f) { viewing = nil } }
        #else
        .sheet(item: $viewing) { f in Viewer(files: pictures, file: f) { viewing = nil } }
        #endif
        #if os(iOS)
        // Links open in a browser sheet over the chat; on the Mac they go to the default browser as usual.
        .environment(\.openURL, OpenURLAction { url in
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return .systemAction }
            web = Web(url: url)
            return .handled
        })
        .sheet(item: $web) { w in
            if Lan.local(w.url) { Localhost(url: w.url) } else { Browser(url: w.url).ignoresSafeArea() }
        }
        #endif
        .onChange(of: meta?.updated) { if let id { store.read(id) } }
        .onChange(of: items.first?.id) { settle() }
        .onChange(of: items.last?.id) { if items.last?.kind == .user { follow() } }
        .onDisappear {
            if let id {
                store.read(id)
                if store.showing == id { store.showing = nil }
            }
        }
        .onAppear {
            settle()
            box.text = store.drafts[key] ?? ""
            box.files = store.attachments(key)
            if let id {
                store.open(id)
                store.read(id)
            }
            if dir.isEmpty { dir = folder ?? store.dirs.first ?? "" }
            if let start { agent = start }
        }
    }

    /// The composer's height on one line, so both buttons match.
    private static let round: CGFloat = compact ? 52 : 34

    /// Back to the newest message, once you've scrolled away from it.
    private func down(_ shown: Bool) -> some View {
        ZStack {
            if shown {
                Button { withAnimation(.snappy) { position.scrollTo(edge: .bottom) } } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: compact ? 18 : 13, weight: compact ? .medium : .semibold))
                        .foregroundStyle(Color.ink)
                        .frame(width: Self.round, height: Self.round)
                        .contentShape(.circle)
                }
                .buttonStyle(.tap)
                .accessibilityLabel("Scroll to bottom")
                #if os(iOS)
                .glass(Self.round / 2)
                #else
                .background(.ultraThinMaterial, in: .circle)
                .background(Color.primary.opacity(0.05), in: .circle)
                .overlay(Circle().strokeBorder(LinearGradient(colors: [Color.primary.opacity(0.3), Color.primary.opacity(0.08)], startPoint: .top, endPoint: .bottom), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                #endif
                .transition(.scale.combined(with: .opacity))
            }
        }
    }

    #if os(iOS)
    private func fold() { if subs { withAnimation(.snappy) { subs = false } } }
    #endif

    /// Only while subagents run.
    private var pill: some View {
        let list = runningSubs(meta)
        return ZStack {
            if !list.isEmpty {
                SubsPill(list: list, open: $subs)
                    .padding(.top, Space.s)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: list.isEmpty)
        .onChange(of: list.isEmpty) { if list.isEmpty { subs = false } }
    }

    private var bottom: some View {
        VStack(spacing: 0) {
            if let id, let ask = meta?.ask {
                AskCard(session: id, ask: ask).id(ask.id)
            } else {
            Isolated {
            Composer(draft: Bindable(box).text, files: Bindable(box).files, running: running, ready: ready, send: send, stop: stop, steer: (meta?.queued.isEmpty == false && meta?.agent != .antigravity) ? { if let id { store.send(.steer(id: id)) } } : nil, commands: store.commands[meta?.agent ?? agent] ?? [], suggestion: meta?.suggestion, away: far, folds: { new in withAnimation(.snappy) { folded = new } }) {
                if let settings = meta?.settings ?? (id == nil ? store.defaults[agent] : nil) {
                    Models(settings: settings) { store.send(.config(id: id, agent: meta?.agent ?? agent, setting: $0, value: $1)) }
                }
                if let c = meta?.context {
                    Text("\(Int(c))%")
                        .font(.system(size: compact ? 14 : 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(c >= 80 ? Color.danger : Color.faint)
                        .padding(.horizontal, 4)
                        .frame(height: compact ? 36 : 28)
                        .help("Context used")
                }
            }
            .onChange(of: box.text) { store.drafts[key] = box.text.isEmpty ? nil : box.text }
            .onChange(of: box.files) { store.keep(box.files, key) }
            }
            }
        }
        .animation(.snappy, value: meta?.ask)
    }

    private var key: String { id ?? "new" }

    private var ready: Bool {
        store.online && (!box.files.isEmpty || !box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) && (id != nil || !dir.isEmpty)
    }

    private func stop() { if let id { store.send(.stop(id: id)) } }

    /// Opening a chat lands on its newest message. Lazy rows only learn their real heights as they lay out,
    /// so one jump falls short; keep pinning to the bottom while the first screenful settles.
    private func settle() {
        far = false
        Task { @MainActor in
            for _ in 0..<12 {
                position.scrollTo(edge: .bottom)
                try? await Task.sleep(for: .milliseconds(40))
            }
            far = false
        }
    }

    private func follow() {
        far = false
        withAnimation(.snappy) { position.scrollTo(edge: .bottom) }
    }

    private func send() {
        guard ready else { return }
        let t = box.text.trimmingCharacters(in: .whitespacesAndNewlines), f = box.files
        box.text = ""
        box.files = []
        // The text field can commit an autocorrection or the last keystroke just after this; clear again once it has.
        Task { @MainActor in
            box.text = ""
            store.drafts[key] = nil
            store.keep([], key)
        }
        follow()
        Sound.sent.play()
        if let id {
            store.send(.send(id: id, text: t, files: f))
        } else {
            let new = UUID().uuidString
            store.send(.create(id: new, agent: agent, dir: dir, text: t, files: f))
            opened(new)
        }
    }
}

/// The chat's unsent text and files, observed only by the views that show them.
@Observable final class Draft {
    var text = ""
    var files: [File] = []
}

/// Its content's reads count as its own, so a change to them redraws just this, not the view around it.
struct Isolated<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// The model, effort and speed, picked from a menu under one short label.
struct Models: View {
    let settings: [Setting]
    let pick: (String, String) -> Void

    var body: some View {
        Menu {
            ForEach(settings) { s in
                Picker(selection: Binding(get: { s.value }, set: { pick(s.id, $0) })) {
                    ForEach(s.choices, id: \.value) { Text($0.name).tag($0.value) }
                } label: {
                    Text(s.name)
                    Text(s.current)
                }
                .pickerStyle(.menu)
            }
        } label: {
            (Text(label).foregroundStyle(Color.ink) + Text(effort.map { " " + $0 } ?? "").foregroundStyle(Color.faint))
                .font(.system(size: compact ? 15 : 13))
                .lineLimit(1)
                .padding(.horizontal, 4)
                .frame(height: compact ? 36 : 28)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain).hand()
        .menuIndicator(.hidden)
        // As wide as its text, and cut off rather than pushing the composer off the screen.
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(-1)
        .help("Model")
    }

    private var label: String {
        var parts: [String] = []
        if let m = settings.first(where: { $0.kind == "model" }) { parts.append(m.current) }
        if let f = settings.first(where: { $0.kind == "speed" }), f.value != "off" { parts.append("Fast") }
        return parts.joined(separator: " · ")
    }

    /// How hard it thinks, in grey after the model, like "High".
    private var effort: String? {
        settings.first { $0.kind == "thought_level" }.map(\.current)
    }
}

/// One message. Equal bubbles skip redrawing, so a streaming reply redraws only itself.
struct Bubble: View, Equatable {
    let item: Item
    var live = false
    let view: (File) -> Void

    static func == (a: Bubble, b: Bubble) -> Bool { a.item == b.item && a.live == b.live }

    var body: some View {
        switch item.kind {
        case .user:
            VStack(alignment: .trailing, spacing: Space.s) {
                if let files = item.files { attachments(files, .trailing) }
                if !item.text.isEmpty {
                    Prose(text: Markdown.linked(AttributedString(item.text)))
                        .tint(Color.brand)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.fill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
            .padding(.leading, 48)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .copyable(item.text)
        case .text:
            VStack(alignment: .leading, spacing: Space.s) {
                if let files = item.files?.filter({ !$0.playable }), !files.isEmpty { attachments(files, .leading) }
                if !item.text.isEmpty { Reveal(text: item.text, live: live) }
                // Audio goes under the words that introduce it.
                ForEach((item.files ?? []).filter(\.playable)) { AudioRow(file: $0) }
            }
            .copyable(item.text)
        case .tool:
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle().fill(Color.line).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                Text(item.text).font(Fonts.mono).foregroundStyle(Color.faint).lineLimit(2)
            }
            .padding(.vertical, -Space.s + 1)
        case .error:
            Text(item.text).font(Fonts.small).foregroundStyle(Color.danger).selectable()
        }
    }

    /// Images as a row of small square thumbnails (tap to open), other files as chips under them.
    private func attachments(_ files: [File], _ edge: HorizontalAlignment) -> some View {
        let side: CGFloat = item.kind == .user ? (compact ? 72 : 84) : 280
        let images = files.filter(\.shown), others = files.filter { !$0.shown }
        return VStack(alignment: edge, spacing: Space.s) {
            if item.kind == .user {
                let row = HStack(spacing: 6) {
                    ForEach(images) { f in
                        if let image = Pictures.shared.image(f) {
                            Button { view(f) } label: {
                                image.resizable().scaledToFill()
                                    .frame(width: side, height: side)
                                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.line, lineWidth: 0.5))
                            }
                            .buttonStyle(Press())
                        }
                    }
                }
                // Too many for the width: they scroll sideways, starting from the newest edge.
                ViewThatFits(in: .horizontal) {
                    row
                    ScrollView(.horizontal) { row }
                        .scrollIndicators(.hidden)
                        .scrollClipDisabled()
                        .defaultScrollAnchor(.trailing)
                }
            } else if images.count == 1, let f = images.first, let image = Pictures.shared.image(f) {
                Button { view(f) } label: {
                    image.resizable().scaledToFit()
                        .frame(maxWidth: side, maxHeight: side)
                        .clipShape(.rect(cornerRadius: Radius.medium, style: .continuous))
                }
                .buttonStyle(Press())
            } else if !images.isEmpty {
                // Several images side by side, scrolling sideways when they don't fit.
                ScrollView(.horizontal) {
                    HStack(spacing: Space.s) {
                        ForEach(images) { f in
                            if let image = Pictures.shared.image(f) {
                                Button { view(f) } label: {
                                    // One height for all, each as wide as its shape needs.
                                    image.resizable().aspectRatio(contentMode: .fit)
                                        .frame(height: 160)
                                        .clipShape(.rect(cornerRadius: Radius.medium, style: .continuous))
                                }
                                .buttonStyle(Press())
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            ForEach(others) { f in if f.playable { AudioRow(file: f) } else { FileChip(file: f) } }
        }
    }
}

#if os(macOS)
/// The Mac's image viewer (the iPhone's is in Viewer.swift): tap, swipe down, X or Escape closes it; arrow keys or a sideways swipe step through the chat's images.
struct Viewer: View {
    let files: [File]
    let close: () -> Void
    @State private var index: Int
    @State private var drag: CGSize = .zero

    init(files: [File], file: File, close: @escaping () -> Void) {
        let list = files.contains(file) ? files : [file]
        self.files = list
        self.close = close
        _index = State(initialValue: list.firstIndex(of: file) ?? 0)
    }

    private func step(_ by: Int) {
        let next = index + by
        guard files.indices.contains(next) else { return }
        withAnimation(.snappy) { index = next; drag = .zero }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(1 - min(0.6, abs(drag.height) / 400)).ignoresSafeArea()
            if let image = Pictures.shared.image(files[index]) {
                image.resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .offset(x: drag.width, y: drag.height)
                    .id(files[index].id)
            }
            if files.count > 1 {
                Text("\(index + 1) / \(files.count)")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, Space.m)
                    .frame(height: 32)
                    .background(.regularMaterial, in: .capsule)
                    .padding(Space.l)
                    .frame(maxWidth: .infinity, alignment: .bottom)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
            }
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(.regularMaterial, in: .circle)
            }
            .buttonStyle(.tap)
            .padding(Space.l)
            .keyboardShortcut(.cancelAction)
            Button("Previous") { step(-1) }.keyboardShortcut(.leftArrow, modifiers: []).hidden()
            Button("Next") { step(1) }.keyboardShortcut(.rightArrow, modifiers: []).hidden()
        }
        .contentShape(.rect)
        .onTapGesture(perform: close)
        .gesture(DragGesture().onChanged { g in
            let t = g.translation
            drag = abs(t.width) > abs(t.height) && files.count > 1 ? CGSize(width: t.width, height: 0) : CGSize(width: 0, height: t.height)
        }.onEnded { g in
            let t = g.translation
            if abs(t.width) > abs(t.height), abs(t.width) > 80 { step(t.width < 0 ? 1 : -1) }
            else if abs(t.height) > 120 { close() }
            withAnimation(.snappy) { drag = .zero }
        })
        .presentationBackground(.clear)
        .frame(minWidth: 700, minHeight: 500)
    }
}
#endif

// MARK: Asks

extension VerticalAlignment {
    /// The middle of an option's title, so its selection circle lines up with it.
    private enum OptionTitle: AlignmentID { static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] } }
    static let optionTitle = VerticalAlignment(OptionTitle.self)
}

/// An agent's question: pick options, type an answer, or open a link, then send or skip.
struct AskCard: View {
    let session: String
    let ask: Ask
    @State private var values: [String: [String]] = [:]

    private var choices: Int { ask.fields.filter { $0.kind == .one || $0.kind == .many }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    if !ask.message.isEmpty {
                        Text(ask.message)
                            .font(.headline)
                            .foregroundStyle(Color.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Space.xs)
                    }
                    if let p = ask.permission {
                        Text(p)
                            .font(Fonts.mono)
                            .foregroundStyle(Color.muted)
                            .selectable()
                            .lineLimit(8)
                            .padding(Space.m)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    ForEach(ask.fields) { field($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .frame(maxHeight: compact ? 420 : 440)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                if let url = ask.url.flatMap(URL.init) {
                    Link(destination: url) { Text("Open").frame(maxWidth: .infinity) }.secondary()
                }
                Button { answer(false) } label: { Text(ask.permission == nil ? "Skip" : "Deny").frame(maxWidth: .infinity) }
                    .secondary()
                Button { answer(true) } label: { Text(ask.permission != nil ? "Allow" : ask.url == nil ? "Send" : "Done").fontWeight(.semibold).frame(maxWidth: .infinity) }
                    .primary()
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .controlSize(.large)
            .buttonBorderShape(.capsule)
        }
        .padding(compact ? Space.l : Space.m)
        #if os(iOS)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        #else
        .glass()
        #endif
        .column(Space.s)
        .padding(.vertical, Space.s)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Options as a plain list: a selection circle on the left, hairlines between, no boxes.
    @ViewBuilder private func field(_ f: Ask.Field) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if choices > 1, f.kind == .one || f.kind == .many {
                Text(f.title).font(.footnote.weight(.semibold)).foregroundStyle(Color.faint).padding(.horizontal, Space.xs)
            }
            switch f.kind {
            case .one, .many:
                VStack(spacing: 0) {
                    ForEach(f.options.filter { $0.value != Self.other || note(for: f) == nil }, id: \.self) { o in
                        let on = values[f.key, default: []].contains(o.value)
                        Button { pick(f, o.value) } label: {
                            HStack(alignment: .optionTitle, spacing: Space.m) {
                                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 21))
                                    .foregroundStyle(on ? Color.brand : Color.faint.opacity(0.6))
                                    .contentTransition(.symbolEffect(.replace))
                                    .frame(width: 24, alignment: .leading)
                                    .alignmentGuide(.optionTitle) { $0[VerticalAlignment.center] }
                                VStack(alignment: .leading, spacing: 2) {
                                    // The circle centres on the title, not on the title and its description together.
                                    Text(o.title).foregroundStyle(Color.ink)
                                        .alignmentGuide(.optionTitle) { $0[VerticalAlignment.center] }
                                    if let about = o.about { Text(about).font(.footnote).foregroundStyle(Color.faint).lineLimit(2) }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, Space.xs)
                            .padding(.vertical, 10)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.tap)
                    }
                    if let note = note(for: f) { other(f, note) }
                }
            case .text, .number:
                if !isNote(f) {
                HStack(spacing: Space.m) {
                    if choices > 0 {
                        Image(systemName: "pencil").font(.system(size: 17)).foregroundStyle(Color.faint).frame(width: 24, alignment: .leading)
                    }
                    TextField("", text: text(f), prompt: Text(f.kind == .text && choices > 0 ? "Other answer" : (f.about ?? f.title)).foregroundStyle(Color.faint), axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...4)
                        #if os(iOS)
                        .keyboardType(f.kind == .number ? .decimalPad : .default)
                        #endif
                }
                .padding(.horizontal, choices > 0 ? Space.xs : Space.m)
                .padding(.vertical, 12)
                .background(Color.primary.opacity(choices > 0 ? 0 : 0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            case .flag:
                Toggle(f.title, isOn: Binding(get: { values[f.key]?.first == "true" }, set: { values[f.key] = [$0 ? "true" : "false"] }))
                    .tint(Color.brand)
                    .padding(.horizontal, Space.xs)
                    .padding(.vertical, 6)
            }
        }
    }

    /// Codex's catch-all option, which its note field stands for.
    static let other = "None of the above"
    @FocusState private var typing: String?

    /// The free-text answer that goes with a question: Codex's `<key>_note`, Claude's `<key>_custom`, Antigravity's `<key>_other`.
    private func note(for f: Ask.Field) -> Ask.Field? {
        guard f.kind == .one || f.kind == .many else { return nil }
        return ask.fields.first { $0.kind == .text && ["_note", "_custom", "_other"].map { f.key + $0 }.contains($0.key) }
    }

    private func isNote(_ f: Ask.Field) -> Bool {
        ask.fields.contains { note(for: $0)?.key == f.key }
    }

    /// The typed answer as the last option: a circle and a field. Typing picks it (and, for one answer, drops the others).
    private func other(_ f: Ask.Field, _ note: Ask.Field) -> some View {
        let text = values[note.key]?.first ?? ""
        let on = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .optionTitle, spacing: Space.m) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 21))
                .foregroundStyle(on ? Color.brand : Color.faint.opacity(0.6))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24, alignment: .leading)
                .alignmentGuide(.optionTitle) { $0[VerticalAlignment.center] }
            TextField("", text: Binding(get: { text }, set: { type(f, note, $0) }), prompt: Text("Other answer").foregroundStyle(Color.faint), axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .focused($typing, equals: note.key)
                .foregroundStyle(Color.ink)
                .alignmentGuide(.optionTitle) { $0[VerticalAlignment.center] }
        }
        .padding(.horizontal, Space.xs)
        .padding(.vertical, 10)
        .contentShape(.rect)
        .onTapGesture { typing = note.key }
    }

    private func type(_ f: Ask.Field, _ note: Ask.Field, _ t: String) {
        values[note.key] = t.isEmpty ? nil : [t]
        let typed = !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let catchAll = f.options.contains { $0.value == Self.other }
        var list = values[f.key, default: []]
        if f.kind == .one, typed { list = [] }
        list.removeAll { $0 == Self.other }
        if typed, catchAll { list.append(Self.other) }
        if list != values[f.key, default: []] { withAnimation(.snappy(duration: 0.15)) { values[f.key] = list } }
    }

    private func text(_ f: Ask.Field) -> Binding<String> {
        Binding(get: { values[f.key]?.first ?? "" }, set: { values[f.key] = [$0] })
    }

    private func pick(_ f: Ask.Field, _ v: String) {
        withAnimation(.snappy(duration: 0.15)) {
            var list = values[f.key, default: []]
            if f.kind == .many {
                if let i = list.firstIndex(of: v) { list.remove(at: i) } else { list.append(v) }
            } else {
                list = list == [v] ? [] : [v]
                // One answer: picking an option drops what was typed.
                if !list.isEmpty, let n = note(for: f) { values[n.key] = nil }
            }
            values[f.key] = list
        }
    }

    private func answer(_ accept: Bool) {
        Store.shared.send(.answer(id: session, ask: ask.id, accept: accept, values: values))
    }
}

private extension View {
    /// The main action: tinted glass on iPhone, a filled button on the Mac.
    func primary() -> some View {
        #if os(iOS)
        buttonStyle(.glassProminent).tint(Color.brand)
        #else
        buttonStyle(.borderedProminent).tint(Color.brand).hand()
        #endif
    }

    func secondary() -> some View {
        #if os(iOS)
        buttonStyle(.glass).foregroundStyle(Color.ink)
        #else
        buttonStyle(.bordered).tint(Color.ink).hand()
        #endif
    }
}

// MARK: Pairing

#if os(iOS)
struct Pair: View {
    let done: () -> Void

    var body: some View {
        VStack(spacing: Space.margin) {
            Image("Mark").resizable().scaledToFit().frame(width: 44).foregroundStyle(Color.brand)
            Scanner { if Store.shared.pair($0) { done() } }
                .frame(width: 260, height: 260)
                .clipShape(RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.large, style: .continuous).strokeBorder(Color.line, lineWidth: 0.5))
            Text("Scan the code on your Mac").font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.surface.ignoresSafeArea())
    }
}

struct Scanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .fast, isHighlightingEnabled: false)
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {
        if !vc.isScanning { try? vc.startScanning() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let b) in items { if let s = b.payloadStringValue { found(s) } }
        }
    }
}
#else
/// The QR code the phone scans; a new code unpairs every phone.
struct Code: View {
    let close: () -> Void
    private var store: Store { .shared }

    var body: some View {
        VStack(spacing: Space.l) {
                if let image = qr(store.link) {
                    Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
                        .padding(Space.l)
                        .background(.white, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
                }
                Text("Scan with Bit on your iPhone").font(Fonts.small).foregroundStyle(Color.faint)
                HStack {
                    Button("New Code") { store.rekey() }
                    Spacer()
                    Button("Done", action: close).keyboardShortcut(.defaultAction)
                }
        }
        .padding(Space.margin)
        .frame(width: 250)
    }

    private func qr(_ s: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage, let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: out.extent.size)
    }
}
#endif

// MARK: Markdown

/// Streamed text, shown at an even pace a word at a time rather than in the bursts it arrives in.
/// Counts in UTF-8 bytes, which a string knows without walking it.
struct Reveal: View {
    let text: String
    let live: Bool
    @State private var target = 0
    @State private var shown: Int?
    @State private var fade = Fade.Stamps()
    /// The fade only ticks while words are arriving or still fading in; idle (a tool running, a finished reply) it costs nothing.
    @State private var moving = false
    @State private var until = Date.distantPast

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !moving)) { t in
            // Only while words fade in; settled, the Mac shows it as one selectable text.
            Markdown(text: live ? visible : text, fade: moving ? Fade(stamps: fade, now: t.date) : nil)
        }
        .onChange(of: text, initial: true) { target = text.utf8.count }
        .task(id: live) {
            guard live else {
                // Let the last words finish fading in, then stop.
                try? await Task.sleep(for: .seconds(Fade.duration + 0.1))
                moving = false
                return
            }
            // Text that's already long when you open the chat shows at once; only what comes after is paced.
            if shown == nil { shown = target > 300 ? target : 0 }
            while !Task.isCancelled {
                if let s = shown, s < target {
                    until = Date().addingTimeInterval(Fade.duration + 0.1)
                    if !moving { moving = true }
                    // A gentle ease, so the chat's growth (and the scroll that follows it) glides rather than jumps.
                    withAnimation(.easeOut(duration: 0.18)) { shown = s + max(3, (target - s) / 6) }
                } else if moving, Date() > until {
                    moving = false
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

/// The text up to the last space or line break before the paced length.
    private var visible: String {
        let u = text.utf8, n = min(shown ?? target, u.count)
        guard n < u.count else { return text }
        var i = u.index(u.startIndex, offsetBy: n)
        while i > u.startIndex {
            let b = u[u.index(before: i)]
            if b == 32 || b == 10 { break }
            i = u.index(before: i)
        }
        return String(text[..<i])
    }
}

/// Markdown, parsed once per text into plain blocks and kept, so redraws and streaming only parse what's new.
struct Markdown: View {
    let text: String
    var fade: Fade?

    enum Block {
        case code(String)
        case heading(AttributedString)
        case bullet(AttributedString, CGFloat)
        /// A numbered item: its number, text and indent.
        case number(String, AttributedString, CGFloat)
        case paragraph(AttributedString)
        /// Rows of cells, the first one the header.
        case table([[AttributedString]])
    }

    var body: some View {
        let blocks = Markdown.parse(text)
        VStack(alignment: .leading, spacing: 0) {
            #if os(macOS)
            if fade == nil {
                // Settled text: each run of prose is one native text, so a selection can cross paragraphs and list items.
                let runs = Markdown.runs(blocks)
                ForEach(runs.indices, id: \.self) { r in
                    let run = runs[r]
                    Group {
                        if run.count == 1, !Markdown.prose(blocks[run.lowerBound]) { view(blocks[run.lowerBound], run.lowerBound) }
                        else { Selectable(text: Markdown.native(blocks, run)) }
                    }
                    .padding(.top, Markdown.gap(blocks, run.lowerBound))
                }
            } else {
                ForEach(blocks.indices, id: \.self) { i in view(blocks[i], i).padding(.top, Markdown.gap(blocks, i)) }
            }
            #else
            ForEach(blocks.indices, id: \.self) { i in
                // List items sit close together; everything else gets room to breathe.
                view(blocks[i], i).padding(.top, Markdown.gap(blocks, i))
            }
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentTransition(.identity)
        .tint(Color.brand)
    }

    private static func gap(_ blocks: [Block], _ i: Int) -> CGFloat {
        if i == 0 { return 0 }
        return item(blocks[i]) && item(blocks[i - 1]) ? 6 : Space.m
    }

    @ViewBuilder private func view(_ block: Block, _ i: Int) -> some View {
                switch block {
                case .code(let code):
                    ScrollView(.horizontal) {
                        Text(code)
                            .textRenderer(Fade.Renderer(fade: fade, block: i))
                            .font(Fonts.mono)
                            .selectable()
                            .padding(Space.m)
                    }
                    .scrollIndicators(.hidden)
                    .background(Color.fill.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.small + 3, style: .continuous))
                case .heading(let t):
                    Text(t).textRenderer(Fade.Renderer(fade: fade, block: i)).font(Fonts.strong).padding(.top, 4)
                case .bullet(let t, let indent):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(Color.faint)
                        Prose(text: t, fade: fade, block: i).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, indent)
                case .paragraph(let t):
                    Prose(text: t, fade: fade, block: i).fixedSize(horizontal: false, vertical: true)
                case .number(let n, let t, let indent):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(n).monospacedDigit().foregroundStyle(Color.faint).frame(minWidth: 18, alignment: .trailing)
                        Prose(text: t, fade: fade, block: i).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, indent)
                case .table(let rows):
                    table(rows, i)
                }
    }

    /// A table as a card: a tinted header, hairlines between rows, cells that wrap past a sensible width,
    /// and a sideways scroll when it's wider than the chat.
    private func table(_ rows: [[AttributedString]], _ i: Int) -> some View {
        let columns = rows.map(\.count).max() ?? 0
        return ScrollView(.horizontal) {
            Cells(columns: columns) {
                ForEach(0..<rows.count * columns, id: \.self) { n in
                    let r = n / columns, c = n % columns
                    Cap(width: Bit.compact ? 200 : 280) {
                        Text(c < rows[r].count ? rows[r][c] : "")
                            .textRenderer(Fade.Renderer(fade: fade, block: 100_000 + i * 1_000 + r * 50 + c))
                            .fontWeight(r == 0 ? .semibold : nil)
                            .foregroundStyle(r == 0 ? Color.ink : Color.muted)
                            .selectable()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                    // Every cell fills its row, so the header's tint is one band even when a cell is empty or shorter.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(r == 0 ? Color.fill.opacity(0.6) : Color.clear)
                    .overlay(alignment: .top) { if r > 0 { Rectangle().fill(Color.fill).frame(height: 1) } }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: Radius.small + 3, style: .continuous).strokeBorder(Color.fill, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Radius.small + 3, style: .continuous))
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // On iPhone a wide table runs on to the edge of the screen instead of stopping short of it.
        .scrollClipDisabled(Bit.compact)
    }

    /// A table's cells, row by row: each column as wide as its widest cell, each row as tall as its tallest at that width.
    /// Grid sizes itself before its columns settle, so with wrapping cells it came out too short and cut off the last row.
    private struct Cells: Layout {
        let columns: Int

        private func measure(_ subviews: Subviews) -> (widths: [CGFloat], heights: [CGFloat]) {
            guard columns > 0 else { return ([], []) }
            var widths = [CGFloat](repeating: 0, count: columns)
            for i in subviews.indices { widths[i % columns] = max(widths[i % columns], ceil(subviews[i].sizeThatFits(.unspecified).width)) }
            var heights = [CGFloat](repeating: 0, count: (subviews.count + columns - 1) / columns)
            for i in subviews.indices {
                heights[i / columns] = max(heights[i / columns], ceil(subviews[i].sizeThatFits(ProposedViewSize(width: widths[i % columns], height: nil)).height))
            }
            return (widths, heights)
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let m = measure(subviews)
            return CGSize(width: m.widths.reduce(0, +), height: m.heights.reduce(0, +))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let m = measure(subviews)
            var y = bounds.minY
            for r in m.heights.indices {
                var x = bounds.minX
                for c in 0..<columns where r * columns + c < subviews.count {
                    subviews[r * columns + c].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: m.widths[c], height: m.heights[r]))
                    x += m.widths[c]
                }
                y += m.heights[r]
            }
        }
    }

    /// Lets text take up to `width` and wrap beyond it, even inside a sideways scroll that offers unlimited width.
    private struct Cap: Layout {
        let width: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews.first?.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? width, width), height: nil)) ?? .zero
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }

    #if os(macOS)
    static func prose(_ b: Block) -> Bool {
        switch b {
        case .code, .table: false
        default: true
        }
    }

    /// Blocks grouped into runs of prose, with each code block and table on its own.
    static func runs(_ blocks: [Block]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        for i in blocks.indices {
            if prose(blocks[i]), let last = out.last, last.upperBound == i, prose(blocks[last.lowerBound]) {
                out[out.count - 1] = last.lowerBound..<(i + 1)
            } else {
                out.append(i..<(i + 1))
            }
        }
        return out
    }

    /// A run of prose blocks as one attributed string, laid out like the separate views: same gaps, hanging bullets.
    static func native(_ blocks: [Block], _ run: Range<Int>) -> NSAttributedString {
        let size: CGFloat = compact ? 16 : 14
        let font = NSFont.systemFont(ofSize: size), faint = NSColor(Color.faint)
        let out = NSMutableAttributedString()
        for i in run {
            let p = NSMutableParagraphStyle()
            if i > run.lowerBound { p.paragraphSpacingBefore = gap(blocks, i) }
            var lead = NSAttributedString(), text: AttributedString, bold = false
            func hang(_ marker: String, _ indent: CGFloat, _ width: CGFloat) {
                let at = indent + width
                p.firstLineHeadIndent = indent
                p.headIndent = at
                p.tabStops = [NSTextTab(textAlignment: .left, location: at)]
                lead = NSAttributedString(string: marker + "\t", attributes: [.font: font, .foregroundColor: faint])
            }
            switch blocks[i] {
            case .heading(let t):
                text = t; bold = true
                if i > run.lowerBound { p.paragraphSpacingBefore += 4 }
            case .paragraph(let t):
                text = t
            case .bullet(let t, let indent):
                text = t
                hang("•", indent, ("•" as NSString).size(withAttributes: [.font: font]).width + 8)
            case .number(let n, let t, let indent):
                text = t
                hang(n, indent, max(18, (n as NSString).size(withAttributes: [.font: font]).width) + 6)
            case .code, .table:
                continue
            }
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            let start = out.length
            out.append(lead)
            out.append(inline(text, size: size, bold: bold))
            out.addAttribute(.paragraphStyle, value: p, range: NSRange(location: start, length: out.length - start))
        }
        return out
    }

    /// Bold, italic, code, strikethrough and links of a parsed paragraph, as AppKit attributes.
    private static func inline(_ a: AttributedString, size: CGFloat, bold: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for run in a.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = intent.contains(.code)
                ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular)
                : NSFont.systemFont(ofSize: size, weight: bold || intent.contains(.stronglyEmphasized) ? .semibold : .regular)
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let url = run.link { attrs[.link] = url }
            out.append(NSAttributedString(string: String(a[run.range].characters), attributes: attrs))
        }
        return out
    }
    #endif

    private static func item(_ b: Block) -> Bool {
        switch b {
        case .bullet, .number: true
        default: false
        }
    }

    private final class Parsed {
        let blocks: [Block]
        init(_ b: [Block]) { blocks = b }
    }

    private final class Styled {
        let text: AttributedString
        init(_ t: AttributedString) { text = t }
    }

    private static let parsed: NSCache<NSString, Parsed> = { let c = NSCache<NSString, Parsed>(); c.countLimit = 400; return c }()
    private static let styled: NSCache<NSString, Styled> = { let c = NSCache<NSString, Styled>(); c.countLimit = 4000; return c }()

    static func parse(_ text: String) -> [Block] {
        if let hit = parsed.object(forKey: text as NSString) { return hit.blocks }
        var out: [Block] = []
        for (i, part) in text.components(separatedBy: "```").enumerated() {
            if i % 2 == 1 {
                let code = part.contains("\n") ? String(part.drop { $0 != "\n" }.dropFirst()) : part
                out.append(.code(code.trimmingCharacters(in: .newlines)))
            } else {
                out += blocks(part)
            }
        }
        parsed.setObject(Parsed(out), forKey: text as NSString)
        return out
    }

    /// Headings, bullets and paragraphs; everything inline goes through AttributedString.
    private static func blocks(_ s: String) -> [Block] {
        var out: [Block] = [], para: [String] = [], rows: [[AttributedString]] = []
        func end() {
            let p = para.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !p.isEmpty { out.append(.paragraph(inline(p))) }
            para = []
            if !rows.isEmpty { out.append(.table(rows)) }
            rows = []
        }
        for line in s.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if !rows.isEmpty, !t.hasPrefix("|") { end() }
            if t.hasPrefix("|") {
                if rows.isEmpty { end() }
                var cells = t.dropFirst().components(separatedBy: "|")
                if t.hasSuffix("|"), t.count > 1 { cells.removeLast() }
                cells = cells.map { $0.trimmingCharacters(in: .whitespaces) }
                // The |---|:--:| line under the header is markup, not a row.
                if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) { continue }
                rows.append(cells.map { inline($0) })
            } else if t.hasPrefix("#") {
                end()
                out.append(.heading(inline(String(t.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces))))
            } else if let dot = t.firstIndex(where: { $0 == "." || $0 == ")" }), dot > t.startIndex, t[..<dot].count <= 3,
                      t[..<dot].allSatisfy(\.isNumber), t[t.index(after: dot)...].hasPrefix(" ") {
                end()
                out.append(.number(String(t[...dot]), inline(String(t[t.index(dot, offsetBy: 2)...])), CGFloat(line.prefix { $0 == " " }.count / 2) * 14))
            } else if t.hasPrefix("- ") || t.hasPrefix("* ") {
                end()
                out.append(.bullet(inline(String(t.dropFirst(2))), CGFloat(line.prefix { $0 == " " }.count / 2) * 14))
            } else if t.isEmpty {
                end()
            } else {
                para.append(line)
            }
        }
        end()
        return out
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Bare web addresses become links too, not only Markdown ones.
    static func linked(_ a: AttributedString) -> AttributedString {
        var a = a
        let plain = String(a.characters)
        for m in detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? [] {
            guard let url = m.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let r = Range(m.range, in: plain),
                  let lo = AttributedString.Index(r.lowerBound, within: a), let hi = AttributedString.Index(r.upperBound, within: a),
                  a[lo..<hi].runs.allSatisfy({ $0.link == nil }) else { continue }
            a[lo..<hi].link = url
        }
        // Every link, Markdown or bare, in the brand orange and underlined.
        for run in a.runs where run.link != nil {
            a[run.range].foregroundColor = Color.brand
            a[run.range].underlineStyle = .single
        }
        return a
    }

    /// Inline styling per paragraph, kept, so a streaming reply restyles only its last paragraph.
    private static func inline(_ s: String) -> AttributedString {
        if let hit = styled.object(forKey: s as NSString) { return hit.text }
        let t = linked((try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s))
        styled.setObject(Styled(t), forKey: s as NSString)
        return t
    }
}

#if os(macOS)
/// Settled chat text on the Mac: one AppKit text view, so a selection can span every paragraph and list item in it.
struct Selectable: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSTextView {
        let v = NSTextView()
        v.isEditable = false
        v.isSelectable = true
        v.drawsBackground = false
        v.isRichText = true
        v.textContainerInset = .zero
        v.textContainer?.lineFragmentPadding = 0
        v.textContainer?.widthTracksTextView = false
        v.isVerticallyResizable = false
        v.isHorizontallyResizable = false
        v.linkTextAttributes = [.foregroundColor: NSColor(Color.brand), .underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        v.delegate = context.coordinator
        return v
    }

    func updateNSView(_ v: NSTextView, context: Context) {
        // By the characters only: the colors in a freshly built string never compare equal, and setting it again
        // on every redraw (a scroll, focus, another chat updating) would drop the selection.
        if v.string != text.string { v.textStorage?.setAttributedString(text) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView v: NSTextView, context: Context) -> CGSize? {
        guard let box = v.textContainer, let layout = v.layoutManager else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 10_000
        box.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: box)
        let used = layout.usedRect(for: box)
        return CGSize(width: proposal.width == nil ? ceil(used.width) : width, height: ceil(used.height))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init) else { return false }
            Prose.open(url, OpenURLAction { NSWorkspace.shared.open($0) ? .handled : .discarded })
            return true
        }
    }
}
#endif

/// Streaming text the way Claude and ChatGPT show it: each new word fades in out of a slight blur.
/// The renderer notes when each block first had a given number of glyphs, and draws glyphs from
/// that moment on, fully settled after `duration`. Text that was there when the chat opened shows at once.
/// Selectable chat text that fades in as it streams; on the Mac, the pointer is a pointing hand over its links.
struct Prose: View {
    let text: AttributedString
    var fade: Fade? = nil
    var block = 0
    @State private var spots = LinkSpots()
    @Environment(\.openURL) private var openURL

    var body: some View {
        Prose.marked(text)
            .textRenderer(Fade.Renderer(fade: fade, block: block, spots: spots))
            .selectable()
            // Text pieced together like this no longer opens its links itself, so a click on one does.
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                guard let url = spots.links.first(where: { $0.rect.insetBy(dx: -2, dy: -2).contains(tap.location) })?.url else { return }
                Prose.open(url, openURL)
            })
            #if os(macOS)
            // Selectable text sets the caret on every move, and pointerStyle can't override it;
            // setting the hand just after it does.
            .onContinuousHover { phase in
                guard case .active(let at) = phase, spots.links.contains(where: { $0.rect.contains(at) }) else { return }
                DispatchQueue.main.async { NSCursor.pointingHand.set() }
            }
            #endif
    }

    /// On the Mac, web links open in Chrome when it's there; everything else goes the usual way.
    static func open(_ url: URL, _ openURL: OpenURLAction) {
        #if os(macOS)
        if ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        #endif
        openURL(url)
    }

    /// The text with its links marked (and their own handling off), so the renderer can tell where they're drawn.
    private static func marked(_ a: AttributedString) -> Text {
        guard a.runs.contains(where: { $0.link != nil }) else { return Text(a) }
        return a.runs[\.link].reduce(Text(verbatim: "")) { all, run in
            guard let url = run.0 else { return Text("\(all)\(Text(AttributedString(a[run.1])))") }
            var part = AttributedString(a[run.1])
            part.link = nil
            return Text("\(all)\(Text(part).customAttribute(LinkMark(url: url)))")
        }
    }
}

/// Tags link runs in a Text with where they go.
struct LinkMark: TextAttribute { let url: URL }

/// Where a Text last drew its links.
final class LinkSpots { var links: [(rect: CGRect, url: URL)] = [] }

struct Fade {
    static let duration = 0.45
    let stamps: Stamps
    let now: Date

    /// When each block's glyphs appeared: per block, glyph counts in the order they were reached, with the time.
    final class Stamps {
        var seen: [Int: [(count: Int, at: Date)]] = [:]
        var started: Date?
    }

    struct Renderer: TextRenderer {
        let fade: Fade?
        let block: Int
        var spots: LinkSpots? = nil

        func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
            spots?.links = layout.flatMap { $0 }.compactMap { run in run[LinkMark.self].map { (run.typographicBounds.rect, $0.url) } }
            guard let fade else { return draw(layout, &ctx) }
            let stamps = fade.stamps, now = fade.now
            let total = layout.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
            // The first look shows what's already there as settled; later growth is new.
            if stamps.started == nil { stamps.started = now }
            let first = now.timeIntervalSince(stamps.started!) < 0.05
            var list = stamps.seen[block] ?? []
            if total > (list.last?.count ?? 0) {
                list.append((total, first ? .distantPast : now))
                stamps.seen[block] = list
            }
            // Nothing still fading: draw it plainly.
            guard let recent = list.last, now.timeIntervalSince(recent.at) < Fade.duration else { return draw(layout, &ctx) }
            var g = 0, stamp = 0
            for line in layout {
                for run in line {
                    for slice in run {
                        while stamp < list.count - 1, g >= list[stamp].count { stamp += 1 }
                        let p = min(1, max(0, now.timeIntervalSince(list[stamp].at) / Fade.duration))
                        g += slice.count
                        if p >= 1 { ctx.draw(slice); continue }
                        let e = 1 - pow(1 - p, 3)
                        var c = ctx
                        c.opacity = e
                        if e < 0.95 { c.addFilter(.blur(radius: (1 - e) * 4)) }
                        c.draw(slice)
                    }
                }
            }
        }

        private func draw(_ layout: Text.Layout, _ ctx: inout GraphicsContext) {
            for line in layout { ctx.draw(line) }
        }
    }
}

#if os(iOS)
import SafariServices

struct Web: Identifiable {
    let url: URL
    var id: URL { url }
}

/// A web page in Safari's own sheet.
struct Browser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}
#endif

extension View {
    /// Selectable text on the Mac. On iPhone, selectable text takes over link taps (they'd skip the browser sheet),
    /// so there a long press copies the whole message instead.
    @ViewBuilder func selectable() -> some View {
        #if os(macOS)
        textSelection(.enabled)
        #else
        self
        #endif
    }

    @ViewBuilder func copyable(_ text: String) -> some View {
        #if os(iOS)
        if text.isEmpty { self } else {
            contextMenu { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text } }
        }
        #else
        self
        #endif
    }
}
