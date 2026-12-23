#if os(macOS)
import Foundation

/// Bit's own MCP server (`bit`), which every session gets: agents see, message, start and manage the other chats,
/// whichever agent runs them. Served by the host next to the connectors on 127.0.0.1.
@MainActor
enum Tools {
    /// In the address and new each run: web pages and other programs can reach 127.0.0.1 too, and must not start agents.
    private static let secret = UUID().uuidString

    /// The address one session uses, so the host knows which chat is calling.
    static func url(_ session: String) -> String {
        "http://127.0.0.1:\(Connectors.port)/bit/\(secret)/" + (session.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }

    static func session(_ path: String) -> String? {
        let prefix = "/bit/\(secret)/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    private static let about = """
    Bit is the app you run in: the user's chats with Claude, Codex, Antigravity and Pi agents on this Mac. These tools let you see and run the other chats. \
    Use them when the user asks about other chats or agents, or wants work handed to or split over them. \
    A chat you start or message works on its own, and its final reply arrives in your chat as a new message once it's done: \
    end your turn rather than polling, or call wait when you need the reply within this turn. \
    A chat you start knows nothing of yours, so give it everything it needs. The user sees every chat. \
    To let the user hear an audio file, write its absolute path in your reply: Bit shows a player for it.
    """

    private static let string: [String: Any] = ["type": "string"], flag: [String: Any] = ["type": "boolean"]
    private static func text(_ about: String) -> [String: Any] { ["type": "string", "description": about] }
    private static let chat = text("The chat's id, or its exact title.")
    private static let own = text("The chat's id or exact title; your own when left out.")
    private static let reply: [String: Any] = ["type": "boolean", "description": "Its final reply comes back to your chat as a message. Default true."]
    private static let picks: [String: Any] = [
        "model": text("A model by id or name, such as opus; see info."), "effort": text("How hard it thinks; see info."), "speed": text("Fast mode or not, where offered; see info."),
    ]

    private static let tools: [[String: Any]] = [
        Desktop.tool("chats", "List the chats in Bit, newest first: id, title, agent, folder, and whether each is working, waiting on a question or idle. Yours is marked.",
                     ["search": text("Only chats with this in their title or folder.")]),
        Desktop.tool("read", "Read a chat: its state, the question it waits on if any, and its latest messages and tool calls.",
                     ["chat": chat, "last": ["type": "integer", "description": "How many entries, from the end. Default 20."]], ["chat"]),
        Desktop.tool("send", "Send a message to a chat. If it's working, the message waits for its turn to end, unless now is set. /clear and the agent's other slash commands work too.",
                     ["chat": chat, "text": string, "now": ["type": "boolean", "description": "Put it into the running turn (not Antigravity)."], "reply": reply], ["chat", "text"]),
        Desktop.tool("start", "Start a new chat with an agent.",
                     ["text": text("The first message: the whole task."), "agent": ["type": "string", "enum": Agent.allCases.map(\.rawValue), "description": "Default: the same as you."],
                      "folder": text("A path, or the name of a folder on the Desktop. Default: yours."), "title": string, "reply": reply].merging(picks) { a, _ in a }, ["text"]),
        Desktop.tool("wait", "Wait until all these chats are done or one asks a question, at most 50 seconds, and get their latest replies. Call it again to wait longer.",
                     ["chats": ["type": "array", "items": string, "description": "Ids or exact titles."]], ["chats"]),
        Desktop.tool("stop", "Stop a chat's running turn.", ["chat": chat], ["chat"]),
        Desktop.tool("answer", "Answer the question a chat is waiting on (see read).",
                     ["chat": chat, "values": ["type": "object", "description": "Field key → the option's value, a text, or a list of values.", "additionalProperties": true],
                      "decline": flag], ["chat"]),
        Desktop.tool("configure", "Change a chat's title, model, effort or speed.", ["chat": own, "title": string].merging(picks) { a, _ in a }),
        Desktop.tool("delete", "Delete a chat for good, from Bit and from its agent's history.", ["chat": chat], ["chat"]),
        Desktop.tool("notify", "Send a push notification to the user's phone; tapping it opens your chat.", ["text": string, "title": text("Default: your chat's title.")], ["text"]),
        Desktop.tool("info", "What Bit offers: each agent's models, efforts and speeds, how much of each plan is used, and the project folders.", [:]),
    ]

    /// Answers one MCP request; nil for a notification.
    static func answer(_ session: String, _ body: Data) async -> Data? {
        guard let m = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let id = m["id"], let method = m["method"] as? String else { return nil }
        let params = m["params"] as? [String: Any] ?? [:]
        var out: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            out["result"] = ["protocolVersion": params["protocolVersion"] ?? "2025-06-18", "capabilities": ["tools": [String: Any]()],
                             "serverInfo": ["name": "bit", "version": "1"], "instructions": about]
        case "ping": out["result"] = [String: Any]()
        case "tools/list": out["result"] = ["tools": tools]
        case "tools/call":
            do {
                let text = try await Host.shared.tool(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:], session)
                out["result"] = ["content": [["type": "text", "text": text]]]
            } catch {
                out["result"] = ["content": [["type": "text", "text": error.localizedDescription]], "isError": true]
            }
        default: out["error"] = ["code": -32601, "message": "Bit has no \(method)"]
        }
        return try? JSONSerialization.data(withJSONObject: out)
    }
}

extension Host {
    /// Runs one of Bit's tools for the chat `me`.
    fileprivate func tool(_ name: String, _ a: [String: Any], _ me: String) async throws -> String {
        func string(_ k: String) -> String? { (a[k] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
        func need(_ k: String) throws -> String {
            guard let s = string(k) else { throw Conn.Failure("\(k) is missing") }
            return s
        }
        let picks = [("model", "model"), ("effort", "thought_level"), ("speed", "speed")].compactMap { k, kind in string(k).map { (kind, $0) } }
        let reply = a["reply"] as? Bool ?? true

        switch name {
        case "chats":
            let q = string("search")
            let found = metas.filter { m in q.map { m.title.localizedCaseInsensitiveContains($0) || m.dir.localizedCaseInsensitiveContains($0) } ?? true }
            return found.isEmpty ? "No chats." : found.map { line($0.id, me) }.joined(separator: "\n")

        case "read":
            let id = try find(try need("chat"))
            await load(id)
            while loading.contains(id) { try? await Task.sleep(for: .milliseconds(200)) }
            guard let s = sessions[id] else { throw Conn.Failure("That chat is gone") }
            let last = max(1, (a["last"] as? NSNumber)?.intValue ?? 20)
            let entries = s.items.suffix(last).map { i in
                let who = switch i.kind { case .user: "user"; case .text: s.meta.agent.rawValue; case .tool: "tool"; case .error: "error" }
                return "[\(who)] " + ([i.text] + (i.files ?? []).map { "(file: \($0.name))" }).filter { !$0.isEmpty }.joined(separator: " ")
            }
            let more = s.items.count > last ? "\n(\(s.items.count - last) earlier entries)" : ""
            let text = entries.joined(separator: "\n\n")
            return line(id, me) + more + "\n\n" + (text.count > 60_000 ? "…" + text.suffix(60_000) : text)

        case "send":
            let id = try find(try need("chat")), text = try need("text")
            guard let s = sessions[id] else { throw Conn.Failure("That chat is gone") }
            // A slash command must stay at the start of the message.
            let command = text.hasPrefix("/"), back = reply && !command && id != me
            let full = command ? text : signed(text, me, back)
            let working = s.meta.running
            if a["now"] as? Bool == true, working, s.loaded, !loading.contains(id) {
                await prompt(id, full)
                await steer(id)
            } else {
                handle(.send(id: id, text: full, files: []))
            }
            if back { owe(id, me) }
            let taken = sessions[id]?.queue.contains { $0.0 == full } == true || (working && a["now"] as? Bool != true)
                ? "It's working; your message is next." : "Sent."
            return taken + (back ? " Its reply will arrive in your chat." : "")

        case "start":
            let text = try need("text")
            guard let agent = string("agent").map({ Agent(rawValue: $0.lowercased()) }) ?? sessions[me]?.meta.agent ?? .claude else {
                throw Conn.Failure("agent is one of \(Agent.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            let dir = try folder(string("folder"), me)
            let id = UUID().uuidString
            place(id, agent, dir, text)
            if let t = string("title") { handle(.rename(id: id, title: t)) }
            active[id, default: 0] += 1
            defer { active[id] = active[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
            do {
                try await begin(id)
                try await pick(id, picks)
            } catch {
                handle(.delete(id: id))
                throw error
            }
            handle(.send(id: id, text: signed(text, me, reply), files: []))
            if reply { owe(id, me) }
            return "Started \(agent.name) in \(dir), chat id \(id)." + (reply ? " Its reply will arrive in your chat." : "")

        case "wait":
            let ids = try (a["chats"] as? [String] ?? []).map(find).filter { $0 != me }
            guard !ids.isEmpty else { throw Conn.Failure("chats is missing: name at least one other chat") }
            for id in ids { awaited[id, default: []].append(me) }
            let end = Date().addingTimeInterval(50)
            while Date() < end, !ids.allSatisfy(settled), !ids.contains(where: { sessions[$0]?.meta.ask != nil }) {
                try? await Task.sleep(for: .milliseconds(300))
            }
            return ids.map { id in
                if let i = awaited[id]?.firstIndex(of: me) { awaited[id]!.remove(at: i) }
                if awaited[id]?.isEmpty == true { awaited[id] = nil }
                guard settled(id) else { return line(id, me) }
                // Returned here, so it needn't also arrive as a message.
                owed[id]?.remove(me)
                if owed[id]?.isEmpty == true { owed[id] = nil }
                return line(id, me) + "\n" + latest(id)
            }.joined(separator: "\n\n")

        case "stop":
            let id = try find(try need("chat"))
            handle(.stop(id: id))
            return "Stopped."

        case "answer":
            let id = try find(try need("chat"))
            guard let ask = sessions[id]?.meta.ask else { throw Conn.Failure("That chat isn't waiting on a question") }
            func plain(_ v: Any) -> String {
                if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
                return "\(v)"
            }
            let values = (a["values"] as? [String: Any] ?? [:]).mapValues { v in (v as? [Any])?.map(plain) ?? [plain(v)] }
            if let wrong = values.keys.first(where: { k in !ask.fields.contains { $0.key == k } }) {
                throw Conn.Failure("It has no field \(wrong); its fields: \(ask.fields.map(\.key).joined(separator: ", "))")
            }
            handle(.answer(id: id, ask: ask.id, accept: a["decline"] as? Bool != true, values: values))
            return "Answered."

        case "configure":
            let id = try string("chat").map(find) ?? me
            await load(id)
            while loading.contains(id) { try? await Task.sleep(for: .milliseconds(200)) }
            try await pick(id, picks)
            if let t = string("title") { handle(.rename(id: id, title: t)) }
            return line(id, me)

        case "delete":
            let id = try find(try need("chat"))
            let title = sessions[id]?.meta.title ?? ""
            handle(.delete(id: id))
            return "Deleted “\(title)”."

        case "notify":
            Push.shared.send(string("title") ?? sessions[me]?.meta.title ?? "Bit", try need("text"), me, sessions[me]?.meta.agent ?? .claude)
            return "Sent."

        case "info":
            var out: [String] = []
            for agent in Agent.allCases {
                out.append("## \(agent.name) (\(agent.rawValue))")
                for s in defaults[agent] ?? [] {
                    let label = ["thought_level": "effort"][s.kind] ?? s.kind
                    out.append("\(label): " + s.choices.map { c in (c.value == c.name ? c.value : "\(c.value) (\(c.name))") + (c.value == s.value ? " [default]" : "") }.joined(separator: ", "))
                }
                for u in usage where u.agent == agent {
                    out.append("used, \(u.label): " + [u.percent.map { "\(Int($0.rounded()))%" }, u.note, u.resets.map { "resets \($0.formatted(.iso8601))" }].compactMap { $0 }.joined(separator: ", "))
                }
            }
            return (out + ["## Folders"] + dirs).joined(separator: "\n")

        default: throw Conn.Failure("Bit has no tool \(name)")
        }
    }

    private func find(_ chat: String) throws -> String {
        if sessions[chat] != nil { return chat }
        let named = sessions.values.filter { $0.meta.title.compare(chat, options: .caseInsensitive) == .orderedSame }
        guard let one = named.first else { throw Conn.Failure("No chat “\(chat)”; see chats") }
        guard named.count == 1 else { throw Conn.Failure("\(named.count) chats are called “\(chat)”; use an id: \(named.map(\.meta.id).joined(separator: ", "))") }
        return one.meta.id
    }

    private func folder(_ name: String?, _ me: String) throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let name else { return sessions[me]?.meta.dir ?? home.path }
        let path = (name as NSString).expandingTildeInPath
        let url = path.hasPrefix("/") ? URL(filePath: path) : home.appending(path: "Desktop").appending(path: path)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else { throw Conn.Failure("There's no folder \(url.path)") }
        return url.standardizedFileURL.path
    }

    /// Sets a chat's model, effort or speed by id or name, model first since it changes what the others offer.
    /// Only for that chat: the user's defaults stay as they are.
    private func pick(_ id: String, _ picks: [(String, String)]) async throws {
        for (kind, want) in picks {
            let label = kind == "thought_level" ? "effort" : kind
            guard let s = sessions[id]?.meta.settings?.first(where: { $0.kind == kind }) else { throw Conn.Failure("This agent or model has no \(label) to set") }
            func same(_ t: String) -> Bool { t.compare(want, options: .caseInsensitive) == .orderedSame }
            guard let c = s.choices.first(where: { same($0.value) || same($0.name) })
                    ?? s.choices.first(where: { $0.value.localizedCaseInsensitiveContains(want) || $0.name.localizedCaseInsensitiveContains(want) }) else {
                throw Conn.Failure("No \(label) “\(want)”; it offers \(s.choices.map(\.value).joined(separator: ", "))")
            }
            guard c.value != s.value else { continue }
            await set(id, s.id, c.value)
            guard sessions[id]?.meta.settings?.first(where: { $0.id == s.id })?.value == c.value else { throw Conn.Failure("The agent didn't take \(label) \(c.value)") }
        }
    }

    /// A chat in a line or two: what it is and what it's doing.
    private func line(_ id: String, _ me: String) -> String {
        guard let m = sessions[id]?.meta else { return "\(id): deleted" }
        var state = settled(id) ? "idle" : "working"
        if m.ask != nil { state = "waiting on a question" } else if let doing = m.activity { state += " (\(doing.prefix(80)))" }
        var parts = [m.agent.rawValue, m.dir, state, "updated \(m.updated.formatted(.iso8601))"]
        for s in m.settings ?? [] { parts.append("\(s.kind == "thought_level" ? "effort" : s.kind) \(s.value)") }
        if let c = m.context { parts.append("context \(Int(c))% full") }
        let subs = m.subagents.filter { !$0.done }.count
        if subs > 0 { parts.append("\(subs) subagents working") }
        if !m.queued.isEmpty { parts.append("\(m.queued.count) messages queued") }
        var out = "\(id)\(id == me ? " (you)" : ""): “\(m.title)” · " + parts.joined(separator: " · ")
        if let a = m.ask {
            out += "\n  Asks: \(a.message)" + (a.url.map { " \($0)" } ?? "")
            for f in a.fields {
                out += "\n  - \(f.key) (\(f.kind.rawValue)): \(f.title)"
                if !f.options.isEmpty { out += " Options: " + f.options.map { $0.value == $0.title ? $0.value : "\($0.value) (\($0.title))" }.joined(separator: ", ") }
            }
        }
        return out
    }

    /// Nothing running, queued or on its way, subagents and their wrap-up included.
    private func settled(_ id: String) -> Bool {
        guard let s = sessions[id] else { return true }
        return active[id] == nil && !s.meta.busy && s.queue.isEmpty && !held.contains(id)
    }

    /// The chat's reply to its last message: its closing text, or why there is none.
    private func latest(_ id: String) -> String {
        guard let s = sessions[id] else { return "(The chat was deleted.)" }
        let turn = s.items.suffix(from: (s.items.lastIndex { $0.kind == .user }).map { $0 + 1 } ?? s.items.startIndex)
        return turn.last { ($0.kind == .text || $0.kind == .error) && !$0.text.isEmpty }?.text ?? "(It ended without a reply.)"
    }

    private func signed(_ text: String, _ me: String, _ back: Bool) -> String {
        guard let m = sessions[me]?.meta else { return text }
        return "\(text)\n\n(From \(m.agent.name) in the chat “\(m.title)”, id \(me).\(back ? " Your final reply goes back to it by itself." : ""))"
    }

    /// Hands the chat's reply to `caller` once it's done.
    private func owe(_ id: String, _ caller: String) {
        owed[id, default: []].insert(caller)
        guard watched.insert(id).inserted else { return }
        let title = sessions[id]?.meta.title ?? "", agent = sessions[id]?.meta.agent.name ?? ""
        Task {
            while owed[id] != nil, !settled(id) { try? await Task.sleep(for: .milliseconds(500)) }
            watched.remove(id)
            let text = latest(id), name = sessions[id]?.meta.title ?? title
            for c in owed.removeValue(forKey: id) ?? [] where sessions[c] != nil && awaited[id]?.contains(c) != true {
                handle(.send(id: c, text: "\(text)\n\n(The reply from \(agent) in the chat “\(name)”, id \(id).)", files: []))
            }
        }
    }
}
#endif
