import CryptoKit
import Foundation
import ImageIO
import Security

enum Agent: String, Codable, CaseIterable, Identifiable {
    case claude, codex, antigravity, pi
    var id: String { rawValue }
    var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .pi: "Pi"
        }
    }
    /// The agents on a plan with limits to show. Pi pays its model provider per token.
    static let metered = allCases.filter { $0 != .pi }
}

struct Item: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case user, text, tool, error }
    var id = UUID().uuidString
    var kind: Kind
    var text: String
    var files: [File]? = nil
    /// The session's revision when this item last changed, so a device can ask for only what's newer.
    var rev: Int? = nil
}

/// An attachment, or an image or audio an agent showed. Going up to the Mac a file carries its bytes; in a chat an image
/// or audio carries only `ref`, the hash of its bytes, which a device fetches once and keeps.
struct File: Codable, Equatable, Hashable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var mime: String
    var data: Data?
    var ref: String? = nil
    /// Audio's length in bytes, so a device knows whether to fetch it ahead of a tap.
    var size: Int? = nil
    var image: Bool { mime.hasPrefix("image/") }
    var shown: Bool { image && (data != nil || ref != nil) }
    var audio: Bool { mime.hasPrefix("audio/") }
    var playable: Bool { audio && ref != nil }
}

/// A question an agent is waiting on: an MCP elicitation, Claude's AskUserQuestion, or a link to open.
struct Ask: Codable, Equatable {
    var id: String
    var message: String
    var url: String?
    var fields: [Field]
    /// Set when this is a tool approval: what the tool will run or touch.
    var permission: String?

    struct Field: Codable, Equatable, Identifiable {
        enum Kind: String, Codable { case one, many, text, flag, number }
        var key: String
        var title: String
        var about: String?
        var kind: Kind
        var options: [Option]
        var id: String { key }
    }

    struct Option: Codable, Equatable, Hashable {
        var value: String
        var title: String
        var about: String?
    }
}

/// One meter of an agent's plan: a weekly limit, a 5-hour window, credits.
struct Usage: Codable, Equatable, Identifiable {
    var id: String
    var agent: Agent
    var label: String
    var percent: Double?
    var resets: Date?
    var note: String?
}

struct Meta: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var agent: Agent
    var dir: String
    var updated = Date()
    var running = false
    var ask: Ask?
    var context: Double?
    /// When the current or last turn started, and when it ended.
    var started: Date?
    var ended: Date?
    /// Messages waiting for the current turn to finish.
    var queued: [String] = []
    /// When someone last looked at it, on any device.
    var read: Date?
    /// What the agent is doing right now, when the agent says.
    var activity: String?
    var subs: [Sub]?
    /// The reply the agent guesses you'll send next, shown as the composer's placeholder.
    var suggestion: String?
    var settings: [Setting]?
    /// How the last turn ended, in a few words, and whether it broke off with an error.
    var result: String?
    var failed: Bool?
    var subagents: [Sub] {
        get { subs ?? [] }
        set { subs = newValue.isEmpty ? nil : newValue }
    }
    /// Working: a turn is running, or subagents it started still are.
    var busy: Bool { running || subagents.contains { !$0.done } }
}

/// Something the agent lets you pick per session: the model, how hard it thinks, fast mode.
struct Setting: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// The ACP category: `model`, `thought_level` or `speed`.
    var kind: String
    var value: String
    var choices: [Choice]

    struct Choice: Codable, Equatable, Hashable {
        var value: String
        var name: String
        var about: String?
    }

    /// The picked choice in a few words; "Default" models say which model that is.
    var current: String {
        guard let c = choices.first(where: { $0.value == value }) else { return value }
        return c.value == "default" && kind == "model" ? c.about ?? c.name : c.name
    }
}

/// A slash command an agent offers, like `/compact` or a skill.
struct Command: Codable, Equatable, Hashable, Identifiable {
    var name: String
    var about: String?
    /// What goes after the name, like `[instructions]`.
    var hint: String?
    var id: String { name }
}

/// A helper agent a session started for part of its turn.
struct Sub: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var done = false
    /// What it was asked to do, in the parent's words.
    var about: String?
    /// What it's doing right now: its current tool call, or nil between them.
    var activity: String?
    /// It waits on you (a permission or a question).
    var waiting: Bool?
    /// How it ended when it didn't finish cleanly: "cancelled" or "failed".
    var end: String?
    var started: Date?
    var ended: Date?
}

/// A file or folder on the Mac's Desktop, as the phone's file browser lists it.
struct DeskItem: Codable, Equatable, Hashable, Identifiable {
    var name: String
    var folder: Bool
    var size: Int64?
    var modified: Date?
    var id: String { name }
}

/// One command in the terminal and what it printed.
struct Run: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var command: String
    var output = ""
    var done = false
    var code: Int32?
}

/// Everything the Mac and its phones say to each other. The Mac sends changes, not snapshots: one session's meta,
/// one item, or the characters appended to a streaming item. Devices keep their own copy and catch up by revision.
enum Message: Codable {
    case hello
    /// Opening a chat: what this device already has of it, so the Mac sends only what's newer.
    case open(id: String, epoch: String?, rev: Int)
    case read(id: String)
    case unqueue(id: String, index: Int)
    case create(id: String, agent: Agent, dir: String, text: String, files: [File])
    case send(id: String, text: String, files: [File])
    case answer(id: String, ask: String, accept: Bool, values: [String: [String]])
    case stop(id: String)
    case rename(id: String, title: String)
    /// Sends every queued message into the running turn now, instead of after it.
    case steer(id: String)
    case delete(id: String)
    case rekey
    /// Picks a setting for a session, or with no id for the agent's new sessions. Either way it becomes the agent's default.
    case config(id: String?, agent: Agent, setting: String, value: String)
    case defaults(agent: Agent, settings: [Setting])
    /// A terminal on the Mac: a line to run, or to type into the command that's running.
    case run(line: String)
    /// Stops the running command.
    case interrupt
    case clear
    /// The whole terminal: its commands and what they printed, and the folder it's in now.
    case terminal(runs: [Run], dir: String)
    case started(Run)
    /// Text a command printed since the last.
    case printed(id: String, text: String)
    /// A command finished: its exit code (nil when stopped), and the folder the shell is in after it.
    case ended(id: String, code: Int32?, dir: String)
    case device(token: String, sandbox: Bool)
    /// Where to push a phone's Live Activity: the token that starts one, and the running one's own (nil without one).
    case live(device: String, start: String?, update: String?, sandbox: Bool)
    case sessions(metas: [Meta], dirs: [String], mac: String)
    case meta(Meta)
    case removed(id: String)
    case dirs([String])
    /// A whole chat. The epoch changes whenever the Mac rebuilds it, which invalidates what a device kept.
    case session(id: String, items: [Item], epoch: String, rev: Int)
    /// The items that changed after a revision, in chat order.
    case patch(id: String, items: [Item], epoch: String, rev: Int)
    case item(id: String, item: Item)
    /// Text appended to an item: `at` is the UTF-8 length it had before, to catch a missed delta.
    case delta(id: String, item: String, at: Int, text: String, rev: Int)
    case usage(meters: [Usage])
    /// The slash commands an agent offers.
    case commands(agent: Agent, list: [Command])
    /// Asking for an image by its hash, and the image.
    case fetch(ref: String)
    case blob(ref: String, data: Data)
    /// The file browser, which sees only the Desktop (paths are relative to it): a folder's contents, nil when it
    /// can't be read; a file going down or up in pieces, and the end of either; or why it failed.
    case browse(path: String)
    case listing(path: String, entries: [DeskItem]?)
    case download(id: String, path: String)
    case upload(id: String, path: String, offset: Int, total: Int, data: Data)
    case piece(id: String, offset: Int, total: Int, data: Data)
    case failed(id: String, reason: String)
    /// A request the phone's browser makes of a site on the Mac's localhost, and the answer in pieces: the first
    /// has the status and headers; status -1 means it failed, with why in headers["reason"].
    case web(id: String, method: String, url: String, headers: [String: String], body: Data)
    case page(id: String, status: Int, headers: [String: String], data: Data, last: Bool)
}

extension Message {
    /// Carries bytes, so it travels in a frame of its own. So does `live`: a Mac that doesn't know it yet drops only that.
    var heavy: Bool {
        switch self {
        case .blob, .upload, .piece, .page, .session, .sessions, .live: true
        default: false
        }
    }
}

enum Relay {
    static let host = "bit-relay.sam-6c0.workers.dev"

    static func url(_ key: SymmetricKey, role: String) -> URL {
        let room = SHA256.hash(data: key.withUnsafeBytes { Data($0) } + Data("room".utf8)).map { String(format: "%02x", $0) }.joined()
        return URL(string: "wss://\(host)/\(room)?role=\(role)")!
    }

    /// One frame: a message, and any sent in the same moment after it (one frame per batch, not per change).
    struct Envelope: Codable {
        var at: Date; var nonce: String; var message: Message; var more: [Message]? = nil
        /// One envelope per message, each with its own nonce.
        var each: [Envelope] {
            [Envelope(at: at, nonce: nonce, message: message)] + (more ?? []).enumerated().map { Envelope(at: at, nonce: "\(nonce).\($0)", message: $1) }
        }
    }

    /// Frames are a binary property list, LZFSE-compressed when that's worth it, then sealed.
    /// The first byte says which: 0 plain, 1 compressed.
    static func seal(_ m: Message, _ key: SymmetricKey, more: [Message] = []) -> Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let raw = try? encoder.encode(Envelope(at: Date(), nonce: UUID().uuidString, message: m, more: more.isEmpty ? nil : more)) else { return nil }
        var frame = Data([0]) + raw
        if raw.count > 512, let small = try? (raw as NSData).compressed(using: .lzfse) as Data, small.count < raw.count { frame = Data([1]) + small }
        return try? ChaChaPoly.seal(frame, using: key).combined
    }

    static func open(_ data: Data, _ key: SymmetricKey) -> Envelope? {
        guard let box = try? ChaChaPoly.SealedBox(combined: data), let frame = try? ChaChaPoly.open(box, using: key), let flag = frame.first else { return nil }
        let body = frame.dropFirst()
        guard let raw = flag == 1 ? try? (Data(body) as NSData).decompressed(using: .lzfse) as Data : Data(body) else { return nil }
        return try? PropertyListDecoder().decode(Envelope.self, from: raw)
    }
}

/// Images by the hash of their bytes, kept on disk: the Mac's copy in Application Support, a device's in Caches.
enum Blobs {
    #if os(macOS)
    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Bit/blobs")
    #else
    static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "blobs")
    #endif

    static func ref(_ data: Data) -> String { SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined() }

    static func url(_ ref: String) -> URL { folder.appending(path: ref) }

    static func load(_ ref: String) -> Data? { try? Data(contentsOf: url(ref)) }

    @discardableResult
    static func save(_ data: Data, _ ref: String? = nil) -> String {
        let r = ref ?? Blobs.ref(data), u = url(r)
        if !FileManager.default.fileExists(atPath: u.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: u, options: .atomic)
        }
        return r
    }

    /// The same files with their image and audio bytes kept here and replaced by a ref.
    static func stash(_ files: [File]?) -> [File]? {
        files?.map { f in
            guard f.image || f.audio, let data = f.data else { return f }
            var out = f
            if f.audio { out.size = data.count }
            out.ref = save(data)
            out.data = nil
            return out
        }
    }
}

/// Re-encodes an image as a JPEG no larger than `side` pixels on its longest edge.
func shrink(_ data: Data, _ side: Int, quality: Double = 0.8) -> Data? {
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
}

/// The random key the Mac makes and the phone scans as a QR code, kept in the Keychain.
enum Key {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "bit", kSecAttrAccount as String: "key"]

    static func load() -> SymmetricKey? {
        var out: AnyObject?
        guard SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return SymmetricKey(data: data)
    }

    static func delete() { SecItemDelete(query as CFDictionary) }

    static func save(_ key: SymmetricKey) {
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query.merging([kSecValueData as String: key.withUnsafeBytes { Data($0) }, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]) { $1 } as CFDictionary, nil)
    }

    static func link(_ key: SymmetricKey) -> String {
        "bit://pair#" + key.withUnsafeBytes { Data($0) }.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func parse(_ s: String) -> SymmetricKey? {
        guard let url = URL(string: s), url.scheme == "bit", var b = url.fragment else { return nil }
        b = b.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b += String(repeating: "=", count: (4 - b.count % 4) % 4)
        guard let data = Data(base64Encoded: b), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }
}

/// One end of the relay: reconnects forever, sends sealed messages, hands opened ones back.
@MainActor
final class Socket {
    var onMessage: (Relay.Envelope) -> Void = { _ in }
    var onMac: (Bool) -> Void = { _ in }
    var onOpen: () -> Void = {}
    private let key: SymmetricKey
    private var pending: [Message] = []
    private let url: URL
    private var task: URLSessionWebSocketTask?
    private var generation = 0

    init(key: SymmetricKey, role: String) {
        self.key = key
        url = Relay.url(key, role: role)
    }

    init(key: SymmetricKey, url: URL) {
        self.key = key
        self.url = url
    }

    func connect() {
        generation += 1
        let g = generation
        task?.cancel(with: .goingAway, reason: nil)
        let t = URLSession.shared.webSocketTask(with: url)
        t.maximumMessageSize = 1 << 24
        task = t
        t.resume()
        receive(t, g)
        beat(t, g, first: true)
    }

    func close() {
        generation += 1
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    /// Messages sent in the same turn of the run loop go out as one frame; ones carrying bytes go alone.
    func send(_ m: Message) {
        if m.heavy { return ship([m]) }
        pending.append(m)
        guard pending.count == 1 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let batch = self.pending
            self.pending = []
            self.ship(batch)
        }
    }

    private func ship(_ batch: [Message]) {
        guard let first = batch.first, let data = Relay.seal(first, key, more: Array(batch.dropFirst())) else { return }
        task?.send(.data(data)) { _ in }
    }

    private func receive(_ t: URLSessionWebSocketTask, _ g: Int) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, g == self.generation else { return }
                switch result {
                case .success(.data(let data)):
                    for e in Relay.open(data, self.key)?.each ?? [] { self.onMessage(e) }
                case .success(.string(let s)):
                    self.onMac(s == "mac:1")
                case .failure:
                    return self.retry(g)
                default: break
                }
                self.receive(t, g)
            }
        }
    }

    private func beat(_ t: URLSessionWebSocketTask, _ g: Int, first: Bool) {
        t.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, g == self.generation else { return }
                if error != nil { return self.retry(g) }
                if first { self.onOpen() }
                try? await Task.sleep(for: .seconds(20))
                if g == self.generation { self.beat(t, g, first: false) }
            }
        }
    }

    private func retry(_ g: Int) {
        guard g == generation else { return }
        generation += 1
        onMac(false)
        let next = generation
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if next == self.generation { self.connect() }
        }
    }
}

/// What the app and its widget share through the App Group.
enum Shared {
    static let defaults = UserDefaults(suiteName: "group.com.mulholland.bit")

    static var usage: [Usage] {
        get { defaults?.data(forKey: "usage").flatMap { try? JSONDecoder().decode([Usage].self, from: $0) } ?? [] }
        set { defaults?.set(try? JSONEncoder().encode(newValue), forKey: "usage") }
    }
}
