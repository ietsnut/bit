import CryptoKit
import Foundation
import ImageIO
import Observation
import SwiftUI
#if os(iOS)
import UserNotifications
import WidgetKit
#endif

/// What the screen shows. On the Mac it talks to the background host on 127.0.0.1; on the phone it goes through the relay.
@MainActor @Observable
final class Store {
    static let shared = Store()
    var metas: [Meta] = []
    var dirs: [String] = []
    var items: [String: [Item]] = [:]
    var usage: [Usage] = []
    /// What a new session of each agent will start with.
    var defaults: [Agent: [Setting]] = [:]
    /// Each agent's slash commands, for the composer's suggestions.
    var commands: [Agent: [Command]] = UserDefaults.standard.data(forKey: "commands")
        .flatMap { try? JSONDecoder().decode([Agent: [Command]].self, from: $0) } ?? [:]
    /// Unsent text per session, kept across switching chats and relaunches.
    /// Not observed: views read it once when a chat opens. Saved a moment after typing stops, not on every key.
    @ObservationIgnored var drafts: [String: String] = UserDefaults.standard.dictionary(forKey: "drafts") as? [String: String] ?? [:] {
        didSet {
            draftSave?.cancel()
            draftSave = Task { @MainActor [drafts] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                UserDefaults.standard.set(drafts, forKey: "drafts")
            }
        }
    }
    @ObservationIgnored private var draftSave: Task<Void, Never>?

    /// Saves drafts now, when the app goes to the background or quits.
    func flushDrafts() {
        draftSave?.cancel()
        UserDefaults.standard.set(drafts, forKey: "drafts")
    }
    var target: String?
    /// The Mac's terminal, as the phone shows it.
    var runs: [Run] = []
    var terminalDir = "~"
    var terminalRunning: Bool { runs.last.map { !$0.done } ?? false }
    #if os(iOS)
    /// The file browser: each folder's contents as last listed (nil inside when it couldn't be read), and transfers by id.
    var listings: [String: [DeskItem]?] = [:]
    var transfers: [String: Transfer] = [:]
    var uploads: Set<String> = []
    #endif

    /// Unsent attachments per session, kept like drafts, as files: they can be large.
    func attachments(_ key: String) -> [File] {
        (try? Data(contentsOf: Store.pending(key))).flatMap { try? PropertyListDecoder().decode([File].self, from: $0) } ?? []
    }

    func keep(_ files: [File], _ key: String) {
        let url = Store.pending(key)
        guard !files.isEmpty, let data = try? PropertyListEncoder().encode(files) else { try? FileManager.default.removeItem(at: url); return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func pending(_ key: String) -> URL {
        let name = key.map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "_" }.joined()
        return URL.applicationSupportDirectory.appending(path: "Bit/drafts/\(name).plist")
    }
    var token: String? {
        didSet {
            guard let token else { return }
            send(.device(token: token, sandbox: Store.sandbox))
            #if os(iOS)
            Island.shared.report()
            #endif
        }
    }

    /// Which of Apple's push servers this copy's tokens belong to: the sandbox when it's signed for development, as
    /// `install.sh --iphone` does, whatever the configuration. A copy from the App Store or TestFlight has no profile like that.
    static let sandbox: Bool = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: url) else { return false }
        return String(decoding: data, as: UTF8.self).range(of: "<key>aps-environment</key>\\s*<string>development</string>", options: .regularExpression) != nil
    }()

    /// A session has something new when it changed after you last looked and isn't still working.
    func unread(_ m: Meta) -> Bool { !m.running && m.updated > (m.read ?? .distantFuture).addingTimeInterval(1) }

    func read(_ id: String) { send(.read(id: id)) }
    var mac = UserDefaults.standard.string(forKey: "mac") ?? "Mac" {
        didSet { UserDefaults.standard.set(mac, forKey: "mac") }
    }
    var online = false
    /// The Mac has sent its chats since this connection came up, so the list isn't just the cached one.
    @ObservationIgnored private(set) var fresh = false
    var paired = false
    private var socket: Socket?

    /// The last list seen, so the app opens on it instead of an empty screen while the Mac answers.
    private static let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "sessions.json")
    private struct Snapshot: Codable { var metas: [Meta]; var dirs: [String] }
    private var saving = false

    private func save() {
        guard !saving, !Store.demo else { return }
        saving = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            saving = false
            try? JSONEncoder().encode(Snapshot(metas: metas, dirs: dirs)).write(to: Store.cache, options: .atomic)
        }
    }

    /// A plain coloured picture for the demo's image strips.
    static func swatch(_ hue: Int, _ w: Int, _ h: Int) -> File {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: [0.9, 0.3, 0.2, 0.5, 0.7, 0.4][hue % 6], green: [0.5, 0.7, 0.4, 0.3, 0.6, 0.8][hue % 6], blue: [0.3, 0.8, 0.9, 0.7, 0.2, 0.5][hue % 6], alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return File(name: "\(hue).png", mime: "image/png", data: data as Data)
    }

    /// A short made-up tune for the demo's audio player: 16-bit mono WAV.
    static func tune(_ name: String, _ seconds: Int) -> File {
        let rate = 22050, count = seconds * rate, notes = [262.0, 330, 392, 523, 440, 392, 330, 294]
        var data = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data += Data("RIFF".utf8); put(UInt32(36 + count * 2)); data += Data("WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16)); data += Data("data".utf8); put(UInt32(count * 2))
        for i in 0..<count {
            let t = Double(i) / Double(rate), beat = t * 2.7, into = beat - beat.rounded(.down)
            put(Int16(sin(2 * .pi * notes[Int(beat) % notes.count] * t) * exp(-3 * into) * (0.35 + 0.3 * sin(t * 0.9)) * 20000))
        }
        return Blobs.stash([File(name: name, mime: "audio/wav", data: data)])![0]
    }

    /// `-demo`: made-up sessions for screenshots, no connection, nothing saved.
    static let demo = ProcessInfo.processInfo.arguments.contains("-demo")

    init() {
        if Store.demo { fill(); return }
        if let data = try? Data(contentsOf: Store.cache), let s = try? JSONDecoder().decode(Snapshot.self, from: data) {
            // Whatever was working then may be done now; the Mac says so once it answers.
            metas = s.metas.map { var m = $0; m.running = false; m.ask = nil; return m }
            dirs = s.dirs
        }
        #if os(iOS)
        usage = Shared.usage
        #endif
        #if os(macOS)
        if let key = Key.load() { connect(key) } else {
            let key = SymmetricKey(size: .bits256)
            Key.save(key)
            connect(key)
        }
        #else
        if let key = Key.load() { connect(key) }
        #endif
    }

    #if os(macOS)
    var link: String { Key.load().map(Key.link) ?? "" }

    /// A new code unpairs every phone; the host picks it up from the Keychain.
    func rekey() {
        let key = SymmetricKey(size: .bits256)
        Key.save(key)
        socket?.send(.rekey)
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            socket?.close()
            connect(key)
        }
    }
    #endif

    /// Messages wait while the connection is still coming up.
    private var waiting: [Message] = []

    func send(_ m: Message) {
        #if os(iOS)
        // The demo has no Mac: an answer just lets that chat go on.
        if Store.demo, case .answer(let id, _, _, _) = m, let i = metas.firstIndex(where: { $0.id == id }) {
            metas[i].ask = nil
            metas[i].running = true
            return Island.shared.sync()
        }
        #endif
        if online { return socket?.send(m) ?? () }
        waiting.append(m)
    }

    /// Pairs with the Mac whose code was scanned; true when that's a new pairing.
    @discardableResult
    func pair(_ link: String) -> Bool {
        let raw = { (k: SymmetricKey) in k.withUnsafeBytes { Data($0) } }
        guard let key = Key.parse(link), !paired || Key.load().map(raw) != raw(key) else { return false }
        socket?.close()
        Key.save(key)
        metas = []
        items = [:]
        marks = [:]
        try? FileManager.default.removeItem(at: Store.chats)
        connect(key)
        return true
    }

    func wake() { socket?.connect() }

    #if os(iOS)
    /// Connects from the background, where the old connection may have died unnoticed; false when the Mac can't be reached.
    func reach() async -> Bool {
        if Store.demo || (online && UIApplication.shared.applicationState == .active) { return true }
        online = false
        fresh = false
        socket?.connect()
        for _ in 0..<80 where !online { try? await Task.sleep(for: .milliseconds(100)) }
        return online
    }
    #endif

    private func connect(_ key: SymmetricKey) {
        paired = true
        #if os(macOS)
        Daemon.start()
        let s = Socket(key: key, url: Local.url)
        #else
        let s = Socket(key: key, role: "phone")
        #endif
        s.onMessage = { [weak self] in self?.receive($0.message) }
        s.onMac = { [weak self] on in
            self?.online = on
            if !on { self?.fresh = false }
            if on {
                self?.socket?.send(.hello)
                for m in self?.waiting ?? [] { self?.socket?.send(m) }
                self?.waiting = []
                if let t = self?.token { self?.socket?.send(.device(token: t, sandbox: Store.sandbox)) }
                #if os(iOS)
                Island.shared.report()
                #endif
                // Chats on screen catch up on whatever happened while the line was down.
                if let self, let id = self.showing { self.socket?.send(.open(id: id, epoch: self.marks[id]?.epoch, rev: self.marks[id]?.rev ?? 0)) }
            }
        }
        socket = s
        s.connect()
    }

    // MARK: Chats

    /// Each chat as last seen, kept on disk so it shows at once and only what's newer has to come from the Mac.
    private struct Kept: Codable { var items: [Item]; var epoch: String; var rev: Int }
    private var marks: [String: (epoch: String, rev: Int)] = [:]
    nonisolated private static let chats = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "chats")
    private var unsaved: Set<String> = []
    private var resyncing: Set<String> = []

    nonisolated private static func file(_ id: String) -> URL { chats.appending(path: id.replacingOccurrences(of: "/", with: "_") + ".plist") }

    /// Shows what this device kept of a chat and asks the Mac for whatever changed since.
    /// The chat on screen, which catches up again after a reconnect.
    var showing: String?

    func open(_ id: String) {
        showing = id
        tidy()
        if items[id] == nil, let data = try? Data(contentsOf: Store.file(id)), let k = try? PropertyListDecoder().decode(Kept.self, from: data) {
            items[id] = k.items
            marks[id] = (k.epoch, k.rev)
        }
        send(.open(id: id, epoch: marks[id]?.epoch, rev: marks[id]?.rev ?? 0))
    }

    /// Clears notifications that have been read: the chat on screen's, and any read since on another device.
    func tidy() {
        #if os(iOS)
        let seen = Dictionary(metas.compactMap { m in m.read.map { (m.id, $0) } }, uniquingKeysWith: max)
        let showing = showing
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let ids = list.filter { n in
                let id = n.request.content.userInfo["session"] as? String ?? n.request.content.threadIdentifier
                return id == showing || seen[id].map { n.date <= $0 } == true
            }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
        #endif
    }

    /// A soft ping when an agent finishes or asks something, while Bit is in front.
    private func ping(_ before: Meta?, _ after: Meta) {
        guard let before, (before.busy && !after.busy) || (before.ask == nil && after.ask != nil) else { return }
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else { return }
        #else
        guard NSApp.isActive else { return }
        #endif
        Sound.ping.play()
    }

    /// Something didn't line up; get the whole chat again.
    private func resync(_ id: String) {
        guard resyncing.insert(id).inserted else { return }
        send(.open(id: id, epoch: nil, rev: 0))
    }

    private func keep(_ id: String) {
        guard !Store.demo else { return }
        unsaved.insert(id)
        guard unsaved.count == 1 else { return }
        Task {
            try? await Task.sleep(for: .seconds(5))
            let ids = unsaved
            unsaved = []
            let kept = ids.compactMap { id in items[id].flatMap { list in marks[id].map { (id, Kept(items: list, epoch: $0.epoch, rev: $0.rev)) } } }
            // Encoding a long chat is real work; it happens off the main thread so the UI never pays for it.
            Task.detached(priority: .background) {
                try? FileManager.default.createDirectory(at: Store.chats, withIntermediateDirectories: true)
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                for (id, k) in kept {
                    guard let data = try? encoder.encode(k) else { continue }
                    try? data.write(to: Store.file(id), options: .atomic)
                }
            }
        }
    }

    private func forget(_ id: String) {
        items[id] = nil
        marks[id] = nil
        try? FileManager.default.removeItem(at: Store.file(id))
    }

    /// Puts the newest first, the way the list shows them.
    private func upsert(_ m: Meta) {
        metas.removeAll { $0.id == m.id }
        metas.insert(m, at: metas.firstIndex { $0.updated <= m.updated } ?? metas.endIndex)
    }

    private func receive(_ m: Message) {
        #if os(iOS)
        defer {
            switch m {
            case .sessions, .meta, .removed: Island.shared.sync()
            default: break
            }
        }
        #endif
        switch m {
        case .sessions(let metas, let dirs, let mac):
            self.metas = metas
            self.dirs = dirs
            self.mac = mac
            fresh = true
            for id in items.keys where !metas.contains(where: { $0.id == id }) { items[id] = nil }
            save()
            tidy()
        case .meta(let meta):
            let before = metas.first { $0.id == meta.id }
            upsert(meta)
            save()
            ping(before, meta)
            if before?.read != meta.read { tidy() }
        case .removed(let id):
            metas.removeAll { $0.id == id }
            forget(id)
            save()
        case .dirs(let dirs):
            self.dirs = dirs
            save()
        case .usage(let meters):
            usage = meters
            #if os(iOS)
            Shared.usage = meters
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        case .terminal(let runs, let dir):
            self.runs = runs
            terminalDir = dir
        case .started(let run):
            runs.append(run)
        case .printed(let id, let text):
            if let i = runs.lastIndex(where: { $0.id == id }) { runs[i].output = String((runs[i].output + text).suffix(50_000)) }
        case .ended(let id, let code, let dir):
            if let i = runs.lastIndex(where: { $0.id == id }) { runs[i].done = true; runs[i].code = code }
            terminalDir = dir
        case .defaults(let agent, let settings):
            defaults[agent] = settings
        case .commands(let agent, let list):
            commands[agent] = list
            UserDefaults.standard.set(try? JSONEncoder().encode(commands), forKey: "commands")
        case .session(let id, let list, let epoch, let rev):
            resyncing.remove(id)
            items[id] = list
            marks[id] = (epoch, rev)
            keep(id)
        case .patch(let id, let changed, let epoch, let rev):
            guard var list = items[id] else { return }
            guard marks[id]?.epoch == epoch else { return resync(id) }
            for item in changed {
                if let i = list.lastIndex(where: { $0.id == item.id }) { list[i] = item } else { list.append(item) }
            }
            if !changed.isEmpty { items[id] = list }
            marks[id]!.rev = max(marks[id]!.rev, rev)
            keep(id)
        case .item(let id, let item):
            guard var list = items[id] else { return }
            if let i = list.lastIndex(where: { $0.id == item.id }) { list[i] = item } else { list.append(item) }
            items[id] = list
            if let r = item.rev, marks[id] != nil { marks[id]!.rev = max(marks[id]!.rev, r) }
            keep(id)
        case .delta(let id, let item, let at, let text, let rev):
            guard items[id] != nil else { return }
            guard let i = items[id]!.lastIndex(where: { $0.id == item }), items[id]![i].text.utf8.count == at else { return resync(id) }
            items[id]![i].text += text
            items[id]![i].rev = rev
            if marks[id] != nil { marks[id]!.rev = max(marks[id]!.rev, rev) }
            keep(id)
        case .blob(let ref, let data):
            Pictures.shared.arrived(ref, data)
            Player.shared.arrived(ref)
        #if os(iOS)
        case .listing(let path, let entries):
            listings[path] = .some(entries)
        case .piece(let id, let offset, let total, let data) where id.hasPrefix("blob:"):
            Player.shared.piece(String(id.dropFirst(5)), offset, total, data)
        case .piece(let id, let offset, let total, let data):
            arrived(id, offset, total, data)
        case .failed(let id, let reason):
            transfers[id]?.error = reason
            uploads.remove(id)
        case .page(let id, let status, let headers, let data, let last):
            Tunnel.shared.arrived(id, status, headers, data, last)
        #endif
        default: break
        }
    }
}

/// Images in chats, fetched from the Mac once by their hash, then read from disk and kept decoded in memory.
@MainActor @Observable
final class Pictures {
    static let shared = Pictures()
    /// Bumped when an image arrives, so views waiting on it look again.
    private(set) var arrivals = 0
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private let memory = NSCache<NSString, Box>()

    final class Box { let image: Image; init(_ i: Image) { image = i } }

    func image(_ f: File) -> Image? {
        if let data = f.data { return picture(data) }
        guard let ref = f.ref else { return nil }
        _ = arrivals
        if let b = memory.object(forKey: ref as NSString) { return b.image }
        if let data = Blobs.load(ref), let i = picture(data) {
            memory.setObject(Box(i), forKey: ref as NSString)
            return i
        }
        if asked.insert(ref).inserted { Task { Store.shared.send(.fetch(ref: ref)) } }
        return nil
    }

    func arrived(_ ref: String, _ data: Data) {
        Blobs.save(data, ref)
        asked.remove(ref)
        arrivals += 1
    }
}

extension Store {
    /// The demo: a few projects with sessions in every state, and one rich chat open.
    fileprivate func fill() {
        online = true
        paired = true
        fresh = true
        let home = "/Users/you/Code/"
        dirs = ["atlas", "pulse", "ledger"].map { home + $0 }
        let ago = { (m: Double) in Date().addingTimeInterval(-m * 60) }
        let model = Setting(id: "model", name: "Model", kind: "model", value: "opus", choices: [.init(value: "opus", name: "Opus 5.5")])
        let effort = Setting(id: "effort", name: "Effort", kind: "thought_level", value: "high", choices: [.init(value: "high", name: "High")])
        var main = Meta(id: "demo:sync", title: "Offline sync for the editor", agent: .claude, dir: home + "atlas", updated: ago(0), running: true)
        main.started = ago(3)
        main.activity = "Running the sync tests"
        main.context = 34
        main.settings = [model, effort]
        main.subagents = [Sub(id: "s1", name: "Explore", about: "Find every place that writes to the document store", activity: "Reading Store/Document.swift", started: ago(2)),
                          Sub(id: "s2", name: "Tests", about: "Cover merges after a long time offline", activity: "Writing SyncTests.swift", started: ago(1)),
                          Sub(id: "s3", name: "Review", about: "Check the conflict rules", activity: "Reading Sync/Merge.swift", started: ago(1))]
        var tests = Meta(id: "demo:tests", title: "Fix the flaky checkout test", agent: .codex, dir: home + "atlas", updated: ago(12))
        tests.read = ago(30)
        var ask = Meta(id: "demo:charts", title: "Move the charts to Swift Charts", agent: .claude, dir: home + "pulse", updated: ago(5))
        ask.ask = Ask(id: "a", message: "Keep the old charts behind a flag?", fields: [
            .init(key: "question_0", title: "Old charts", kind: .one, options: [
                .init(value: "Yes", title: "Yes, behind a flag", about: "Off by default; remove it next release"),
                .init(value: "No", title: "No, remove them now"),
            ]),
            .init(key: "question_0_custom", title: "Other", kind: .text, options: []),
        ])
        let dark = Meta(id: "demo:dark", title: "Dark mode for the dashboard", agent: .antigravity, dir: home + "pulse", updated: ago(48), read: ago(1))
        var rate = Meta(id: "demo:rate", title: "Rate limits for the public API", agent: .codex, dir: home + "ledger", updated: ago(1), running: true)
        rate.started = ago(9)
        let invoices = Meta(id: "demo:pdf", title: "Invoice PDFs with the new layout", agent: .claude, dir: home + "ledger", updated: ago(180), read: ago(60))
        var page = Meta(id: "demo:page", title: "Check the landing page", agent: .codex, dir: home + "pulse", updated: ago(0))
        page.read = ago(0)
        page.settings = [Setting(id: "model", name: "Model", kind: "model", value: "gpt", choices: [.init(value: "gpt", name: "GPT-6")]),
                         Setting(id: "effort", name: "Effort", kind: "thought_level", value: "medium", choices: [.init(value: "medium", name: "Medium")])]
        page.context = 12
        // `-working`: nobody asks anything and one just finished, for the Live Activity's other face.
        if ProcessInfo.processInfo.arguments.contains("-working") {
            ask.ask = nil
            tests.ended = ago(0)
            tests.result = "Checkout test passes 200 runs in a row"
        }
        metas = [main, tests, ask, dark, page, rate, invoices]
        // `-many`: more sessions than fit on a screen.
        if ProcessInfo.processInfo.arguments.contains("-many") {
            metas += (1...20).map { Meta(id: "demo:\($0)", title: "Older session \($0)", agent: Agent.allCases[$0 % 3], dir: home + "older\($0 / 7)", updated: ago(1000 + Double($0)), read: ago(0)) }
        }
        // `-long`: a 600-message chat, to measure scrolling and typing in a long session.
        if ProcessInfo.processInfo.arguments.contains("-long") {
            metas.insert(Meta(id: "demo:long", title: "A very long session", agent: .claude, dir: home + "atlas", updated: ago(0)), at: 0)
            items["demo:long"] = (0..<300).flatMap { i in [
                Item(kind: .user, text: "Step \(i): can you check the next part of the sync code and explain what it does?"),
                Item(kind: .text, text: """
                Step \(i) looks at **`Queue.flush()`**, which sends pending changes in order and stops at the first failure so nothing is applied twice.

                - It reads the oldest change first
                - It retries with a backoff of `2^n` seconds
                - It drops a change only after the server confirms it

                | Case | Result |
                |---|---|
                | Online | Sent at once |
                | Offline | Kept until reconnect |

                ```swift
                for change in try queue.pending() { try await server.apply(change) }
                ```
                """),
            ] }
        }
        items["demo:page"] = [
            Item(kind: .user, text: "Open the repo in Chrome and show me the README."),
            Item(kind: .text, text: "It's in front of you now, in your own Chrome. The banner and the build steps are at the top; the secrets section is right under them."),
        ]
        items["demo:sync"] = [
            Item(kind: .user, text: "Edits made offline get lost when two devices sync. Make the editor work offline and merge cleanly when it's back."),
            Item(kind: .text, text: """
            Found it: `Document.save()` overwrites the server copy, so the last device to come online wins. I've switched the store to per-field changes that merge.

            ## What changed

            1. **Local queue**: every edit is written to `PendingChanges` first, so nothing is lost without a connection.
            2. **Merge on reconnect**: changes replay in order; two edits to the same field keep the newest and log the other.
            3. **Conflict banner**: when an edit was overridden, the editor says so and offers to restore it.

            |  | Before | Now |
            |---|---|---|
            | Edit offline, then sync | Lost on the other device | Merged |
            | Same field on two devices | Last device wins | Newest edit wins, other kept |
            | App closed while offline | Lost | Saved and sent on launch |

            ```swift
            func reconnect() async throws {
                for change in try queue.pending() {
                    try await server.apply(change)
                    try queue.remove(change)
                }
            }
            ```

            Running the sync tests now.
            """),
        ]
        // `-images`: pictures back to back at the end of the first chat, to check the sideways strips.
        if ProcessInfo.processInfo.arguments.contains("-images") {
            items["demo:sync"]! += [
                Item(kind: .user, text: "Compare these.", files: (0..<6).map { Store.swatch($0, 400, 400) }),
                Item(kind: .text, text: "", files: [Store.swatch(1, 1200, 800)]),
                Item(kind: .text, text: "", files: [Store.swatch(2, 600, 900)]),
                Item(kind: .text, text: "", files: [Store.swatch(3, 1600, 600)]),
                Item(kind: .text, text: "Three views of the header, from wide to narrow."),
            ]
        }
        // `-audio`: a file you attached and two an agent made.
        if ProcessInfo.processInfo.arguments.contains("-audio") {
            items["demo:sync"]! += [
                Item(kind: .user, text: "Make a shorter version of this, and a calmer one.", files: [Store.tune("Voice memo.wav", 34)]),
                Item(kind: .text, text: "Both are ready. The short one keeps the opening; the calm one is slower and quieter.", files: [Store.tune("intro-short.wav", 8), Store.tune("intro-calm-and-slow-final-mix.wav", 75)]),
            ]
        }
        // `-table`: a table wider than an iPhone at the end of the first chat, with cells that wrap.
        if ProcessInfo.processInfo.arguments.contains("-table") {
            items["demo:sync"]!.append(Item(kind: .text, text: """
            Agreed: one pipeline, two jobs, and Cloud Run is close enough in price to be worth it.

            | RTX PRO 6000 (96 GB) | Per hour | Billing |
            |---|---|---|
            | Cloud Run, with its minimum 20 CPU and 80 GiB | ~$3.19 | only while a job runs |
            | RunPod secure pod | ~$2.69 | until you stop it, also when nothing is rendering |
            | RunPod community pod | ~$1.69 | until you stop it |

            These are third-party figures, so I'd check them against the official pricing pages.
            """))
        }
        usage = [Usage(id: "c5", agent: .claude, label: "5-hour limit", percent: 38), Usage(id: "cw", agent: .claude, label: "Weekly limit", percent: 61),
                 Usage(id: "xw", agent: .codex, label: "Weekly limit", percent: 27),
                 Usage(id: "gw", agent: .antigravity, label: "Weekly limit", percent: 14), Usage(id: "g5", agent: .antigravity, label: "5-hour limit", percent: 6)]
        #if os(iOS)
        if ProcessInfo.processInfo.arguments.contains("-widget") {
            Shared.usage = usage
            WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
        let args = ProcessInfo.processInfo.arguments
        if !args.contains("-list") { target = args.contains("-chrome") ? page.id : main.id }
    }
}
