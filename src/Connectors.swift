#if os(macOS)
import CryptoKit
import Foundation
import Network

/// Remote MCP servers (your own, Slack, Gmail…) for every session, whichever agent. The host signs in to each
/// once with OAuth, keeps the tokens, and serves each server to the agents on 127.0.0.1 with a fresh token added,
/// so no agent signs in or holds a token itself. Which servers: `mcp.json` in Application Support/Bit (see SETUP.md).
@MainActor
final class Connectors {
    static let shared = Connectors()
    static let port: UInt16 = 47825
    static let callback = "http://127.0.0.1:\(port)/callback"

    struct Server: Decodable {
        var url: String
        /// An OAuth client of your own, for servers that don't let apps register themselves (Slack, Google).
        var client: String?
        var secret: String?
        /// Space-separated; by default everything the server offers.
        var scopes: String?
        /// The agents that get it; all of them when left out.
        var agents: [Agent]?
    }

    /// What the host keeps for a server once you've signed in.
    private struct Grant: Codable {
        var client: String
        var secret: String?
        var token: String
        var refresh: String?
        var expires: Date?
        var tokenURL: String
        var resource: String?
    }

    /// A sign-in waiting for the browser to come back to `/callback`.
    private struct Pending {
        var name: String, verifier: String, client: String, secret: String?, tokenURL: String, resource: String?
    }

    private var listener: NWListener?
    private var grants: [String: Grant] = [:]
    private var pending: [String: Pending] = [:]
    private var refreshing: [String: Task<String, Error>] = [:]
    /// When the host last opened the browser to sign in to each server, so it doesn't keep doing it.
    private var asked: [String: Date] = [:]
    /// Why the last sign-in to a server failed, to tell the agent.
    private var failures: [String: String] = [:]

    private static var folder: URL { Adapters.folder }
    private static var configURL: URL { folder.appending(path: "mcp.json") }
    private static func grantURL(_ name: String) -> URL { folder.appending(path: "grants/\(name).json") }

    /// Read each time, so an edit takes effect without restarting the host.
    var config: [String: Server] {
        (try? Data(contentsOf: Connectors.configURL)).flatMap { try? JSONDecoder().decode([String: Server].self, from: $0) } ?? [:]
    }

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Connectors.port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c) } }
        l.start(queue: .main)
        listener = l
    }

    /// The ACP `mcpServers` entries for one agent's sessions.
    func servers(for agent: Agent) -> [[String: Any]] {
        config.filter { $0.value.agents?.contains(agent) ?? true }.keys.sorted().map { name in
            ["type": "http", "name": name, "url": "http://127.0.0.1:\(Connectors.port)/" + (name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name),
             "headers": [Any]()]
        }
    }

    /// Changes when a server is added, removed, moved or signed in to, so sessions reload to pick it up.
    func fingerprint(_ agent: Agent) -> String {
        let config = config
        return servers(for: agent).compactMap { $0["name"] as? String }
            .map { "\($0)=\(config[$0]?.url ?? "")\(grant($0) != nil ? "+" : "-")" }.joined(separator: ",")
    }

    // MARK: HTTP

    private struct Request {
        var method: String, path: String, headers: [String: String], body: Data
    }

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
                    let lines = String(decoding: buf[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                    let first = lines.first?.split(separator: " ") ?? []
                    var headers: [String: String] = [:]
                    for l in lines.dropFirst() {
                        let p = l.split(separator: ":", maxSplits: 1)
                        if p.count == 2 { headers[p[0].lowercased()] = p[1].trimmingCharacters(in: .whitespaces) }
                    }
                    let length = Int(headers["content-length"] ?? "") ?? 0
                    let body = buf[end.upperBound...]
                    if body.count >= length {
                        let r = Request(method: first.first.map(String.init) ?? "", path: first.count > 1 ? String(first[1]) : "",
                                        headers: headers, body: Data(body.prefix(length)))
                        let (status, head, out) = await self.answer(r)
                        self.reply(c, status, head, out)
                        return
                    }
                }
                if done || error != nil { c.cancel(); return }
                self.read(c, buf)
            }
        }
    }

    private func answer(_ r: Request) async -> (Int, [String: String], Data?) {
        let url = URLComponents(string: "http://127.0.0.1" + r.path)
        let path = url?.path ?? ""
        if path == "/callback" { return await finish(url?.queryItems ?? []) }
        // Bit's own server, for the session named in the path (see Tools.swift).
        if let session = Tools.session(path) {
            guard r.method == "POST" else { return (r.method == "DELETE" ? 200 : 405, [:], nil) }
            guard let out = await Tools.answer(Host.shared?.chat(session) ?? session, r.body) else { return (202, [:], nil) }
            return (200, ["Content-Type": "application/json"], out)
        }
        let name = String(path.dropFirst()).removingPercentEncoding ?? ""
        guard let server = config[name] else { return (404, [:], nil) }
        // No standing stream from the server: Bit passes on requests and their answers only.
        guard r.method == "POST" || r.method == "DELETE" else { return (405, [:], nil) }
        do {
            return try await forward(name, server, r)
        } catch {
            guard r.method == "POST", let m = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any], let id = m["id"] else {
                return (r.method == "POST" ? 202 : 200, [:], nil)
            }
            let out: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "\(name): \(error.localizedDescription)"]]
            return (200, ["Content-Type": "application/json"], try? JSONSerialization.data(withJSONObject: out))
        }
    }

    /// Sends a session's request on to the server with your token, renewing the token once if the server refuses it.
    private func forward(_ name: String, _ server: Server, _ r: Request) async throws -> (Int, [String: String], Data?) {
        guard let url = URL(string: server.url) else { throw Conn.Failure("its url in mcp.json isn't valid") }
        for renew in [false, true] {
            var q = URLRequest(url: url)
            q.httpMethod = r.method
            q.httpBody = r.body.isEmpty ? nil : r.body
            q.timeoutInterval = 600
            for h in ["content-type", "accept", "mcp-session-id", "mcp-protocol-version", "last-event-id"] {
                if let v = r.headers[h] { q.setValue(v, forHTTPHeaderField: h) }
            }
            q.setValue("Bearer \(try await token(name, server, renew: renew))", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: q)
            guard let h = response as? HTTPURLResponse else { throw Conn.Failure("no answer") }
            if h.statusCode == 401 { continue }
            var head: [String: String] = [:]
            for k in ["Content-Type", "Mcp-Session-Id"] { if let v = h.value(forHTTPHeaderField: k) { head[k] = v } }
            return (h.statusCode, head, data)
        }
        forget(name)
        signIn(name, server)
        throw Conn.Failure(prompt(name))
    }

    private func reply(_ c: NWConnection, _ status: Int, _ headers: [String: String], _ body: Data?) {
        let text = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        var head = "HTTP/1.1 \(status) \(text)\r\nConnection: close\r\nContent-Length: \(body?.count ?? 0)\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        var data = Data((head + "\r\n").utf8)
        if let body { data.append(body) }
        c.send(content: data, completion: .contentProcessed { _ in c.cancel() })
    }

    private func page(_ status: Int, _ text: String) -> (Int, [String: String], Data?) {
        let html = "<!doctype html><meta charset=utf-8><title>Bit</title><body style=\"font:16px -apple-system;margin:4em auto;max-width:32em\">\(text)</body>"
        return (status, ["Content-Type": "text/html; charset=utf-8"], Data(html.utf8))
    }

    // MARK: Tokens

    private func grant(_ name: String) -> Grant? {
        if let g = grants[name] { return g }
        let g = (try? Data(contentsOf: Connectors.grantURL(name))).flatMap { try? JSONDecoder().decode(Grant.self, from: $0) }
        grants[name] = g
        return g
    }

    private func save(_ name: String, _ g: Grant) {
        grants[name] = g
        let url = Connectors.grantURL(name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(g) else { return }
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    private func forget(_ name: String) {
        grants[name] = nil
        try? FileManager.default.removeItem(at: Connectors.grantURL(name))
    }

    private func prompt(_ name: String) -> String {
        if let f = failures[name] { return "Bit couldn't sign in to \(name): \(f)" }
        return "Bit isn't signed in to \(name) yet and opened a browser on the user's Mac to sign in. Ask the user to finish signing in there; this session gets \(name)'s tools with their next message."
    }

    private func token(_ name: String, _ server: Server, renew: Bool) async throws -> String {
        guard let g = grant(name) else {
            signIn(name, server)
            throw Conn.Failure(prompt(name))
        }
        if !renew, g.expires.map({ $0 > .now + 60 }) ?? true { return g.token }
        if let t = refreshing[name] { return try await t.value }
        let t = Task { try await refresh(name, g) }
        refreshing[name] = t
        defer { refreshing[name] = nil }
        do { return try await t.value } catch {
            forget(name)
            signIn(name, server)
            throw Conn.Failure(prompt(name))
        }
    }

    private func refresh(_ name: String, _ g: Grant) async throws -> String {
        guard let refresh = g.refresh else { throw Conn.Failure("no refresh token") }
        let t = try Connectors.tokens(try await Connectors.post(g.tokenURL, [
            "grant_type": "refresh_token", "refresh_token": refresh, "client_id": g.client, "client_secret": g.secret, "resource": g.resource,
        ]))
        var n = g
        n.token = t.token
        n.refresh = t.refresh ?? g.refresh
        n.expires = t.expires
        save(name, n)
        return n.token
    }

    /// A token endpoint's answer. Slack puts your user token under `authed_user`.
    private static func tokens(_ d: [String: Any]) throws -> (token: String, refresh: String?, expires: Date?) {
        let t = (d["authed_user"] as? [String: Any]).flatMap { $0["access_token"] != nil ? $0 : nil } ?? d
        guard let token = t["access_token"] as? String else {
            throw Conn.Failure(d["error_description"] as? String ?? d["error"] as? String ?? "the server gave no token")
        }
        return (token, t["refresh_token"] as? String, (t["expires_in"] as? NSNumber).map { Date.now + $0.doubleValue })
    }

    // MARK: Signing in

    /// Opens the browser to sign in to a server, at most once every ten minutes while you haven't.
    private func signIn(_ name: String, _ server: Server) {
        if let t = asked[name], t > .now - 600 { return }
        asked[name] = .now
        failures[name] = nil
        Task {
            do { try await authorize(name, server) } catch { failures[name] = error.localizedDescription }
        }
    }

    /// OAuth as MCP servers do it: find the server's authorization server, register Bit with it (or use your
    /// own client from mcp.json), then send you to sign in with PKCE.
    private func authorize(_ name: String, _ server: Server) async throws {
        guard let url = URL(string: server.url) else { throw Conn.Failure("its url in mcp.json isn't valid") }
        let meta = await Connectors.protected(url) ?? [:]
        let issuer = (meta["authorization_servers"] as? [String])?.first ?? "\(url.scheme ?? "https")://\(url.host() ?? "")"
        guard let auth = await Connectors.authServer(issuer),
              let authorize = auth["authorization_endpoint"] as? String, let tokenURL = auth["token_endpoint"] as? String
        else { throw Conn.Failure("couldn't find where to sign in") }
        var client = server.client, secret = server.secret
        if client == nil {
            guard let reg = auth["registration_endpoint"] as? String else {
                throw Conn.Failure("it needs an OAuth client of your own; add its \"client\" and \"secret\" to Bit's mcp.json (see SETUP.md)")
            }
            let r = try await Connectors.json(reg, ["client_name": "Bit", "redirect_uris": [Connectors.callback], "grant_types": ["authorization_code", "refresh_token"],
                                                    "response_types": ["code"], "token_endpoint_auth_method": "none"])
            guard let id = r["client_id"] as? String else { throw Conn.Failure("it wouldn't register Bit") }
            client = id
            secret = r["client_secret"] as? String
        }
        let verifier = Connectors.random(), state = Connectors.random()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        // Google turns away the resource indicator other servers want, and only gives a refresh token when asked.
        let google = URL(string: authorize)?.host() == "accounts.google.com"
        let resource = google ? nil : meta["resource"] as? String ?? server.url
        var c = URLComponents(string: authorize)
        var items = c?.queryItems ?? []
        items += [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: client),
                  URLQueryItem(name: "redirect_uri", value: Connectors.callback), URLQueryItem(name: "state", value: state),
                  URLQueryItem(name: "code_challenge", value: challenge), URLQueryItem(name: "code_challenge_method", value: "S256")]
        if let scope = server.scopes ?? (meta["scopes_supported"] as? [String])?.joined(separator: " ") { items.append(URLQueryItem(name: "scope", value: scope)) }
        if let resource { items.append(URLQueryItem(name: "resource", value: resource)) }
        if google { items += [URLQueryItem(name: "access_type", value: "offline"), URLQueryItem(name: "prompt", value: "consent")] }
        c?.queryItems = items
        guard let link = c?.url else { throw Conn.Failure("couldn't make the sign-in link") }
        pending[state] = Pending(name: name, verifier: verifier, client: client!, secret: secret, tokenURL: tokenURL, resource: resource)
        // `open`, not NSWorkspace: AppKit would make the headless host show up in the Dock.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [link.absoluteString]
        try p.run()
    }

    /// The browser coming back from signing in.
    private func finish(_ query: [URLQueryItem]) async -> (Int, [String: String], Data?) {
        func value(_ k: String) -> String? { query.first { $0.name == k }?.value }
        guard let state = value("state"), let p = pending.removeValue(forKey: state) else {
            return page(400, "This sign-in has expired. Ask an agent to use the server again and Bit will open a new one.")
        }
        do {
            guard let code = value("code") else { throw Conn.Failure(value("error_description") ?? value("error") ?? "you didn't allow it") }
            let t = try Connectors.tokens(try await Connectors.post(p.tokenURL, [
                "grant_type": "authorization_code", "code": code, "redirect_uri": Connectors.callback, "client_id": p.client,
                "client_secret": p.secret, "code_verifier": p.verifier, "resource": p.resource,
            ]))
            save(p.name, Grant(client: p.client, secret: p.secret, token: t.token, refresh: t.refresh, expires: t.expires, tokenURL: p.tokenURL, resource: p.resource))
            failures[p.name] = nil
            asked[p.name] = nil
            return page(200, "Bit is signed in to <b>\(p.name)</b>. You can close this tab; your agents get it with their next message.")
        } catch {
            failures[p.name] = error.localizedDescription
            return page(400, "Bit couldn't sign in to <b>\(p.name)</b>: \(error.localizedDescription)")
        }
    }

    // MARK: Discovery

    /// The server's protected-resource metadata, which names its authorization server.
    private static func protected(_ url: URL) async -> [String: Any]? {
        let origin = "\(url.scheme ?? "https")://\(url.host() ?? "")" + (url.port.map { ":\($0)" } ?? "")
        let path = url.path() == "/" ? "" : url.path()
        for u in ["\(origin)/.well-known/oauth-protected-resource\(path)", "\(origin)/.well-known/oauth-protected-resource"] {
            if let d = await get(u), d["authorization_servers"] != nil { return d }
        }
        return nil
    }

    private static func authServer(_ issuer: String) async -> [String: Any]? {
        let issuer = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        guard let u = URL(string: issuer) else { return nil }
        let origin = "\(u.scheme ?? "https")://\(u.host() ?? "")" + (u.port.map { ":\($0)" } ?? "")
        let path = u.path() == "/" ? "" : u.path()
        for c in ["\(origin)/.well-known/oauth-authorization-server\(path)", "\(origin)/.well-known/openid-configuration\(path)",
                  "\(issuer)/.well-known/openid-configuration"] {
            if let d = await get(c), d["authorization_endpoint"] != nil { return d }
        }
        return nil
    }

    private static func get(_ url: String) async -> [String: Any]? {
        guard let u = URL(string: url), let (data, r) = try? await URLSession.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func json(_ url: String, _ body: [String: Any]) async throws -> [String: Any] {
        guard let u = URL(string: url) else { throw Conn.Failure("bad url \(url)") }
        var q = URLRequest(url: u)
        q.httpMethod = "POST"
        q.setValue("application/json", forHTTPHeaderField: "Content-Type")
        q.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: q)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private static func post(_ url: String, _ form: [String: String?]) async throws -> [String: Any] {
        guard let u = URL(string: url) else { throw Conn.Failure("bad url \(url)") }
        var q = URLRequest(url: u)
        q.httpMethod = "POST"
        q.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        q.setValue("application/json", forHTTPHeaderField: "Accept")
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        q.httpBody = Data(form.compactMap { k, v in v.map { "\(k)=\($0.addingPercentEncoding(withAllowedCharacters: safe) ?? $0)" } }.joined(separator: "&").utf8)
        let (data, _) = try await URLSession.shared.data(for: q)
        guard let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Conn.Failure("the token endpoint's answer wasn't JSON") }
        return d
    }

    private static func random() -> String {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
#endif
