import CryptoKit
import Foundation
import Observation
import SwiftUI
#if os(iOS)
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
    var drafts: [String: String] = UserDefaults.standard.dictionary(forKey: "drafts") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(drafts, forKey: "drafts") }
    }
    var target: String?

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
    var token: String? { didSet { if let token { send(.device(token: token, sandbox: Store.sandbox)) } } }


    #if DEBUG
    static let sandbox = true
    #else
    static let sandbox = false
    #endif

    /// A session has something new when it changed after you last looked and isn't still working.
    func unread(_ m: Meta) -> Bool { !m.running && m.updated > (m.read ?? .distantFuture).addingTimeInterval(1) }

    func read(_ id: String) { send(.read(id: id)) }
    var mac = UserDefaults.standard.string(forKey: "mac") ?? "Mac" {
        didSet { UserDefaults.standard.set(mac, forKey: "mac") }
    }
    var online = false
    var paired = false
    private var socket: Socket?

    /// The last list seen, so the app opens on it instead of an empty screen while the Mac answers.
    private static let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "sessions.json")
    private struct Snapshot: Codable { var metas: [Meta]; var dirs: [String] }
    private var saving = false

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            saving = false
            try? JSONEncoder().encode(Snapshot(metas: metas, dirs: dirs)).write(to: Store.cache, options: .atomic)
        }
    }

    init() {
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
            if on {
                self?.socket?.send(.hello)
                for m in self?.waiting ?? [] { self?.socket?.send(m) }
                self?.waiting = []
                if let t = self?.token { self?.socket?.send(.device(token: t, sandbox: Store.sandbox)) }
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
        if items[id] == nil, let data = try? Data(contentsOf: Store.file(id)), let k = try? PropertyListDecoder().decode(Kept.self, from: data) {
            items[id] = k.items
            marks[id] = (k.epoch, k.rev)
        }
        send(.open(id: id, epoch: marks[id]?.epoch, rev: marks[id]?.rev ?? 0))
    }

    /// Something didn't line up; get the whole chat again.
    private func resync(_ id: String) {
        guard resyncing.insert(id).inserted else { return }
        send(.open(id: id, epoch: nil, rev: 0))
    }

    private func keep(_ id: String) {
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
        switch m {
        case .sessions(let metas, let dirs, let mac):
            self.metas = metas
            self.dirs = dirs
            self.mac = mac
            for id in items.keys where !metas.contains(where: { $0.id == id }) { items[id] = nil }
            save()
        case .meta(let meta):
            upsert(meta)
            save()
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
        case .answered(let sdp):
            Talk.shared.answered(sdp)
        case .calling(let state):
            Talk.shared.changed(state)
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
