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

    private var listener: NWListener?
    private var input: FileHandle?
    private var ready: Task<Void, Error>?
    private var next = 0
    private var waiting: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    /// The server's answer to `initialize`, given to every session that connects.
    private var hello: [String: Any] = [:]
    /// The Bit extension's picks (`POST /pick`): what to say about the element, and its screenshot.
    var picked: (String, File?) -> Void = { _, _ in }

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
                    let request = lines.first?.split(separator: " ").map(String.init) ?? []
                    let method = request.first ?? "", path = request.count > 1 ? request[1] : ""
                    let length = lines.dropFirst().compactMap { l -> Int? in
                        let p = l.split(separator: ":", maxSplits: 1)
                        return p.count == 2 && p[0].lowercased() == "content-length" ? Int(p[1].trimmingCharacters(in: .whitespaces)) : nil
                    }.first ?? 0
                    let body = buf[end.upperBound...]
                    if body.count >= length {
                        if path == "/pick" { return self.pick(c, method, Data(body.prefix(length))) }
                        await self.answer(c, method, Data(body.prefix(length)))
                        return
                    }
                }
                if done || error != nil { c.cancel(); return }
                self.read(c, buf)
            }
        }
    }

    /// From the extension: the page, the element and a screenshot of it, turned into text and an image for your message.
    private func pick(_ c: NWConnection, _ method: String, _ body: Data) {
        guard method == "POST", let p = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return reply(c, 400, nil) }
        let s = { (k: String) in (p[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var text = "In Chrome, “\(s("title") ?? "page")” (\(s("url") ?? "")):"
        if let selector = s("selector") { text += " `\(selector)`" }
        if let html = s("html") { text += "\n```html\n\(html.prefix(1500))\n```" }
        let file = s("image").flatMap { $0.split(separator: ",").last }.flatMap { Data(base64Encoded: String($0)) }
            .map { File(name: "element.png", mime: "image/png", data: $0) }
        picked(text + "\n\n", file)
        reply(c, 200, nil)
    }

    private func answer(_ c: NWConnection, _ method: String, _ body: Data) async {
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
                let r = try await call(name, m["params"] as? [String: Any] ?? [:])
                if let e = r["error"] { out["error"] = e } else { out["result"] = r["result"] ?? [String: Any]() }
                // Showing you a tab: Chrome brings the tab forward, and Chrome itself comes in front of other apps.
                if let p = m["params"] as? [String: Any], p["name"] as? String == "select_page",
                   (p["arguments"] as? [String: Any])?["bringToFront"] as? Bool == true, r["error"] == nil {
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
                let w = self.waiting
                self.waiting = [:]
                for c in w.values { c.resume(throwing: Conn.Failure("it stopped")) }
            }
        }
        try p.run()
        input = stdin.fileHandleForWriting
        let r = try await call("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "bit", "version": "1"]])
        hello = r["result"] as? [String: Any] ?? [:]
        let show = "To show the user something in Chrome, open or find the page, then call select_page with bringToFront: true; Chrome comes to the front on their Mac with that tab."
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
}
#endif
