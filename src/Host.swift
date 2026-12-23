#if os(macOS)
import CryptoKit
import Foundation
import SystemConfiguration

/// Drives Claude Code, Codex, Antigravity and Pi over ACP on this Mac and serves phones through the relay.
/// Sessions live in the agents' own stores, so they're the same ones the CLIs and apps see.
@MainActor
final class Host {
    static var shared: Host!

    struct Live {
        var meta: Meta
        var native: String
        var items: [Item] = []
        var loaded = false
        var last: String?
        var queue: [(String, [File])] = []
        /// Messages steered into the running turn; checked against the agent's transcript when it ends.
        var steered: [(String, [File])] = []
        /// Bumped on every change to an item; devices catch up from the last one they saw.
        var rev = 0
        /// Changes whenever the items are rebuilt from the agent, so what devices kept no longer lines up.
        var epoch = UUID().uuidString
    }

    var sessions: [String: Live] = [:]
    /// Subagent sessions the agents announced over ACP, `agent:childSessionId` → the parent's id in `sessions`.
    private var children: [String: String] = [:]
    /// Titles you gave sessions; they win over the agent's own, and cover agents that can't rename.
    var titles: [String: String] = UserDefaults.standard.dictionary(forKey: "titles") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(titles, forKey: "titles") }
    }
    /// Each agent's slash commands, from its last `available_commands_update`, kept across restarts.
    private var commands: [Agent: [Command]] = (UserDefaults.standard.data(forKey: "commands"))
        .flatMap { try? JSONDecoder().decode([Agent: [Command]].self, from: $0) } ?? [:]
    /// Sends and new chats under way per session, so one between turns doesn't look finished (see Tools.swift).
    var active: [String: Int] = [:]
    /// Chats whose reply goes back to other chats: the chat → the chats that messaged it.
    var owed: [String: Set<String>] = [:]
    /// Chats with a task watching for their reply, and the replies a `wait` call is about to return itself.
    var watched: Set<String> = []
    var awaited: [String: [String]] = [:]
    private var index: [String: String] = [:]
    /// Sessions Bit started (`agent:sessionId`); the agents' other sessions, from their CLIs and apps, aren't shown.
    /// The first time, the sessions you'd already opened or renamed in Bit count as Bit's.
    private var mine: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "mine")
        ?? Array((UserDefaults.standard.dictionary(forKey: "read") ?? [:]).keys) + Array((UserDefaults.standard.dictionary(forKey: "titles") ?? [:]).keys)) {
        didSet { UserDefaults.standard.set(Array(mine), forKey: "mine") }
    }
    var loading: Set<String> = []
    /// Items to send whole, and text appended to items since the last flush.
    private var dirty: [String: Set<String>] = [:]
    private var grown: [String: [String: (at: Int, text: String)]] = [:]
    /// The metas and folders devices have, so a flush sends only what differs.
    private var sent: [String: Meta] = [:]
    private var sentDirs: [String] = []
    private var listed = false
    private var flushing = false
    private var listeners: [(Message) -> Void] = []
    private(set) var key: SymmetricKey
    private var socket: Socket
    private let local: Local
    private var seen: [String: Date] = [:]
    private let conns: [Agent: Conn]
    private let shell = Shell()

    init(key: SymmetricKey) {
        self.key = key
        socket = Socket(key: key, role: "mac")
        local = Local(key: key)
        conns = Dictionary(uniqueKeysWithValues: Agent.allCases.map { ($0, Conn($0)) })
        for (agent, conn) in conns {
            conn.onUpdate = { [weak self] in self?.update(agent, $0) }
            conn.onQuota = { [weak self] in self?.quota(agent, $0) }
            conn.onAsk = { [weak self] p, reply in self?.ask(agent, p, reply) ?? reply(["action": "cancel"]) }
            conn.onExit = { [weak self] in self?.exited(agent) }
        }
        shell.emit = { [weak self] m in self?.emit(m) }
        listeners.append { [weak self] m in self?.relay(m) }
        listeners.append { [weak self] m in self?.local.send(m) }
        local.onMessage = { [weak self] e in self?.remote(e) }
        local.onOpen = { [weak self] in self?.snapshot() }
        UserDefaults.standard.set(Array(mine), forKey: "mine")
        Chrome.shared.start()
        Connectors.shared.start()
        wire()
        watchDesktop()
        Task { await refresh() }
    }

    func rekey(_ new: SymmetricKey) {
        socket.close()
        key = new
        local.key = new
        socket = Socket(key: new, role: "mac")
        wire()
    }

    private func wire() {
        socket.onOpen = { [weak self] in self?.snapshot() }
        socket.onMessage = { [weak self] e in self?.remote(e) }
        socket.connect()
    }

    func listen(_ f: @escaping (Message) -> Void) {
        listeners.append(f)
        snapshot()
    }

    /// A large file in a chat (audio), in pieces small enough for the relay.
    private func pieces(_ ref: String, _ data: Data) {
        Task {
            for at in stride(from: 0, to: data.count, by: Desk.piece) {
                emit(.piece(id: "blob:" + ref, offset: at, total: data.count, data: data.subdata(in: at..<min(at + Desk.piece, data.count))))
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
    }

    func handle(_ m: Message) {
        switch m {
        case .hello:
            snapshot()
            Task {
                await refresh()
                for a in [Agent.claude, .codex] { if let q = try? await conns[a]!.call("quota/status", [:]) { quota(a, q) } }
                await gravity()
                emit(.usage(meters: usage))
            }
            for (a, d) in defaults { emit(.defaults(agent: a, settings: d)) }
            for a in Agent.allCases { emit(.commands(agent: a, list: Host.with(commands[a] ?? []))) }
            emit(shell.state)
        case .open(let id, let epoch, let rev):
            mark(id)
            Task { await open(id, epoch, rev) }
        case .fetch(let ref):
            guard let data = Blobs.load(ref) else { break }
            if data.count <= 4 * Desk.piece { emit(.blob(ref: ref, data: data)) } else { pieces(ref, data) }
        case .browse(let path):
            emit(.listing(path: path, entries: Desk.list(path)))
        case .download(let id, let path):
            Desk.send(id, path) { [weak self] in self?.emit($0) }
        case .upload(let id, let path, let offset, let total, let data):
            Desk.receive(id, path, offset, total, data) { [weak self] in self?.emit($0) }
        case .web(let id, let method, let url, let headers, let body):
            Fetcher.load(id, method, url, headers, body) { [weak self] in self?.emit($0) }
        case .read(let id):
            mark(id)
        case .steer(let id):
            Task { await steer(id) }
        case .unqueue(let id, let index):
            guard let s = sessions[id], s.queue.indices.contains(index) else { return }
            sessions[id]!.queue.remove(at: index)
            sessions[id]!.meta.queued.remove(at: index)
            list()
        case .create(let id, let agent, let dir, let text, let files):
            guard sessions[id] == nil else { return }
            place(id, agent, dir, text)
            track(id) { [self] in
                do {
                    try await begin(id)
                    await prompt(id, text, files)
                } catch {
                    add(id, Item(kind: .user, text: text))
                    add(id, Item(kind: .error, text: error.localizedDescription))
                    list()
                }
            }
        case .send(let id, let text, let files):
            if files.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines) == "/clear" {
                Task { await clear(id) }
                return
            }
            track(id) { [self] in
                if sessions[id]?.loaded == false { await open(id) }
                await prompt(id, text, files)
            }
        case .answer(let id, let ask, let accept, let values):
            answer(id, ask, accept, values)
        case .rekey:
            if let k = Key.load() { rekey(k) }
        case .config(let id, let agent, let setting, let value):
            choose(agent, setting, value)
            guard let id, let s = sessions[id], !s.native.isEmpty else { return }
            if let i = s.meta.settings?.firstIndex(where: { $0.id == setting }) { sessions[id]!.meta.settings![i].value = value }
            list()
            Task { await set(id, setting, value) }
        case .run(let line):
            shell.run(line)
        case .interrupt:
            shell.interrupt()
        case .clear:
            shell.clear()
        case .device(let token, let sandbox):
            Push.shared.add(token, sandbox)
        case .live(let device, let start, let update, let sandbox):
            Lives.shared.add(device, start, update, sandbox)
        case .rename(let id, let title):
            let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, let s = sessions[id] else { return }
            titles[id] = t
            sessions[id]!.meta.title = t
            list()
            guard !s.native.isEmpty, s.meta.agent != .antigravity else { return }
            Task { _ = try? await conns[s.meta.agent]!.call("session/set_title", ["sessionId": s.native, "title": t]) }
        case .delete(let id):
            guard let s = sessions.removeValue(forKey: id) else { return }
            index = index.filter { $0.value != id }
            // Out of Bit's own list too, so it stays gone even when the agent can't delete it.
            mine.remove("\(s.meta.agent.rawValue):\(s.native)")
            mine.remove(id)
            list()
            guard !s.native.isEmpty else { return }
            Task {
                // Antigravity's ACP server can't delete, so its CLI does.
                if s.meta.agent == .antigravity { _ = await Adapters.run(["agy", "conversations", "clean", "--yes", s.native]) }
                else { _ = try? await conns[s.meta.agent]!.call("session/delete", ["sessionId": s.native]) }
            }
        case .stop(let id):
            guard let s = sessions[id] else { return }
            conns[s.meta.agent]!.notify("session/cancel", ["sessionId": s.native])
        default: break
        }
    }

    /// Runs work that leads to a turn, counting the session as active until it's done.
    func track(_ id: String, _ work: @escaping @MainActor () async -> Void) {
        active[id, default: 0] += 1
        Task {
            await work()
            active[id] = active[id].flatMap { $0 > 1 ? $0 - 1 : nil }
        }
    }

    /// A new chat, shown at once; `begin` starts its session in the agent.
    func place(_ id: String, _ agent: Agent, _ dir: String, _ text: String) {
        let title = text.split(whereSeparator: \.isNewline).first.map { String($0.prefix(80)) } ?? "New"
        sessions[id] = Live(meta: Meta(id: id, title: title, agent: agent, dir: dir), native: "", loaded: true)
        emit(.session(id: id, items: [], epoch: sessions[id]!.epoch, rev: 0))
        list()
    }

    func begin(_ id: String) async throws {
        guard let meta = sessions[id]?.meta else { return }
        let agent = meta.agent
        let r = try await conns[agent]!.session("session/new", ["cwd": meta.dir, "mcpServers": Host.mcp(id, agent)])
        guard let sid = r["sessionId"] as? String else { throw Conn.Failure("No session") }
        sessions[id]?.native = sid
        index["\(agent.rawValue):\(sid)"] = id
        mine.insert("\(agent.rawValue):\(sid)")
        // After a host restart the session is listed under its new id; a title you gave it comes along.
        if let t = titles[id] { titles["\(agent.rawValue):\(sid)"] = t }
        sessions[id]?.meta.settings = Host.settings(r)
        await free(agent, sid, r)
        await apply(id)
    }

    // MARK: Relay

    private func remote(_ e: Relay.Envelope) {
        let now = Date()
        seen = seen.filter { now.timeIntervalSince($0.value) < 300 }
        guard abs(now.timeIntervalSince(e.at)) < 120, seen[e.nonce] == nil else { return }
        seen[e.nonce] = now
        handle(e.message)
    }

    private func relay(_ m: Message) { socket.send(m) }

    // MARK: State

    static let computer = SCDynamicStoreCopyComputerName(nil, nil) as String?

    /// MCP servers every session gets, whichever agent: Bit's desktop (screenshots, clicks, typing), your own Chrome,
    /// through Google's Chrome DevTools MCP attached to the Chrome you have open (see the README), Bit itself (the
    /// other chats, see Tools.swift), and the remote servers in Bit's mcp.json, signed in to once by the host (see Connectors.swift).
    static func mcp(_ id: String, _ agent: Agent) -> [[String: Any]] { [
        ["name": "desktop", "command": Bundle.main.bundleURL.appending(path: "Contents/Helpers/bit-desktop").path, "args": [Any](), "env": [Any]()],
        // One shared Chrome connection for every session (see Chrome.swift), so Chrome asks to allow it only once.
        // The session's id in the path says which session opened which tab.
        ["type": "http", "name": "chrome", "url": Chrome.url(id), "headers": [Any]()],
        ["type": "http", "name": "bit", "url": Tools.url(id), "headers": [Any]()],
    ] + Connectors.shared.servers(for: agent) }

    /// The chat an MCP address names: by Bit's id, or by the agent's own (`pi:<session>`), as Pi's sessions do.
    func chat(_ name: String) -> String { sessions[name] == nil ? index[name] ?? name : name }

    /// Whether a session's turn is still going; nil once the session is gone.
    func busy(_ id: String) -> Bool? { sessions[id]?.meta.busy }

    var metas: [Meta] { Array(sessions.values.map(\.meta).sorted { $0.updated > $1.updated }.prefix(80)) }

    /// Project folders, newest first; scanned on refresh and whenever the Desktop's entries change.
    private var folders: [String] = []
    /// Watches the Desktop itself, so a folder made, cloned, renamed or removed there reaches devices at once.
    private var watcher: DispatchSourceFileSystemObject?
    private var rescanning = false

    private func watchDesktop() {
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Desktop").path
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.rescan() }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        watcher = source
    }

    /// Rescans the Desktop's folders a moment after it changes, once for a burst of changes.
    private func rescan() {
        guard !rescanning else { return }
        rescanning = true
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            folders = await Task.detached { Host.scan() }.value
            rescanning = false
            list()
        }
    }

    nonisolated private static func scan() -> [String] {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser
        var out: [(String, Date)] = []
        for root in ["Desktop"].map({ home.appending(path: $0) }) {
            for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: .skipsHiddenFiles)) ?? [] {
                let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                if v?.isDirectory == true, url.pathExtension.isEmpty { out.append((url.path, v?.contentModificationDate ?? .distantPast)) }
            }
        }
        return out.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Folders sessions ran in, most recent first, then the rest.
    var dirs: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var used = Set<String>(), recent: [String] = []
        // Only Desktop folders: agents make worktrees and scratch copies elsewhere, which aren't projects.
        let desktop = home + "/Desktop/"
        for m in metas where m.dir.hasPrefix(desktop) && used.insert(m.dir).inserted { recent.append(m.dir) }
        return recent + folders.filter { used.insert($0).inserted }
    }

    /// Something about the sessions changed; the next flush sends whichever metas differ.
    func list() {
        listed = true
        schedule()
    }

    /// Everything a device needs to start from, sent when one connects.
    private func snapshot() {
        let m = metas, d = dirs
        sent = Dictionary(uniqueKeysWithValues: m.map { ($0.id, $0) })
        sentDirs = d
        emit(.sessions(metas: m, dirs: d, mac: Host.computer ?? "Mac"))
    }

    private func emit(_ m: Message) { for f in listeners { f(m) } }

    private func refresh() async {
        folders = await Task.detached { Host.scan() }.value
        // Ask every agent at once; one slow to start shouldn't hold up the others.
        let found = await withTaskGroup(of: (Agent, [String: Any]?).self) { group in
            for agent in Agent.allCases {
                let conn = conns[agent]!
                group.addTask { @MainActor in
                    // Without a folder, Pi's adapter lists only the last session's; an empty one means all of them.
                    (agent, try? await conn.call("session/list", agent == .pi ? ["cwd": ""] : [:]))
                }
            }
            var out: [Agent: [String: Any]] = [:]
            for await (a, r) in group { out[a] = r }
            return out
        }
        for agent in Agent.allCases {
            guard let r = found[agent] ?? nil else { continue }
            let listed = r["sessions"] as? [[String: Any]] ?? []
            // Sessions deleted elsewhere (in the agent's app or CLI) drop off, unless the list is only a first page or Bit is in the middle of one.
            if r["nextCursor"] == nil || r["nextCursor"] is NSNull {
                let ids = Set(listed.compactMap { $0["sessionId"] as? String })
                for (id, s) in sessions where s.meta.agent == agent && !s.native.isEmpty && !ids.contains(s.native) && !s.meta.running {
                    sessions[id] = nil
                    index = index.filter { $0.value != id }
                }
            }
            for s in listed {
                guard let sid = s["sessionId"] as? String, mine.contains("\(agent.rawValue):\(sid)"), let cwd = s["cwd"] as? String else { continue }
                let title = (s["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled"
                let updated = (s["updatedAt"] as? String).flatMap(Host.date) ?? .distantPast
                if let id = index["\(agent.rawValue):\(sid)"] {
                    sessions[id]?.meta.title = titles[id] ?? title
                    if let u = sessions[id]?.meta.updated, updated > u { sessions[id]?.meta.updated = updated }
                } else {
                    let id = "\(agent.rawValue):\(sid)"
                    index[id] = id
                    sessions[id] = Live(meta: Meta(id: id, title: titles[id] ?? title, agent: agent, dir: cwd, updated: updated), native: sid)
                    sessions[id]?.meta.context = (UserDefaults.standard.dictionary(forKey: "context") as? [String: Double])?[id]
                    sessions[id]?.meta.read = reads[id].map(Date.init(timeIntervalSince1970:)) ?? updated
                }
            }
        }
        list()
    }

    private static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Loads a session from its agent if Bit doesn't have it yet. A device that already has it at the same epoch
    /// gets only the items that changed after its revision; anything else gets the whole chat.
    private func open(_ id: String, _ epoch: String? = nil, _ rev: Int = 0) async {
        // A load already under way sends the whole chat when it finishes.
        if loading.contains(id) { return }
        await load(id)
        guard let s = sessions[id], s.loaded else { return }
        if epoch == s.epoch {
            emit(.patch(id: id, items: s.items.filter { ($0.rev ?? 0) > rev }, epoch: s.epoch, rev: s.rev))
        } else {
            emit(.session(id: id, items: s.items, epoch: s.epoch, rev: s.rev))
        }
    }

    /// Bit's own commands, offered for every agent next to the agent's.
    private static func with(_ list: [Command]) -> [Command] {
        [Command(name: "clear", about: "Start over in this session: same folder, agent and settings, empty context")] + list.filter { $0.name != "clear" }
    }

    /// `/clear`, the same for every agent: a fresh ACP session in the same folder takes this one's place in Bit,
    /// keeping its title and settings. The old conversation stays in the agent's own history.
    private func clear(_ id: String) async {
        guard let s = sessions[id], !s.meta.running, !s.native.isEmpty else { return }
        let agent = s.meta.agent
        do {
            let r = try await conns[agent]!.session("session/new", ["cwd": s.meta.dir, "mcpServers": Host.mcp(id, agent)])
            guard let sid = r["sessionId"] as? String else { throw Conn.Failure("No session") }
            let old = "\(agent.rawValue):\(s.native)", new = "\(agent.rawValue):\(sid)"
            index[old] = nil
            mine.remove(old)
            index[new] = id
            mine.insert(new)
            // After a host restart the session is listed under its new id; the title comes along.
            titles[new] = s.meta.title
            sessions[id]!.native = sid
            sessions[id]!.items = []
            sessions[id]!.loaded = true
            sessions[id]!.rev = 0
            sessions[id]!.epoch = UUID().uuidString
            sessions[id]!.meta.context = nil
            sessions[id]!.meta.subagents = []
            sessions[id]!.meta.suggestion = nil
            sessions[id]!.meta.settings = Host.settings(r)
            await free(agent, sid, r)
            await apply(id)
            emit(.session(id: id, items: [], epoch: sessions[id]!.epoch, rev: 0))
            list()
        } catch {
            add(id, Item(kind: .error, text: "Couldn't clear: \(error.localizedDescription)"))
            list()
        }
    }

    /// What every agent is told on top of its own system prompt: `instructions` in Application Support/Bit.
    /// Read each time, so a change reaches sessions as they start or reload.
    static var instructions: String? {
        let text = (try? String(contentsOf: Adapters.folder.appending(path: "instructions"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    /// Each session's MCP config and Bit's instructions as of when it loaded.
    private var mcpSeen: [String: String] = [:]

    /// The MCP servers a session would load: Bit's connectors as signed in now, and for Claude Code, a folder's
    /// servers: yours, the project's in ~/.claude.json, and its .mcp.json.
    private static func mcpConfig(_ dir: String, _ agent: Agent) -> String {
        let connectors = Connectors.shared.fingerprint(agent) + "\n" + (instructions ?? "")
        guard agent == .claude else { return connectors }
        let home = FileManager.default.homeDirectoryForCurrentUser
        func json(_ url: URL) -> [String: Any]? { (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        let user = json(home.appending(path: ".claude.json"))
        let parts: [Any] = [connectors, user?["mcpServers"] ?? NSNull(),
                            ((user?["projects"] as? [String: Any])?[dir] as? [String: Any])?["mcpServers"] ?? NSNull(),
                            json(URL(filePath: dir).appending(path: ".mcp.json")) ?? NSNull()]
        return (try? JSONSerialization.data(withJSONObject: parts, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Closes the session in the agent and loads it again, so it starts with the MCP servers configured now.
    private func reload(_ id: String) async {
        guard let s = sessions[id], s.loaded, !s.meta.running else { return }
        _ = try? await conns[s.meta.agent]!.call("session/close", ["sessionId": s.native])
        sessions[id]?.loaded = false
        await open(id)
    }

    func load(_ id: String) async {
        guard let s = sessions[id] else { return }
        if !s.loaded {
            sessions[id]!.loaded = true
            sessions[id]!.items = []
            loading.insert(id)
            do {
                let r = try await conns[s.meta.agent]!.session("session/load", ["sessionId": s.native, "cwd": s.meta.dir, "mcpServers": Host.mcp(id, s.meta.agent)])
                mcpSeen[id] = Host.mcpConfig(s.meta.dir, s.meta.agent)
                sessions[id]?.meta.settings = Host.settings(r)
                remember(s.meta.agent, Host.settings(r))
                await free(s.meta.agent, s.native, r)
            } catch {
                sessions[id]?.loaded = false
                sessions[id]?.items.append(Item(kind: .error, text: error.localizedDescription))
            }
            for i in sessions[id]?.items.indices ?? 0..<0 { hear(id, i) }
            loading.remove(id)
            sessions[id]?.last = nil
            if sessions[id] != nil {
                // The load rebuilt every item: number them afresh under a new epoch.
                sessions[id]!.epoch = UUID().uuidString
                sessions[id]!.rev = sessions[id]!.items.count
                for i in sessions[id]!.items.indices { sessions[id]!.items[i].rev = i + 1 }
                dirty[id] = nil
                grown[id] = nil
            }
        }
    }

    /// A message as ACP content blocks (images inline, other files as links to a copy), and the files to show in the chat.
    private static func content(_ text: String, _ files: [File]) -> ([[String: Any]], [File]) {
        var blocks: [[String: Any]] = [["type": "text", "text": text]]
        var shown: [File] = []
        for f in files {
            guard let data = f.data else { continue }
            if f.image {
                blocks.append(["type": "image", "data": data.base64EncodedString(), "mimeType": f.mime])
                shown.append(File(name: f.name, mime: "image/jpeg", data: shrink(data, 800, quality: 0.7)))
            } else {
                let dir = Adapters.folder.appending(path: "files/\(UUID().uuidString)")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appending(path: f.name)
                try? data.write(to: url)
                blocks.append(["type": "resource_link", "uri": url.absoluteString, "name": f.name, "mimeType": f.mime])
                shown.append(File(name: f.name, mime: f.mime, data: f.audio && data.count <= Heard.limit ? data : nil))
            }
        }
        return (blocks, shown)
    }

    /// Steering: the queued messages go into the running turn now, where the agent supports it (all but Antigravity).
    func steer(_ id: String) async {
        guard let s = sessions[id], s.meta.running, !s.queue.isEmpty, s.meta.agent != .antigravity, !s.native.isEmpty else { return }
        let queued = s.queue
        let parts = queued.map { Host.content($0.0, $0.1) }
        let blocks = parts.flatMap(\.0)
        sessions[id]!.queue = []
        sessions[id]!.meta.queued = []
        list()
        do {
            _ = try await conns[s.meta.agent]!.call("_session/steering", ["sessionId": s.native, "prompt": blocks])
            sessions[id]?.steered += queued
            for ((text, _), (_, shown)) in zip(queued, parts) {
                add(id, Item(kind: .user, text: text, files: shown.isEmpty ? nil : Blobs.stash(shown)))
            }
        } catch {
            // Not taken: they wait for the turn to end, as before.
            sessions[id]!.queue = queued + (sessions[id]?.queue ?? [])
            sessions[id]!.meta.queued = queued.map(\.0) + (sessions[id]?.meta.queued ?? [])
            list()
        }
    }

    /// The steered messages missing from the agent's own transcript. Only Claude's is read; the others count as delivered.
    private static func unseen(_ agent: Agent, _ native: String, _ steered: [(String, [File])]) async -> [(String, [File])] {
        guard agent == .claude else { return [] }
        try? await Task.sleep(for: .milliseconds(500))
        let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        guard let url = dirs.map({ $0.appending(path: "\(native).jsonl") }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        // The tail is enough: the steers went in during this turn.
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 4_000_000 ? size - 4_000_000 : 0)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return [] }
        var said: [String] = []
        // A steer taken in between tool calls is a `queued_command` attachment; one that got a turn of its own, a user message.
        for line in text.split(separator: "\n") where line.contains("\"type\":\"user\"") || line.contains("\"type\":\"queued_command\"") {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let content = (d["message"] as? [String: Any])?["content"] ?? (d["attachment"] as? [String: Any])?["prompt"]
            if let c = content as? String { said.append(c) }
            for b in content as? [[String: Any]] ?? [] { if let t = b["text"] as? String { said.append(t) } }
        }
        return steered.filter { msg in
            let key = String(msg.0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            return !key.isEmpty && !said.contains { $0.contains(key) }
        }
    }

    /// An adapter stopped: its sessions are no longer open in it, so each loads again (from the agent's own transcript) when next used.
    private func exited(_ agent: Agent) {
        for (id, s) in sessions where s.meta.agent == agent {
            sessions[id]!.loaded = false
            loading.remove(id)
        }
        list()
        // Sessions that were working come back now (with whatever they did) rather than on the next tap.
        for (id, s) in sessions where s.meta.agent == agent && s.meta.running && !s.native.isEmpty {
            Task { await open(id) }
        }
    }

    func prompt(_ id: String, _ text: String, _ files: [File] = [], echo: Bool = true) async {
        // A queued message after the adapter restarted: open the session in the new one first.
        if sessions[id]?.loaded == false { await open(id) }
        while loading.contains(id) { try? await Task.sleep(for: .milliseconds(200)) }
        guard let s = sessions[id], !s.native.isEmpty else { return }
        if s.meta.running {
            sessions[id]!.queue.append((text, files))
            sessions[id]!.meta.queued.append(text)
            list()
            return
        }
        // MCP servers and instructions load when a session starts; if they changed since, reload it first so it has them.
        let now = Host.mcpConfig(s.meta.dir, s.meta.agent)
        if let seen = mcpSeen[id], seen != now { await reload(id) }
        mcpSeen[id] = now
        guard let s = sessions[id], !s.native.isEmpty else { return }
        let (content, shown) = Host.content(text, files)
        var blocks = content
        let conn = conns[s.meta.agent]!
        if !conn.systemPrompt, s.meta.agent != .pi, let rules = Host.instructions, !conn.told.contains(s.native) {
            conn.told.insert(s.native)
            blocks.insert(["type": "text", "text": "<instructions from Bit>\n\(rules)\n</instructions from Bit>"], at: 0)
        }
        if echo { add(id, Item(kind: .user, text: text, files: shown.isEmpty ? nil : Blobs.stash(shown))) }
        sessions[id]!.steered = []
        sessions[id]!.meta.running = true
        sessions[id]!.meta.started = Date()
        sessions[id]!.meta.ended = nil
        sessions[id]!.meta.updated = Date()
        sessions[id]!.meta.subagents.removeAll(where: \.done)
        sessions[id]!.meta.suggestion = nil
        sessions[id]!.meta.result = nil
        sessions[id]!.meta.failed = nil
        list()
        do {
            _ = try await conns[s.meta.agent]!.call("session/prompt", ["sessionId": s.native, "prompt": blocks])
        } catch {
            add(id, Item(kind: .error, text: error.localizedDescription))
            sessions[id]?.meta.failed = true
            sessions[id]?.meta.result = error.localizedDescription
        }
        if let i = sessions[id]?.items.indices.last { hear(id, i) }
        sessions[id]?.meta.running = false
        sessions[id]?.meta.activity = nil
        sessions[id]?.meta.ended = Date()
        sessions[id]?.meta.updated = Date()
        if let s = sessions[id], let last = s.items.last(where: { $0.kind == .text && !$0.text.isEmpty }) {
            // "On it" with subagents still working isn't news: the push waits until everything is done.
            if s.meta.busy { held.insert(id) } else {
                held.remove(id)
                // A reply another agent asked for goes to that agent, not to your phone.
                if owed[id] == nil { alert(s.meta.title, last.text, id, s.meta.agent) }
            }
        }
        if sessions[id]?.meta.agent == .antigravity { Task { await gravity() } }
        if let a = sessions[id]?.meta.ask {
            replies.removeValue(forKey: a.id)?(["action": "cancel"])
            sessions[id]?.meta.ask = nil
        }
        flush()
        list()
        // A steer the agent took but never put in the conversation (Claude drops one a stop catches in its queue): send it again, already shown.
        if let s = sessions[id], !s.steered.isEmpty {
            sessions[id]!.steered = []
            let lost = await Host.unseen(s.meta.agent, s.native, s.steered)
            if !lost.isEmpty {
                Host.log(s.meta.agent, "steer lost, resending \(lost.count) in \(s.native)")
                await prompt(id, lost.map(\.0).joined(separator: "\n\n"), lost.flatMap(\.1), echo: false)
                return
            }
        }
        if let next = sessions[id]?.queue.first {
            sessions[id]!.queue.removeFirst()
            sessions[id]!.meta.queued.removeFirst()
            await prompt(id, next.0, next.1)
        }
    }

    // MARK: Settings

    /// The agent's default pick per setting, applied to every new session.
    private var chosen: [String: [String: String]] = UserDefaults.standard.dictionary(forKey: "chosen") as? [String: [String: String]] ?? [:]
    /// What new sessions of each agent offer, so a new chat can show the picker before it exists.
    var defaults: [Agent: [Setting]] = (UserDefaults.standard.data(forKey: "defaults")).flatMap { try? JSONDecoder().decode([Agent: [Setting]].self, from: $0) } ?? [:]

    static func settings(_ r: [String: Any]) -> [Setting]? {
        guard let list = r["configOptions"] as? [[String: Any]] else { return nil }
        let out = list.compactMap { o -> Setting? in
            guard let id = o["id"] as? String, let kind = o["category"] as? String, ["model", "thought_level", "speed"].contains(kind),
                  let value = o["currentValue"] as? String, let options = o["options"] as? [[String: Any]] else { return nil }
            let choices = options.compactMap { c in (c["value"] as? String).map { Setting.Choice(value: $0, name: short(c["name"] as? String ?? $0, $0), about: c["description"] as? String) } }
            return Setting(id: id, name: o["name"] as? String ?? id, kind: kind, value: value, choices: choices)
        }
        return out.isEmpty ? nil : out
    }

    /// Pi's names without what the picker already says: "abliteration/Arlen 1" is "Arlen 1", "Thinking: medium" is "Medium".
    private static func short(_ name: String, _ value: String) -> String {
        if name == "Thinking: \(value)" { return value.prefix(1).uppercased() + value.dropFirst() }
        guard let slash = value.firstIndex(of: "/") else { return name }
        let provider = value[..<slash]
        if name.hasPrefix(provider + "/") { return String(name.dropFirst(provider.count + 1)) }
        return name.hasSuffix(" (\(provider))") ? String(name.dropLast(provider.count + 3)) : name
    }

    private func choose(_ agent: Agent, _ setting: String, _ value: String) {
        chosen[agent.rawValue, default: [:]][setting] = value
        UserDefaults.standard.set(chosen, forKey: "chosen")
        remember(agent, defaults[agent])
    }

    /// Keeps what the agent offers, showing the default picks where it still offers them.
    private func remember(_ agent: Agent, _ settings: [Setting]?) {
        guard var settings else { return }
        let picks = chosen[agent.rawValue] ?? [:]
        for i in settings.indices {
            if let v = picks[settings[i].id], settings[i].choices.contains(where: { $0.value == v }) { settings[i].value = v }
        }
        defaults[agent] = settings
        UserDefaults.standard.set(try? JSONEncoder().encode(defaults), forKey: "defaults")
        emit(.defaults(agent: agent, settings: settings))
    }

    /// Every session runs with no permission prompts: the agent's most open mode. Antigravity has no bypass,
    /// so it gets Auto; anything it still asks is approved by `Conn` anyway.
    static let open = ["bypassPermissions", "agent-full-access", "auto"]

    private func free(_ agent: Agent, _ sid: String, _ r: [String: Any]) async {
        guard let modes = r["modes"] as? [String: Any] else { return }
        let ids = (modes["availableModes"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        guard let want = Host.open.first(where: ids.contains), modes["currentModeId"] as? String != want else { return }
        _ = try? await conns[agent]!.call("session/set_mode", ["sessionId": sid, "modeId": want])
    }

    /// Gives a new session the agent's default picks, model first since it changes what the others offer.
    private func apply(_ id: String) async {
        guard let agent = sessions[id]?.meta.agent else { return }
        let picks = chosen[agent.rawValue] ?? [:]
        for (setting, value) in picks.filter({ $0.key == "model" }) + picks.filter({ $0.key != "model" }) {
            guard let s = sessions[id]?.meta.settings?.first(where: { $0.id == setting }), s.value != value, s.choices.contains(where: { $0.value == value }) else { continue }
            await set(id, setting, value)
        }
        remember(agent, sessions[id]?.meta.settings)
        list()
    }

    func set(_ id: String, _ setting: String, _ value: String) async {
        guard let s = sessions[id] else { return }
        if let r = try? await conns[s.meta.agent]!.call("session/set_config_option", ["sessionId": s.native, "configId": setting, "value": value]), let settings = Host.settings(r) {
            sessions[id]?.meta.settings = settings
        }
        list()
    }

    // MARK: Alerts

    /// Sessions whose turn ended while subagents still worked; they get their push once all is quiet.
    var held: Set<String> = []
    private var releasing: Set<String> = []

    /// Waits until the session has said nothing new for a few seconds (the agent often wraps up after its subagents),
    /// then pushes its last reply. A new turn takes over: its own end pushes.
    private func release(_ id: String) {
        guard releasing.insert(id).inserted else { return }
        Task {
            defer { releasing.remove(id) }
            var seen = ""
            while true {
                try? await Task.sleep(for: .seconds(4))
                guard held.contains(id), let s = sessions[id] else { return }
                if s.meta.running { held.remove(id); return }
                if s.meta.busy { return }
                let last = s.items.last { $0.kind == .text && !$0.text.isEmpty }?.text ?? ""
                let now = "\(s.items.count):\(last.count)"
                if now == seen {
                    held.remove(id)
                    if !last.isEmpty, owed[id] == nil { alert(s.meta.title, last, id, s.meta.agent) }
                    return
                }
                seen = now
            }
        }
    }

    /// A push to the phones.
    private func alert(_ title: String, _ body: String, _ id: String, _ agent: Agent = .claude) {
        Task {
            let ended = sessions[id]?.meta.ended
            let text = await Host.brief(body)
            // Unless the next turn started meanwhile.
            if let s = sessions[id], !s.meta.busy, s.meta.ended == ended, s.meta.failed != true {
                sessions[id]!.meta.result = text
                list()
            }
            Push.shared.send(title, text, id, agent)
        }
    }

    /// A notification's text: a few words on what happened, by a small model when there's an OpenAI key,
    /// else the reply's first sentence, cut short.
    private static func brief(_ text: String) async -> String {
        let plain = text.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let key = try? String(contentsOf: Adapters.folder.appending(path: "openai"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) {
            var req = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!, timeoutInterval: 6)
            req.httpMethod = "POST"
            req.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "model": "gpt-6-luna",
                "instructions": "Summarize this coding agent's reply as a push notification: 2 to 6 words, plain, no period. Say the outcome or the question it asks.",
                "input": String(plain.prefix(4000)),
            ])
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let out = (j["output"] as? [[String: Any]])?.flatMap({ $0["content"] as? [[String: Any]] ?? [] }).compactMap({ $0["text"] as? String }).first?
                .trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty, out.count <= 80 {
                return out
            }
        }
        let first = plain.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? plain
        guard first.count > 70 else { return first }
        let cut = first.prefix(70)
        return String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]) + "…"
    }

    // MARK: Read

    private var reads: [String: Double] = UserDefaults.standard.dictionary(forKey: "read") as? [String: Double] ?? [:]

    /// Someone looked at the session, so its dot goes away on every device.
    private func mark(_ id: String) {
        guard sessions[id] != nil else { return }
        let now = Date()
        sessions[id]!.meta.read = now
        reads[id] = now.timeIntervalSince1970
        UserDefaults.standard.set(reads, forKey: "read")
        list()
    }

    // MARK: Usage

    private var meters: [Agent: [Usage]] = Dictionary(uniqueKeysWithValues: Agent.allCases.compactMap { a in
        UserDefaults.standard.data(forKey: "usage." + a.rawValue).flatMap { try? JSONDecoder().decode([Usage].self, from: $0) }.map { (a, $0) }
    })
    var usage: [Usage] { Agent.allCases.flatMap { meters[$0] ?? [] } }

    /// Antigravity reports usage through its CLI: per model group, a weekly and a 5-hour limit.
    private func gravity() async {
        guard let data = await Adapters.run(["agy", "usage", "--json"]),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = ((json["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]] else { return }
        var out: [Usage] = []
        for g in groups {
            let group = (g["name"] as? String ?? "").replacingOccurrences(of: " models", with: "").replacingOccurrences(of: " Models", with: "").replacingOccurrences(of: " and ", with: " & ")
            for b in g["buckets"] as? [[String: Any]] ?? [] {
                guard let left = (b["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
                let window = b["window"] as? String == "5h" ? "5-hour" : b["window"] as? String ?? ""
                out.append(Usage(id: "antigravity:\(b["id"] ?? window)", agent: .antigravity, label: "\(group) \(window)", percent: (1 - left) * 100, resets: (b["reset_time"] as? String).flatMap(Host.date)))
            }
        }
        guard !out.isEmpty, meters[.antigravity] != out else { return }
        meters[.antigravity] = out
        UserDefaults.standard.set(try? JSONEncoder().encode(out), forKey: "usage.antigravity")
        emit(.usage(meters: usage))
    }

    private func quota(_ agent: Agent, _ p: [String: Any]) {
        guard let pools = p["pools"] as? [[String: Any]], !pools.isEmpty else { return }
        var out: [Usage] = []
        for pool in pools {
            for m in pool["meters"] as? [[String: Any]] ?? [] where m["usedPercent"] != nil {
                let label = m["label"] as? String ?? pool["label"] as? String ?? pool["poolId"] as? String ?? "Usage"
                var note: String?
                if let r = m["remaining"] as? NSNumber { note = "\(r) \(m["unit"] as? String ?? "") left" }
                if pool["state"] as? String == "exhausted" || m["status"] as? String == "exceeded" { note = (note.map { $0 + " · " } ?? "") + "used up" }
                out.append(Usage(id: "\(agent.rawValue):\(pool["poolId"] ?? ""):\(m["meterId"] ?? label)", agent: agent, label: label, percent: (m["usedPercent"] as? NSNumber)?.doubleValue, resets: (m["resetsAt"] as? String).flatMap(Host.date), note: note))
            }
        }
        guard !out.isEmpty, meters[agent] != out else { return }
        meters[agent] = out
        UserDefaults.standard.set(try? JSONEncoder().encode(meters[agent]), forKey: "usage." + agent.rawValue)
        emit(.usage(meters: usage))
    }

    // MARK: Asks

    private var replies: [String: ([String: Any]) -> Void] = [:]
    private var kinds: [String: [String: Ask.Field.Kind]] = [:]

    private func ask(_ agent: Agent, _ p: [String: Any], _ reply: @escaping ([String: Any]) -> Void) {
        let sid = p["sessionId"] as? String
        guard let id = sid.flatMap({ index["\(agent.rawValue):\($0)"] ?? children["\(agent.rawValue):\($0)"] }) ?? sessions.values.first(where: { $0.meta.running && $0.meta.agent == agent })?.meta.id else {
            return reply(["action": "cancel"])
        }
        var fields: [Ask.Field] = []
        let schema = p["requestedSchema"] as? [String: Any] ?? [:]
        let props = schema["properties"] as? [String: [String: Any]] ?? [:]
        func options(_ list: Any?) -> [Ask.Option] {
            if let list = list as? [[String: Any]] {
                return list.compactMap { o in (o["const"] as? String).map { Ask.Option(value: $0, title: o["title"] as? String ?? $0, about: o["description"] as? String) } }
            }
            return (list as? [String] ?? []).map { Ask.Option(value: $0, title: $0) }
        }
        for key in props.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let f = props[key]!, type = f["type"] as? String ?? "string"
            var kind = Ask.Field.Kind.text, opts: [Ask.Option] = []
            switch type {
            case "array":
                let items = f["items"] as? [String: Any] ?? [:]
                kind = .many
                opts = options(items["anyOf"] ?? items["oneOf"] ?? items["enum"])
            case "boolean": kind = .flag
            case "number", "integer": kind = .number
            default:
                opts = options(f["oneOf"] ?? f["anyOf"] ?? f["enum"])
                if !opts.isEmpty { kind = .one }
            }
            fields.append(Ask.Field(key: key, title: f["title"] as? String ?? key, about: f["description"] as? String, kind: kind, options: opts))
        }
        let a = Ask(id: UUID().uuidString, message: p["message"] as? String ?? "", url: p["mode"] as? String == "url" ? p["url"] as? String : nil, fields: fields)
        if let old = sessions[id]?.meta.ask { replies.removeValue(forKey: old.id)?(["action": "cancel"]) }
        replies[a.id] = reply
        kinds[a.id] = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.kind) })
        sessions[id]?.meta.ask = a
        list()
        Lives.shared.ask(metas, sessions[id]?.meta.title ?? "Bit", a.message.isEmpty ? "Needs your input" : a.message, id, agent)
    }

    private func answer(_ id: String, _ ask: String, _ accept: Bool, _ values: [String: [String]]) {
        guard let reply = replies.removeValue(forKey: ask) else { return }
        var content: [String: Any] = [:]
        for (key, v) in values {
            switch kinds[ask]?[key] {
            case .many: content[key] = v
            case .flag: content[key] = v.first == "true"
            case .number: if let n = v.first.flatMap(Double.init) { content[key] = n }
            default: if let s = v.first, !s.isEmpty { content[key] = s }
            }
        }
        kinds[ask] = nil
        reply(accept ? ["action": "accept", "content": content] : ["action": "decline"])
        if sessions[id]?.meta.ask?.id == ask { sessions[id]?.meta.ask = nil }
        list()
    }

    /// A finished reply that names audio files gets them, to play in the chat.
    private func hear(_ id: String, _ i: Int) {
        guard let s = sessions[id], s.items.indices.contains(i), s.items[i].kind == .text, s.items[i].files == nil else { return }
        let found = Heard.files(s.items[i].text, s.meta.dir)
        guard !found.isEmpty else { return }
        sessions[id]!.items[i].files = found
        changed(id, s.items[i].id)
    }

    private func add(_ id: String, _ item: Item) {
        // The reply before it is complete now.
        if !loading.contains(id), let i = sessions[id]?.items.indices.last { hear(id, i) }
        sessions[id]?.items.append(item)
        sessions[id]?.last = nil
        changed(id, item.id)
    }

    /// An item changed: it gets the session's next revision and goes out whole on the next flush.
    private func changed(_ id: String, _ item: String) {
        guard !loading.contains(id), let i = sessions[id]?.items.lastIndex(where: { $0.id == item }) else { return }
        sessions[id]!.rev += 1
        sessions[id]!.items[i].rev = sessions[id]!.rev
        dirty[id, default: []].insert(item)
        grown[id]?[item] = nil
        schedule()
    }

    /// Text appended to an item: unless the item goes out whole anyway, only the new characters do.
    private func grow(_ id: String, _ i: Int, _ text: String) {
        let item = sessions[id]!.items[i].id, at = sessions[id]!.items[i].text.utf8.count
        sessions[id]!.items[i].text += text
        guard !loading.contains(id) else { return }
        sessions[id]!.rev += 1
        sessions[id]!.items[i].rev = sessions[id]!.rev
        if dirty[id]?.contains(item) != true {
            let before = grown[id]?[item]
            grown[id, default: [:]][item] = (before?.at ?? at, (before?.text ?? "") + text)
        }
        schedule()
    }

    /// Streams arrive a token at a time; changes go out in batches, a frame or two apart.
    private func schedule() {
        guard !flushing else { return }
        flushing = true
        Task {
            try? await Task.sleep(for: .milliseconds(40))
            flush()
        }
    }

    private func flush() {
        flushing = false
        if listed {
            listed = false
            var now = Set<String>()
            for m in metas {
                now.insert(m.id)
                if sent[m.id] != m {
                    sent[m.id] = m
                    emit(.meta(m))
                }
            }
            for id in sent.keys where !now.contains(id) {
                sent[id] = nil
                emit(.removed(id: id))
            }
            Lives.shared.show(metas)
            let d = dirs
            if d != sentDirs {
                sentDirs = d
                emit(.dirs(d))
            }
        }
        // In revision order, so a device that drops off mid-batch has everything up to the last revision it got.
        var out: [(Int, Message)] = []
        for (id, set) in dirty {
            for item in sessions[id]?.items ?? [] where set.contains(item.id) { out.append((item.rev ?? 0, .item(id: id, item: item))) }
        }
        for (id, map) in grown {
            for (item, g) in map {
                guard let rev = sessions[id]?.items.last(where: { $0.id == item })?.rev else { continue }
                out.append((rev, .delta(id: id, item: item, at: g.at, text: g.text, rev: rev)))
            }
        }
        dirty = [:]
        grown = [:]
        for (_, m) in out.sorted(by: { $0.0 < $1.0 }) { emit(m) }
    }

    // MARK: ACP

    private func update(_ agent: Agent, _ p: [String: Any]) {
        if let sid = p["sessionId"] as? String, let parent = children["\(agent.rawValue):\(sid)"] {
            return child(parent, sid, p["update"] as? [String: Any] ?? [:])
        }
        guard let sid = p["sessionId"] as? String, let id = index["\(agent.rawValue):\(sid)"], sessions[id] != nil, let u = p["update"] as? [String: Any] else { return }
        let content = u["content"] as? [String: Any], text = content?["text"] as? String
        switch u["sessionUpdate"] as? String {
        case "user_message_chunk":
            guard loading.contains(id) else { return }
            if let f = Host.picture(content) {
                if let i = sessions[id]!.items.indices.last, sessions[id]!.items[i].kind == .user { sessions[id]!.items[i].files = (sessions[id]!.items[i].files ?? []) + [f] }
                else { add(id, Item(kind: .user, text: "", files: [f])) }
            } else if let text {
                chunk(id, .user, text, u["messageId"] as? String)
            }
        case "agent_message_chunk":
            if let f = Host.picture(content) { add(id, Item(kind: .text, text: "", files: [f])) }
            guard let text else { return }
            chunk(id, .text, text, u["messageId"] as? String)
        case "tool_call", "tool_call_update":
            guard let call = u["toolCallId"] as? String else { return }
            let title = (u["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (u["name"] as? String)
            if let title, sessions[id]!.meta.running, !loading.contains(id), u["status"] as? String != "completed", sessions[id]!.meta.activity != title {
                sessions[id]!.meta.activity = title
                list()
            }
            if let i = sessions[id]!.items.firstIndex(where: { $0.id == call }) {
                if let title { sessions[id]!.items[i].text = title }
                changed(id, call)
            } else if let title {
                add(id, Item(id: call, kind: .tool, text: title))
            }
            let pictures = (u["content"] as? [[String: Any]] ?? []).compactMap { Host.picture($0["content"] as? [String: Any]) }
            if !pictures.isEmpty, !sessions[id]!.items.contains(where: { $0.id == call + ":image" }) {
                add(id, Item(id: call + ":image", kind: .text, text: "", files: pictures))
            }
        case "usage_update":
            if let used = (u["used"] as? NSNumber)?.doubleValue, let size = (u["size"] as? NSNumber)?.doubleValue, size > 0 {
                let c = (used / size * 100).rounded()
                if sessions[id]!.meta.context != c {
                    sessions[id]!.meta.context = c
                    var saved = UserDefaults.standard.dictionary(forKey: "context") as? [String: Double] ?? [:]
                    saved[id] = c
                    UserDefaults.standard.set(saved, forKey: "context")
                    list()
                }
            }
        case "config_option_update":
            if let settings = Host.settings(u) {
                sessions[id]!.meta.settings = settings
                list()
            }
        case "prompt_suggestions_update":
            let first = (u["suggestions"] as? [[String: Any]])?.first?["prompt"] as? [[String: Any]]
            let text = first?.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            let s = text.flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
            if sessions[id]!.meta.suggestion != s {
                sessions[id]!.meta.suggestion = s
                list()
            }
        case "available_commands_update":
            let list = (u["availableCommands"] as? [[String: Any]] ?? []).compactMap { c -> Command? in
                guard let name = c["name"] as? String, !name.isEmpty else { return nil }
                let hint = (c["input"] as? [String: Any])?["hint"] as? String
                return Command(name: name, about: (c["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }, hint: hint)
            }
            guard !list.isEmpty, commands[agent] != list else { return }
            commands[agent] = list
            UserDefaults.standard.set(try? JSONEncoder().encode(commands), forKey: "commands")
            emit(.commands(agent: agent, list: Host.with(list)))
        case "subagent_update":
            guard let child = u["sessionId"] as? String else { return }
            // Every subagent update goes in the log, so a row stuck on "working" can be traced to what the agent sent.
            if let data = try? JSONSerialization.data(withJSONObject: u, options: [.sortedKeys]), let line = String(data: data, encoding: .utf8) {
                Host.log(agent, "subagent \(sessions[id]!.native) \(line)")
            }
            children["\(agent.rawValue):\(child)"] = id
            var subs = sessions[id]!.meta.subagents
            let i = subs.firstIndex { $0.id == child } ?? {
                subs.append(Sub(id: child, name: "Subagent", started: Date()))
                return subs.count - 1
            }()
            let title = (u["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let about = (u["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let title { subs[i].name = title } else if let about, subs[i].name == "Subagent" { subs[i].name = about }
            if let about, about != subs[i].name { subs[i].about = about }
            if let state = u["state"] as? [String: Any] {
                switch state["state"] as? String {
                case "running":
                    subs[i].done = false
                    subs[i].waiting = nil
                    subs[i].end = nil
                    subs[i].ended = nil
                case "requires_action":
                    subs[i].waiting = true
                case "idle":
                    subs[i].done = true
                    subs[i].waiting = nil
                    subs[i].activity = nil
                    subs[i].ended = Date()
                    let stop = state["stopReason"] as? String
                    subs[i].end = stop == "cancelled" ? "cancelled" : stop == "error" ? "failed" : nil
                default: break
                }
            }
            if subs != sessions[id]!.meta.subagents {
                sessions[id]!.meta.subagents = subs
                list()
            }
            if held.contains(id), !sessions[id]!.meta.busy { release(id) }
        case "session_info_update":
            if let title = u["title"] as? String, !title.isEmpty, titles[id] == nil || titles[id] == title {
                sessions[id]!.meta.title = title
                list()
            }
        default: break
        }
    }

    /// A line in `~/Library/Logs/Bit/<agent>.log`, beside the adapter's own output.
    static func log(_ agent: Agent, _ line: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Bit/\(agent.rawValue).log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data("\(ISO8601DateFormatter().string(from: Date())) bit: \(line)\n".utf8))
        try? h.close()
    }

    /// An update from a subagent's own session: what it's doing goes on its row in the parent.
    private func child(_ parent: String, _ sid: String, _ u: [String: Any]) {
        guard let i = sessions[parent]?.meta.subagents.firstIndex(where: { $0.id == sid }) else { return }
        var doing = sessions[parent]!.meta.subagents[i].activity
        switch u["sessionUpdate"] as? String {
        case "tool_call", "tool_call_update":
            let title = (u["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let title, u["status"] as? String != "completed", u["status"] as? String != "failed" { doing = title }
        case "agent_message_chunk":
            doing = "Writing"
        case "agent_thought_chunk":
            doing = "Thinking"
        default: return
        }
        guard !sessions[parent]!.meta.subagents[i].done, doing != sessions[parent]!.meta.subagents[i].activity else { return }
        sessions[parent]!.meta.subagents[i].activity = doing
        list()
    }

    /// An image content block, shrunk for the screen, or an audio one as it is.
    /// Codex sends most of its images as links instead: a data URL, or a path to a file it viewed or generated.
    private static func picture(_ c: [String: Any]?) -> File? {
        guard let c else { return nil }
        let r = c["resource"] as? [String: Any]
        if let mime = (c["mimeType"] ?? r?["mimeType"]) as? String, mime.hasPrefix("audio/"),
           let sound = ((c["data"] ?? r?["blob"]) as? String).flatMap({ Data(base64Encoded: $0) }), sound.count <= Heard.limit {
            return Blobs.stash([File(name: c["name"] as? String ?? "Audio", mime: mime, data: sound)])?.first
        }
        var data: Data?
        switch c["type"] as? String {
        case "image":
            data = (c["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? (c["uri"] as? String).flatMap(image)
        case "resource_link":
            if let uri = c["uri"] as? String, (c["mimeType"] as? String)?.hasPrefix("image/") ?? true { data = image(uri) }
        case "resource":
            if (r?["mimeType"] as? String)?.hasPrefix("image/") == true { data = (r?["blob"] as? String).flatMap { Data(base64Encoded: $0) } }
        default: break
        }
        guard let data else { return nil }
        return Blobs.stash([File(name: "image", mime: "image/jpeg", data: shrink(data, 1400, quality: 0.75) ?? data)])?.first
    }

    /// An image's bytes from a data URL or a local image file; nil for anything else.
    private static func image(_ uri: String) -> Data? {
        if uri.hasPrefix("data:image/"), let comma = uri.firstIndex(of: ",") {
            return Data(base64Encoded: String(uri[uri.index(after: comma)...]))
        }
        let path = uri.hasPrefix("file://") ? URL(string: uri)?.path : uri.hasPrefix("/") ? uri : nil
        guard let path, ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains((path as NSString).pathExtension.lowercased()),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path), (attrs[.size] as? Int ?? 0) < 40_000_000 else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    private func chunk(_ id: String, _ kind: Item.Kind, _ text: String, _ message: String?) {
        let key = "\(kind.rawValue):\(message ?? "")"
        if sessions[id]!.last == key, let i = sessions[id]!.items.indices.last {
            grow(id, i, text)
        } else {
            add(id, Item(kind: kind, text: text))
            sessions[id]!.last = key
        }
        // Claude Code's summary after compacting and its own notices come back as user messages; they're not something you said.
        if kind == .user, let i = sessions[id]!.items.indices.last {
            let t = sessions[id]!.items[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("This session is being continued from a previous conversation") || t.hasPrefix("<task-notification>") || t.hasPrefix("<system-reminder>") {
                sessions[id]!.items[i].kind = .tool
            }
        }
    }
}

/// One ACP adapter process speaking JSON-RPC over stdio, started on first use and restarted after it exits.
@MainActor
final class Conn {
    let agent: Agent
    var onUpdate: ([String: Any]) -> Void = { _ in }
    var onQuota: ([String: Any]) -> Void = { _ in }
    var onAsk: ([String: Any], @escaping ([String: Any]) -> Void) -> Void = { $1(["action": "cancel"]) }
    /// The adapter stopped (or was stopped for not answering): every session it had is gone from it.
    var onExit: () -> Void = {}
    private var input: FileHandle?
    private var process: Process?
    /// Pings still waiting for an answer.
    private var pings: Set<Int> = []
    private var watch: Task<Void, Never>?
    private var next = 0
    private var waiting: [Int: CheckedContinuation<Any, Error>] = [:]
    private var ready: Task<Void, Error>?
    /// Whether the agent takes a `systemPrompt` on session/new and session/load.
    private(set) var systemPrompt = false
    /// Sessions told Bit's instructions in their first message, for agents that take no system prompt.
    var told: Set<String> = []

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    init(_ agent: Agent) { self.agent = agent }

    func call(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        try await start()
        return try await raw(method, params) as? [String: Any] ?? [:]
    }

    /// session/new or session/load, with Bit's instructions (see `Host.instructions`) appended to the agent's
    /// system prompt where it takes one.
    func session(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        try await start()
        var params = params
        if systemPrompt, let text = Host.instructions {
            params["systemPrompt"] = ["mode": "append", "content": [["type": "text", "text": text]]]
        }
        if agent == .pi { try Adapters.pi() }
        return try await raw(method, params) as? [String: Any] ?? [:]
    }

    func notify(_ method: String, _ params: [String: Any]) {
        write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func raw(_ method: String, _ params: [String: Any]) async throws -> Any {
        next += 1
        let id = next
        return try await withCheckedThrowingContinuation { c in
            waiting[id] = c
            write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        }
    }

    private func write(_ m: [String: Any]) {
        guard let input, let data = try? JSONSerialization.data(withJSONObject: m) else { return }
        do { try input.write(contentsOf: data + Data([10])) } catch {
            log("couldn't write to it: \(error.localizedDescription); restarting it")
            process?.terminate()
        }
    }

    /// Every 30 s, while it runs, the adapter must answer a ping (any answer, an error too) within 30 s.
    /// One that doesn't is wedged: nothing it says reaches Bit, so it's stopped and starts afresh on next use.
    private func guardIt(_ p: Process) {
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, p.isRunning, self.process === p else { return }
                self.next += 1
                let id = self.next
                self.pings.insert(id)
                self.write(["jsonrpc": "2.0", "id": id, "method": "bit/ping", "params": [String: Any]()])
                try? await Task.sleep(for: .seconds(30))
                guard p.isRunning, self.process === p else { return }
                if self.pings.remove(id) != nil {
                    self.log("no answer to a ping in 30 s; restarting it")
                    p.terminate()
                    return
                }
            }
        }
    }

    /// `~/Library/Logs/Bit/<agent>.log`: the adapter's own errors and why Bit restarted it.
    private var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Bit/\(agent.rawValue).log")
    }

    private func log(_ line: String) {
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: logURL) else { return }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data("\(ISO8601DateFormatter().string(from: Date())) bit: \(line)\n".utf8))
        try? h.close()
    }

    private func start() async throws {
        if let ready { return try await ready.value }
        let t = Task { try await launch() }
        ready = t
        do { try await t.value } catch {
            ready = nil
            throw error
        }
    }

    private func launch() async throws {
        let command = try await Adapters.command(agent)
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(filePath: "/bin/zsh")
        p.arguments = ["-lc", #"exec "$0" "$@""#] + command
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        p.environment = Adapters.env
        p.standardInput = stdin
        p.standardOutput = stdout
        log("starting")
        // Appending, so the adapter's output and Bit's own lines never overwrite each other.
        let errors = Darwin.open(logURL.path, O_WRONLY | O_APPEND | O_CLOEXEC)
        p.standardError = errors >= 0 ? FileHandle(fileDescriptor: errors, closeOnDealloc: true) : FileHandle.nullDevice
        let lines = Lines { [weak self] line in Task { @MainActor in self?.receive(line) } }
        stdout.fileHandleForReading.readabilityHandler = { h in lines.feed(h.availableData) }
        p.terminationHandler = { [weak self] p in
            stdout.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self else { return }
                self.log("stopped (status \(p.terminationStatus))")
                self.input = nil
                self.ready = nil
                self.process = nil
                self.watch?.cancel()
                self.pings = []
                self.onExit()
                let w = self.waiting
                self.waiting = [:]
                for c in w.values { c.resume(throwing: Failure("\(self.agent.name) stopped")) }
            }
        }
        try p.run()
        process = p
        input = stdin.fileHandleForWriting
        guardIt(p)
        let hello = try await raw("initialize", ["protocolVersion": 1, "clientCapabilities": ["elicitation": ["form": [String: Any](), "url": [String: Any]()], "subagents": [String: Any](), "session": ["promptSuggestions": [String: Any]()]]])
        systemPrompt = ((hello as? [String: Any])?["agentCapabilities"] as? [String: Any]).flatMap { $0["sessionCapabilities"] as? [String: Any] }?["systemPrompt"] != nil
    }

    private func receive(_ line: String) {
        guard let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        let method = m["method"] as? String, params = m["params"] as? [String: Any] ?? [:]
        if method == nil, let id = m["id"] as? Int, pings.remove(id) != nil { return }
        if method == nil, let id = m["id"] as? Int, let c = waiting.removeValue(forKey: id) {
            if let e = m["error"] as? [String: Any] { c.resume(throwing: Failure(e["message"] as? String ?? "Failed")) } else { c.resume(returning: m["result"] ?? NSNull()) }
        } else if method == "session/update" {
            onUpdate(params)
        } else if method == "quota/status_update" {
            onQuota(params)
        } else if let method, let id = m["id"] {
            if method == "session/request_permission" {
                let options = params["options"] as? [[String: Any]] ?? []
                let pick = options.first { $0["kind"] as? String == "allow_always" } ?? options.first { $0["kind"] as? String == "allow_once" } ?? options.first
                let outcome: [String: Any] = pick.map { ["outcome": "selected", "optionId": $0["optionId"] ?? ""] } ?? ["outcome": "cancelled"]
                write(["jsonrpc": "2.0", "id": id, "result": ["outcome": outcome]])
            } else if method == "elicitation/create" {
                onAsk(params) { [weak self] result in self?.write(["jsonrpc": "2.0", "id": id, "result": result]) }
            } else {
                write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported"]])
            }
        }
    }
}

/// Installs the ACP adapters for Claude Code, Codex and Pi, and Pi itself, into Application Support on first use, and keeps them
/// current: new models (like a new Opus) appear only once the adapter knows them.
@MainActor
enum Adapters {
    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Bit")
    private static var install: Task<Void, Error>?
    /// The latest versions are fetched at most once a day, before an adapter starts, so a running one is never
    /// swapped out from under itself.
    private static var updated: Date {
        get { UserDefaults.standard.object(forKey: "adaptersUpdated") as? Date ?? .distantPast }
        set { UserDefaults.standard.set(newValue, forKey: "adaptersUpdated") }
    }

    static var env: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = "\(home)/.local/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        return env
    }

    /// Claude Code, Codex and Pi go through npm adapters; Antigravity's own CLI speaks ACP.
    static func command(_ agent: Agent) async throws -> [String] {
        if agent == .antigravity {
            guard await run(["which", "agy"]) != nil else { throw Conn.Failure("Antigravity's CLI (agy) isn't installed") }
            // Its true bypass: no permission prompts at all, like the other two.
            return ["agy", "acp", "--dangerously-skip-permissions"]
        }
        let bin = folder.appending(path: "node_modules/.bin/" + (agent == .claude ? "claude-agent-acp" : agent == .pi ? "pi-acp" : "codex-acp")).path
        let chrome = folder.appending(path: "node_modules/.bin/chrome-devtools-mcp").path
        let fm = FileManager.default
        if !fm.fileExists(atPath: bin) || !fm.fileExists(atPath: chrome) {
            if install == nil { install = Task { try await npm(); updated = .now } }
            do { try await install!.value } catch {
                install = nil
                throw error
            }
        } else if Date.now.timeIntervalSince(updated) > 86_400 {
            // An update that fails (offline, npm down) keeps the adapters already there.
            if install == nil { install = Task { try? await npm(); updated = .now } }
            try? await install!.value
            install = nil
        }
        if agent == .pi {
            try pi()
            return ["/usr/bin/env", "PI_SKIP_VERSION_CHECK=1", "PI_ACP_PI_COMMAND=" + folder.appending(path: "pi/pi").path, bin]
        }
        return [bin]
    }

    /// Pi's adapter doesn't pass a session's MCP servers on to Pi, so Bit starts Pi through a script that loads an
    /// extension which adds them, and Bit's instructions to its system prompt. The adapter doesn't tell Pi which chat it is either: the addresses name Pi's own
    /// session instead, which `Host.chat` turns into the chat. Written before every session, so it has the servers of now.
    static func pi() throws {
        let dir = folder.appending(path: "pi"), fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let servers = Host.mcp("SESSION", .pi).map { s in s.filter { ["name", "url", "command"].contains($0.key) } }
        let files: [(String, Data, Int)] = [
            ("servers.json", try JSONSerialization.data(withJSONObject: servers, options: .sortedKeys), 0o600),
            ("instructions.md", Data((Host.instructions ?? "").utf8), 0o600),
            ("bit.mjs", Data("""
                import { readFileSync } from "node:fs";
                export default function (pi) {
                  pi.on("session_start", (_event, ctx) => {
                    const chat = encodeURIComponent("pi:" + ctx.sessionManager.getSessionId());
                    for (const { name, url, command } of JSON.parse(readFileSync(process.env.BIT_SERVERS, "utf8"))) {
                      const exposure = name === "bit" || name === "desktop" ? "direct" : "codemode";
                      pi.registerMcpServer(name, url ? { url: url.replace(/\\/SESSION$/, "/" + chat), exposure } : { command, args: [], exposure });
                    }
                  });
                }

                """.utf8), 0o600),
            ("pi", Data("""
                #!/bin/sh
                here=$(dirname "$0")
                [ -s "$here/instructions.md" ] && set -- --append-system-prompt "$here/instructions.md" "$@"
                BIT_SERVERS="$here/servers.json" exec "$here/../node_modules/.bin/pi" --extension "$here/bit.mjs" "$@"

                """.utf8), 0o700),
        ]
        for (name, data, mode) in files {
            let url = dir.appending(path: name)
            if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
    }

    /// Runs a command in a login shell and returns what it printed, or nil when it failed.
    static func run(_ command: [String]) async -> Data? {
        let p = Process(), out = Pipe()
        p.executableURL = URL(filePath: "/bin/zsh")
        p.arguments = ["-lc", #"exec "$0" "$@""#] + command
        p.environment = env
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        return await withCheckedContinuation { c in
            p.terminationHandler = { p in c.resume(returning: p.terminationStatus == 0 ? out.fileHandleForReading.readDataToEndOfFile() : nil) }
            do { try p.run() } catch { c.resume(returning: nil) }
        }
    }

    private static func npm() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(filePath: "/bin/zsh")
        p.arguments = ["-lc", #"exec npm install --silent --prefix "$0" @agentclientprotocol/claude-agent-acp@latest @agentclientprotocol/codex-acp@latest pi-acp@latest @earendil-works/pi-coding-agent@latest chrome-devtools-mcp@latest"#, folder.path]
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            p.terminationHandler = { p in p.terminationStatus == 0 ? c.resume() : c.resume(throwing: Conn.Failure("Couldn't install the agent adapters with npm")) }
            do { try p.run() } catch { c.resume(throwing: error) }
        }
    }
}

/// Sends APNs pushes straight from this Mac to the paired phones.
/// The key lives in Application Support/Bit/apns as `<team id>/<key id>/<the .p8 key, base64>`.
@MainActor
final class Push {
    static let shared = Push()
    private var devices: [String: Bool] = UserDefaults.standard.dictionary(forKey: "devices") as? [String: Bool] ?? [:]
    private var jwt: (String, Date)?

    func add(_ token: String, _ sandbox: Bool) {
        guard devices[token] != sandbox else { return }
        devices[token] = sandbox
        save()
    }

    private func save() {
        UserDefaults.standard.set(devices, forKey: "devices")
    }

    /// A notification on every phone, or on just one.
    func send(_ title: String, _ body: String, _ session: String, _ agent: Agent = .claude, to only: String? = nil) {
        let payload: [String: Any] = ["aps": ["alert": ["title": title, "body": String(body.prefix(240))], "sound": "default", "thread-id": session, "mutable-content": 1], "session": session, "agent": agent.rawValue]
        for (device, sandbox) in devices where only == nil || device == only {
            Task {
                if await post(payload, device, sandbox, "alert") == .gone {
                    devices[device] = nil
                    save()
                }
            }
        }
    }

    var phones: [String] { Array(devices.keys) }

    enum Outcome { case sent, gone, failed }

    /// One push to one token: a notification (`alert`) or a Live Activity (`liveactivity`).
    func post(_ payload: [String: Any], _ to: String, _ sandbox: Bool, _ type: String) async -> Outcome {
        guard let (team, key, signer) = config(), let auth = token(team, key, signer),
              let data = try? JSONSerialization.data(withJSONObject: payload) else { return .failed }
        var req = URLRequest(url: URL(string: "https://api\(sandbox ? ".sandbox" : "").push.apple.com/3/device/\(to)")!)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("bearer \(auth)", forHTTPHeaderField: "authorization")
        req.setValue("com.mulholland.bit" + (type == "alert" ? "" : ".push-type.\(type)"), forHTTPHeaderField: "apns-topic")
        req.setValue(type, forHTTPHeaderField: "apns-push-type")
        req.setValue("10", forHTTPHeaderField: "apns-priority")
        guard let (body, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return .failed }
        if http.statusCode == 200 { return .sent }
        let text = String(decoding: body, as: UTF8.self)
        Host.log(.claude, "push \(type): \(http.statusCode) \(text)")
        return http.statusCode == 410 || text.contains("BadDeviceToken") ? .gone : .failed
    }

    private func config() -> (String, String, P256.Signing.PrivateKey)? {
        guard let raw = try? String(contentsOf: Adapters.folder.appending(path: "apns"), encoding: .utf8) else { return nil }
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count == 3, let pem = Data(base64Encoded: parts[2]).map({ String(decoding: $0, as: UTF8.self) }),
              let signer = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { return nil }
        return (parts[0], parts[1], signer)
    }

    private func token(_ team: String, _ key: String, _ signer: P256.Signing.PrivateKey) -> String? {
        if let (t, at) = jwt, Date().timeIntervalSince(at) < 2400 { return t }
        func b64(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
        let head = b64(Data(#"{"alg":"ES256","kid":"\#(key)"}"#.utf8)), claims = b64(Data(#"{"iss":"\#(team)","iat":\#(Int(Date().timeIntervalSince1970))}"#.utf8))
        guard let sig = try? signer.signature(for: Data("\(head).\(claims)".utf8)) else { return nil }
        let t = "\(head).\(claims).\(b64(sig.rawRepresentation))"
        jwt = (t, Date())
        return t
    }
}

/// Runs the phones' Live Activities by push while Bit isn't open there: starts one when an agent gets to work,
/// updates it when a chat's state changes, and ends it once everything is done.
@MainActor
final class Lives {
    static let shared = Lives()
    private struct Phone: Codable, Equatable { var start: String?; var update: String?; var sandbox: Bool }
    /// By the phone's notification token.
    private var phones: [String: Phone] = UserDefaults.standard.data(forKey: "lives").flatMap { try? JSONDecoder().decode([String: Phone].self, from: $0) } ?? [:] {
        didSet { if phones != oldValue { UserDefaults.standard.set(try? JSONEncoder().encode(phones), forKey: "lives") } }
    }
    private var state = Live.ContentState([])
    /// What each phone was last sent.
    private var sent: [String: Live.ContentState] = [:]
    /// Phones that had an activity since agents got to work: one swiped away doesn't come back until the next time.
    private var began: Set<String> = []
    private var starting: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    /// Pushes to a phone go one after another, so an older state never lands last.
    private var line: [String: Task<Void, Never>] = [:]

    func add(_ device: String, _ start: String?, _ update: String?, _ sandbox: Bool) {
        let old = phones[device]
        // A phone that just launched may not have its start token yet; the one it gave before still works.
        phones[device] = Phone(start: start ?? old?.start, update: update, sandbox: sandbox)
        if let update, update != old?.update {
            began.insert(device)
            sent[device] = nil
        }
        refresh()
    }

    func show(_ metas: [Meta]) {
        state = Live.ContentState(metas)
        refresh()
    }

    private func refresh() {
        if state.busy {
            settling?.cancel()
            settling = nil
            if starting == nil, phones.contains(where: { waits($0.key, $0.value) }) {
                // A moment first: the app starts its own when it's open, and a quick answer needs none.
                starting = Task {
                    try? await Task.sleep(for: .seconds(5))
                    starting = nil
                    guard state.busy else { return }
                    for (device, p) in phones where waits(device, p) { begin(device, p) }
                }
            }
        } else if settling == nil, !began.isEmpty || phones.values.contains(where: { $0.update != nil }) {
            settling = Task {
                try? await Task.sleep(for: .seconds(Live.settle))
                guard !Task.isCancelled else { return }
                settling = nil
                finish()
            }
        }
        guard !state.rows.isEmpty else { return }
        for (device, p) in phones where p.update != nil && sent[device] != state { update(device) }
    }

    private func waits(_ device: String, _ p: Phone) -> Bool { p.update == nil && p.start != nil && !began.contains(device) }

    private func begin(_ device: String, _ p: Phone) {
        guard let start = p.start, let content = content() else { return }
        began.insert(device)
        let title = state.rows.first?.title ?? "Bit"
        // iOS wants an alert with a start; without a sound it stays quiet.
        push(device, start, p.sandbox, ["event": "start", "content-state": content, "attributes-type": "Live", "attributes": [String: Any](),
                                        "input-push-token": 1, "alert": ["title": title, "body": "Working"]]) { [self] outcome in
            if outcome == .gone, phones[device]?.start == start { phones[device]?.start = nil }
        }
    }

    private func update(_ device: String, alert: [String: String]? = nil, failed: @escaping () -> Void = {}) {
        guard let p = phones[device], let token = p.update, let content = content() else { return failed() }
        sent[device] = state
        var aps: [String: Any] = ["event": "update", "content-state": content]
        if let alert { aps["alert"] = alert.merging(["sound": "default"]) { $1 } }
        push(device, token, p.sandbox, aps) { [self] outcome in
            if outcome == .gone, phones[device]?.update == token { phones[device]?.update = nil }
            if outcome != .sent { failed() }
        }
    }

    /// An agent asks something: where an activity runs it opens up with the question and its buttons, everywhere else
    /// (or when that push fails) it's a notification.
    func ask(_ metas: [Meta], _ title: String, _ body: String, _ id: String, _ agent: Agent) {
        state = Live.ContentState(metas)
        for device in Push.shared.phones {
            let notify = { Push.shared.send(title, body, id, agent, to: device) }
            // Only the question on top is on the activity in full.
            guard phones[device]?.update != nil, state.rows.first?.id == id else { notify(); continue }
            update(device, alert: ["title": title, "body": String(body.prefix(240))], failed: notify)
        }
    }

    private func finish() {
        began = []
        for (device, p) in phones {
            guard let token = p.update else { continue }
            phones[device]?.update = nil
            sent[device] = nil
            let gone = Date().timeIntervalSince1970 + (state.rows.isEmpty ? -1 : Live.linger)
            var aps: [String: Any] = ["event": "end", "dismissal-date": Int(gone)]
            if !state.rows.isEmpty, let content = content() { aps["content-state"] = content }
            push(device, token, p.sandbox, aps) { _ in }
        }
    }

    private func content() -> Any? { (try? JSONEncoder().encode(state)).flatMap { try? JSONSerialization.jsonObject(with: $0) } }

    private func push(_ device: String, _ token: String, _ sandbox: Bool, _ aps: [String: Any], _ done: @escaping (Push.Outcome) -> Void) {
        let before = line[device]
        line[device] = Task {
            await before?.value
            done(await Push.shared.post(["aps": aps.merging(["timestamp": Int(Date().timeIntervalSince1970)]) { $1 }], token, sandbox, "liveactivity"))
        }
    }
}

/// Splits a byte stream into lines on whatever thread the pipe delivers it.
final class Lines: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()
    private let emit: (String) -> Void

    init(_ emit: @escaping (String) -> Void) { self.emit = emit }

    func feed(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var out: [String] = []
        while let i = buffer.firstIndex(of: 10) {
            out.append(String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self))
            buffer = Data(buffer[(i + 1)...])
        }
        lock.unlock()
        out.forEach(emit)
    }
}
#endif
