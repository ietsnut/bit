#if os(macOS)
import Foundation
import Network

/// Your Chrome, shared by every session. Chrome asks you to allow each new remote-debugging connection,
/// so instead of every session starting its own `chrome-devtools-mcp`, the host runs one and serves it to
/// all of them as an MCP server over HTTP on 127.0.0.1. You allow Chrome once per host run.
@MainActor
final class Chrome {
    static let shared = Chrome()
    static let port: UInt16 = 47824
    static let url = "http://127.0.0.1:\(port)/mcp"
    /// The address one session uses, so the host knows which session opened which tab.
    static func url(_ session: String) -> String {
        url + "/" + (session.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }

    private var listener: NWListener?
    private var input: FileHandle?
    private var ready: Task<Void, Error>?
    private var next = 0
    private var waiting: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    /// The server's answer to `initialize`, given to every session that connects.
    private var hello: [String: Any] = [:]
    /// Tabs agents opened, with the session and when it last used each. They close an hour after the session
    /// last touched them, once its turn is over, or as soon as the session is gone, so they don't pile up.
    private var opened: [Int: (session: String, used: Date)] = [:]
    private var sweeping: Task<Void, Never>?
    /// Tabs an agent brought to the front to show you; those stay open until you close them.
    private var shown: Set<Int> = []

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Chrome.port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c) } }
        l.start(queue: .main)
        listener = l
        // Connect to Chrome now, so it asks to allow it when the host starts rather than mid-task.
        Task {
            try? await boot()
            _ = try? await call("tools/call", ["name": "list_pages", "arguments": [String: Any]()])
        }
    }

    // MARK: HTTP

    private func accept(_ c: NWConnection) {
        c.start(queue: .main)
        read(c, Data())
    }

    /// Reads one request (headers, then as many bytes as Content-Length says) and answers it.
    private func read(_ c: NWConnection, _ so: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                var buf = so
                if let data { buf.append(data) }
                if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                    let lines = head.components(separatedBy: "\r\n")
                    let first = lines.first?.split(separator: " ") ?? []
                    let method = first.first.map(String.init) ?? ""
                    // `/mcp/<session>`: which session is asking.
                    let path = first.count > 1 ? String(first[1]) : ""
                    let session = path.hasPrefix("/mcp/") ? String(path.dropFirst(5)).removingPercentEncoding : nil
                    let length = lines.dropFirst().compactMap { l -> Int? in
                        let p = l.split(separator: ":", maxSplits: 1)
                        return p.count == 2 && p[0].lowercased() == "content-length" ? Int(p[1].trimmingCharacters(in: .whitespaces)) : nil
                    }.first ?? 0
                    let body = buf[end.upperBound...]
                    if body.count >= length {
                        await self.answer(c, method, session.map { Host.shared?.chat($0) ?? $0 }, Data(body.prefix(length)))
                        return
                    }
                }
                if done || error != nil { c.cancel(); return }
                self.read(c, buf)
            }
        }
    }

    private func answer(_ c: NWConnection, _ method: String, _ session: String?, _ body: Data) async {
        guard method == "POST" else {
            return reply(c, method == "DELETE" ? 200 : 405, nil)
        }
        guard let m = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let name = m["method"] as? String else {
            return reply(c, 400, nil)
        }
        // Notifications (initialized, cancelled) need no answer from the shared server.
        guard let id = m["id"] else { return reply(c, 202, nil) }
        var out: [String: Any] = ["jsonrpc": "2.0", "id": id]
        do {
            try await boot()
            if name == "initialize" {
                out["result"] = hello
            } else {
                var r = try await call(name, m["params"] as? [String: Any] ?? [:])
                if name == "tools/list" { r = Chrome.plain(r) }
                if let e = r["error"] { out["error"] = e } else { out["result"] = r["result"] ?? [String: Any]() }
                if let session, !session.isEmpty, name == "tools/call", r["error"] == nil, let p = m["params"] as? [String: Any] {
                    await track(session, p["name"] as? String ?? "", p["arguments"] as? [String: Any] ?? [:], r)
                }
                // Showing you a tab: Chrome brings the tab forward, and Chrome itself comes in front of other apps.
                if let p = m["params"] as? [String: Any], p["name"] as? String == "select_page",
                   (p["arguments"] as? [String: Any])?["bringToFront"] as? Bool == true, r["error"] == nil {
                    if let page = (p["arguments"] as? [String: Any])?["pageId"] as? Int { shown.insert(page) }
                    // `open`, not NSWorkspace: AppKit would make the headless host show up in the Dock.
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    p.arguments = ["-b", "com.google.Chrome"]
                    try? p.run()
                }
            }
        } catch {
            out["error"] = ["code": -32000, "message": "Chrome: \(error.localizedDescription)"]
        }
        reply(c, 200, try? JSONSerialization.data(withJSONObject: out))
    }

    /// Each isolated context is a new incognito window, so new_page's `isolatedContext` says to use it only when it's needed.
    private static func plain(_ r: [String: Any]) -> [String: Any] {
        guard var result = r["result"] as? [String: Any], var tools = result["tools"] as? [[String: Any]] else { return r }
        for i in tools.indices where tools[i]["name"] as? String == "new_page" {
            guard var schema = tools[i]["inputSchema"] as? [String: Any], var props = schema["properties"] as? [String: Any],
                  var field = props["isolatedContext"] as? [String: Any] else { continue }
            field["description"] = "Leave this out unless you truly need a clean slate (separate cookies and logins, say to test signing in as another user): "
                + "each name opens a new incognito window on the user's screen. Without it the tab opens in the user's own Chrome window, signed in as them. "
                + "Reuse one name per session, and close its pages with close_page when you're done."
            props["isolatedContext"] = field
            schema["properties"] = props
            tools[i]["inputSchema"] = schema
        }
        result["tools"] = tools
        var r = r
        r["result"] = result
        return r
    }

    private func reply(_ c: NWConnection, _ status: Int, _ body: Data?) {
        let text = [200: "OK", 202: "Accepted", 400: "Bad Request", 405: "Method Not Allowed"][status] ?? "OK"
        var head = "HTTP/1.1 \(status) \(text)\r\nConnection: close\r\nContent-Length: \(body?.count ?? 0)\r\n"
        if body != nil { head += "Content-Type: application/json\r\n" }
        var data = Data((head + "\r\n").utf8)
        if let body { data.append(body) }
        c.send(content: data, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: The one chrome-devtools-mcp

    private func boot() async throws {
        if ready == nil { ready = Task { try await launch() } }
        do { try await ready!.value } catch {
            ready = nil
            throw error
        }
    }

    private func launch() async throws {
        let bin = Adapters.folder.appending(path: "node_modules/.bin/chrome-devtools-mcp").path
        guard FileManager.default.fileExists(atPath: bin) else { throw Conn.Failure("chrome-devtools-mcp isn't installed yet") }
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(filePath: "/bin/zsh")
        p.arguments = ["-lc", #"exec "$0" "$@""#, bin, "--autoConnect"]
        p.environment = Adapters.env
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        let lines = Lines { [weak self] line in Task { @MainActor in self?.receive(line) } }
        stdout.fileHandleForReading.readabilityHandler = { h in lines.feed(h.availableData) }
        p.terminationHandler = { [weak self] _ in
            stdout.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self else { return }
                self.input = nil
                self.ready = nil
                // A new server numbers pages afresh; never close a tab by an old number.
                self.opened = [:]
                self.shown = []
                let w = self.waiting
                self.waiting = [:]
                for c in w.values { c.resume(throwing: Conn.Failure("it stopped")) }
            }
        }
        try p.run()
        input = stdin.fileHandleForWriting
        let r = try await call("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "bit", "version": "1"]])
        hello = r["result"] as? [String: Any] ?? [:]
        let show = "To show the user something in Chrome, open or find the page, then call select_page with bringToFront: true; Chrome comes to the front on their Mac with that tab. Open pages as tabs in the user's own window; use new_page's isolatedContext only when you need separate cookies or logins, since each one is a new incognito window. When you're done with a page you opened, do one of two things: if it shows the user something they should see, leave it open and bring it to the front with select_page (bringToFront: true), and tell them; otherwise close it with close_page. Tabs you bring to the front stay open for the user; Bit closes the others an hour after you last used them."
        hello["instructions"] = [hello["instructions"] as? String, show].compactMap { $0 }.joined(separator: "\n\n")
        write(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    private func call(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        guard input != nil else { throw Conn.Failure("it isn't running") }
        next += 1
        let id = next
        return try await withCheckedThrowingContinuation { c in
            waiting[id] = c
            write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        }
    }

    private func write(_ m: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: m) else { return }
        input?.write(data + Data([10]))
    }

    private func receive(_ line: String) {
        guard let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        if m["method"] == nil, let id = m["id"] as? Int, let c = waiting.removeValue(forKey: id) {
            c.resume(returning: m)
        } else if m["method"] != nil, let id = m["id"] {
            // The server asking the client something (roots, say): the shared server has no one client to ask.
            write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported"]])
        }
    }

    // MARK: Tabs agents open

    /// Notes the tabs a session opens and when it last used them, so idle ones can be closed.
    private func track(_ session: String, _ tool: String, _ args: [String: Any], _ r: [String: Any]) async {
        var page = args["pageId"] as? Int
        if page == nil, tool == "new_page" {
            page = Chrome.selected(r)
            if page == nil, let l = try? await call("tools/call", ["name": "list_pages", "arguments": [String: Any]()]) {
                page = Chrome.selected(l)
            }
        }
        guard let page else { return }
        if tool == "new_page" { opened[page] = (session, .now) } else if opened[page] != nil { opened[page]!.used = .now }
        sweep()
    }

    /// Every few minutes, closes the tabs agents opened and have left alone.
    private func sweep() {
        guard sweeping == nil else { return }
        sweeping = Task {
            while !opened.isEmpty {
                try? await Task.sleep(for: .seconds(300))
                for (page, o) in opened where !shown.contains(page) {
                    let busy = Host.shared?.busy(o.session)
                    guard busy == nil || (busy == false && o.used < .now - 3600) else { continue }
                    opened[page] = nil
                    _ = try? await call("tools/call", ["name": "close_page", "arguments": ["pageId": page]])
                }
            }
            sweeping = nil
        }
    }

    private static func text(_ r: [String: Any]) -> String {
        ((r["result"] as? [String: Any])?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
    }

    /// The page marked `[selected]` in a page list.
    private static func selected(_ r: [String: Any]) -> Int? {
        text(r).split(separator: "\n").first { $0.hasSuffix("[selected]") }.flatMap { l in Int(l.prefix { $0.isNumber }) }
    }
}
#endif
