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
    /// Tabs linked to the session that opened or used them, by Chrome's page id. Each gets a Comment button,
    /// and what you write there goes to that session.
    private var links: [Int: String] = [:]
    private var polling: Task<Void, Never>?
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
                        await self.answer(c, method, session, Data(body.prefix(length)))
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
                    await link(session, p["name"] as? String ?? "", p["arguments"] as? [String: Any] ?? [:], r)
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
        let show = "To show the user something in Chrome, open or find the page, then call select_page with bringToFront: true; Chrome comes to the front on their Mac with that tab. Pages you open get a Comment button: the user can pick an element and write feedback, which reaches you as a message with the element and a screenshot. Open pages as tabs in the user's own window; use new_page's isolatedContext only when you need separate cookies or logins, since each one is a new incognito window. When you're done with a page you opened, do one of two things: if it shows the user something they should see, leave it open and bring it to the front with select_page (bringToFront: true), and tell them; otherwise close it with close_page. Tabs you bring to the front stay open for the user; Bit closes the others an hour after you last used them."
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

    // MARK: Comments from your tabs

    /// After a session opens, navigates or picks a tab (or names one), that tab is the session's.
    private func link(_ session: String, _ tool: String, _ args: [String: Any], _ r: [String: Any]) async {
        var page = args["pageId"] as? Int
        if page == nil, ["new_page", "navigate_page", "select_page"].contains(tool) {
            page = Chrome.selected(r)
            if page == nil, let l = try? await call("tools/call", ["name": "list_pages", "arguments": [String: Any]()]) {
                page = Chrome.selected(l)
            }
        }
        guard let page else { return }
        if tool == "new_page" { opened[page] = (session, .now) } else if opened[page] != nil { opened[page]!.used = .now }
        sweep()
        guard links[page] != session else { return }
        links[page] = session
        poll()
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
                    links[page] = nil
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

    /// Several times a second, each linked tab: make sure the button is there (a reload removes it) and collect comments.
    private func poll() {
        guard polling == nil else { return }
        polling = Task {
            while !links.isEmpty {
                for (page, session) in links { await check(page, session) }
                try? await Task.sleep(for: .milliseconds(400))
            }
            polling = nil
        }
    }

    private func check(_ page: Int, _ session: String) async {
        guard let title = Host.shared?.title(session) else { links[page] = nil; return }
        // Usually just collect (a few bytes); the whole script only when the button isn't there yet.
        var r = try? await call("tools/call", ["name": "evaluate_script", "arguments": ["pageId": page, "waitForStableDom": false,
            "function": "() => window.__bit?.host?.isConnected && window.__bit.v === \(Chrome.version) ? window.__bit.out.splice(0) : null"]])
        if r != nil, Chrome.text(r!).contains("```json\nnull\n```") { r = nil }
        if r == nil { r = await inject(page, title) }
        guard let r else { return }
        let text = Chrome.text(r)
        if (r["result"] as? [String: Any])?["isError"] as? Bool == true {
            if text.contains("No page") { links[page] = nil }
            return
        }
        guard let a = text.range(of: "```json\n"), let b = text.range(of: "\n```", range: a.upperBound..<text.endIndex),
              let list = try? JSONSerialization.jsonObject(with: Data(text[a.upperBound..<b.lowerBound].utf8)) as? [[String: Any]] else { return }
        for c in list { await deliver(page, session, c) }
    }

    private func inject(_ page: Int, _ title: String) async -> [String: Any]? {
        let label = (try? JSONSerialization.data(withJSONObject: [title], options: .fragmentsAllowed)).map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
        let js = Chrome.script.replacingOccurrences(of: "LABEL", with: "\(label)[0]").replacingOccurrences(of: "VERSION", with: "\(Chrome.version)")
        return try? await call("tools/call", ["name": "evaluate_script", "arguments": ["pageId": page, "function": js]])
    }

    /// A comment goes to the session as a message: your words, the element, and a screenshot with it outlined.
    private func deliver(_ page: Int, _ session: String, _ c: [String: Any]) async {
        let shot = try? await call("tools/call", ["name": "take_screenshot", "arguments": ["pageId": page, "format": "jpeg", "quality": 80]])
        _ = try? await call("tools/call", ["name": "evaluate_script", "arguments": ["pageId": page, "function": "() => { window.__bit?.done?.(); return true }"]])
        var files: [File] = []
        if let content = (shot?["result"] as? [String: Any])?["content"] as? [[String: Any]],
           let b64 = content.first(where: { $0["type"] as? String == "image" })?["data"] as? String, let data = Data(base64Encoded: b64) {
            files.append(File(name: "page.jpg", mime: "image/jpeg", data: data))
        }
        let s = { (k: String) in c[k] as? String ?? "" }
        let text = """
        \(s("text"))

        On \(s("title")) (\(s("url"))), Chrome page \(page): the \(s("about")) outlined in the screenshot, `\(s("selector"))`.
        """
        Host.shared?.handle(.send(id: session, text: text, files: files))
    }

    /// Runs in the tab: a Comment button (in its own shadow DOM, so the page's styles don't reach it), an element
    /// picker and a text box. Sent comments wait in `window.__bit.out` until the host collects them.
    /// Changes whenever the script does, so a tab with an older button gets the new one.
    private static let version = script.utf8.reduce(5381) { ($0 &* 33 &+ Int($1)) & 0xFFFFFFF }

    private static let script = #"""
    () => {
      let b = window.__bit;
      if (!b || !b.host.isConnected || b.v !== VERSION) {
        b?.host?.remove();
        b = window.__bit = { out: b?.out ?? [], label: '', v: VERSION };
        const host = b.host = document.createElement('div');
        host.style.cssText = 'all:initial;position:fixed;z-index:2147483647;right:16px;bottom:16px';
        const root = host.attachShadow({ mode: 'open' });
        root.innerHTML = `<style>
          *{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif}
          button{font-size:13px;font-weight:500;color:#fff;background:#3a3a3c;border:0;border-radius:18px;height:36px;padding:0 16px;box-shadow:0 2px 12px rgba(0,0,0,.25);cursor:pointer}
          button.on{background:#ff6333}
          button{display:flex;align-items:center;gap:7px}
          svg{width:15px;height:15px;flex:none}
          .box{position:fixed;width:300px;box-sizing:border-box;background:#3a3a3c;border-radius:12px;padding:10px 12px;box-shadow:0 8px 28px rgba(0,0,0,.3);display:none}
          textarea{all:unset;display:block;box-sizing:border-box;width:100%;min-height:54px;font-size:13px;line-height:1.4;color:#fff;white-space:pre-wrap}
          textarea::placeholder{color:#8e8e93}
          .ring{position:fixed;pointer-events:none;box-sizing:border-box;border:2px solid #3a3a3c;border-radius:8px;display:none;transition:left .08s,top .08s,width .08s,height .08s}
        </style><div class=ring></div><div class=box><textarea placeholder="What should change?"></textarea></div><button><svg viewBox="0 0 106.96 108.89"><path fill="currentColor" d="M51.11.04c72.27-2.420,75.02,105.84,4.570,108.79C-15.99,111.83-19.5,2.41,51.11.04ZM49.53,4.77C32.75,5.39,12.77,23.49,6.89,38.58c-8.830,22.670,4.370,35.010,26.620,25.810,16.760-6.930,36.610-29.340,32.530-48.720-1.480-7.040-9.680-11.160-16.510-10.910ZM82.91,41.39c-13.910,1.750-29.260,14.910-36.260,26.600-15.460,25.830-1.100,45.710,26.920,30.880,13.370-7.080,28.180-24.350,29.350-39.900.94-12.580-8.030-19.090-20-17.590Z"/></svg><span>Comment</span></button>`;
        const ring = root.querySelector('.ring'), box = root.querySelector('.box'), area = root.querySelector('textarea'), button = root.querySelector('button'), label = button.querySelector('span');
        let picking = false, el = null, hover = null, up = 0;
        // ↑ and ↓, while picking and while typing, grow the pick to the containing element and back.
        const lift = (e, n) => { for (let i = 0; i < n && e.parentElement && e.parentElement !== document.documentElement; i++) e = e.parentElement; return e; };
        const target = () => hover && lift(hover, up);
        const place = (e) => {
          if (!e) { ring.style.display = 'none'; return; }
          const r = e.getBoundingClientRect();
          Object.assign(ring.style, { display: 'block', left: r.left - 3 + 'px', top: r.top - 3 + 'px', width: r.width + 6 + 'px', height: r.height + 6 + 'px' });
        };
        const ours = (e) => e.composedPath().includes(host);
        const stop = () => { picking = false; button.classList.remove('on'); label.textContent = 'Comment'; };
        const reset = () => { stop(); el = null; hover = null; up = 0; b.kids = []; box.style.display = 'none'; area.value = ''; place(null); };
        // From Enter until the host's screenshot (well under a second) the page holds still, so it shows what you meant.
        let sending = false;
        b.done = () => {
          if (!sending) return;
          sending = false; label.textContent = 'Comment';
          if (!el && box.style.display === 'none') place(null);
        };
        for (const t of ['keydown', 'keyup', 'pointerdown', 'mousedown', 'click', 'wheel'])
          addEventListener(t, (e) => { if (sending) { e.preventDefault(); e.stopImmediatePropagation(); } }, { capture: true, passive: false });
        const selector = (e) => {
          const parts = [];
          for (; e && e.nodeType === 1 && parts.length < 5; e = e.parentElement) {
            if (e.id) { parts.unshift('#' + CSS.escape(e.id)); break; }
            let s = e.localName, i = 1;
            for (let p = e.previousElementSibling; p; p = p.previousElementSibling) if (p.localName === e.localName) i++;
            if (i > 1 || (e.nextElementSibling && [...e.parentElement.children].some(c => c !== e && c.localName === e.localName))) s += ':nth-of-type(' + i + ')';
            parts.unshift(s);
          }
          return parts.join(' > ');
        };
        // A few words for the element, like `button "Save changes"`, instead of its HTML.
        const about = (e) => {
          const label = (e.getAttribute('aria-label') || e.getAttribute('alt') || e.getAttribute('placeholder') || e.innerText || e.value || '').trim().replace(/\s+/g, ' ');
          return e.localName + (label ? ' "' + (label.length > 80 ? label.slice(0, 80) + '…' : label) + '"' : '');
        };
        button.addEventListener('click', () => {
          if (sending) return;
          if (picking || el) return reset();
          picking = true; button.classList.add('on'); label.textContent = 'Pick an element';
        });
        document.addEventListener('mousemove', (e) => {
          if (!picking || ours(e)) return;
          if (e.target !== hover) { hover = e.target; up = 0; }
          place(target());
        }, true);
        document.addEventListener('keydown', (e) => {
          if (!picking || !hover) return;
          if (e.key === 'Escape') { e.preventDefault(); return reset(); }
          if (e.key !== 'ArrowUp' && e.key !== 'ArrowDown') return;
          e.preventDefault(); e.stopPropagation();
          if (e.key === 'ArrowUp' && lift(hover, up + 1) !== lift(hover, up)) up++;
          if (e.key === 'ArrowDown' && up > 0) up--;
          place(target());
        }, true);
        // While picking, the press that picks doesn't reach the page either.
        for (const t of ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'dblclick', 'touchstart', 'touchend'])
          document.addEventListener(t, (e) => { if (picking && !ours(e)) { e.preventDefault(); e.stopImmediatePropagation(); } }, true);
        document.addEventListener('click', (e) => {
          if (!picking || ours(e)) return;
          e.preventDefault(); e.stopPropagation();
          el = target() || e.target; b.kids = []; stop(); place(el);
          const r = el.getBoundingClientRect();
          const top = r.bottom + 8 + 110 < innerHeight ? r.bottom + 8 : Math.max(8, r.top - 118);
          Object.assign(box.style, { display: 'block', left: Math.min(Math.max(8, r.left), innerWidth - 308) + 'px', top: top + 'px' });
          area.focus();
        }, true);
        addEventListener('scroll', () => { if (el) place(el); }, true);
        area.addEventListener('keydown', (e) => {
          e.stopPropagation();
          if (e.key === 'Escape') return reset();
          if (e.key === 'ArrowUp' || e.key === 'ArrowDown') {
            e.preventDefault();
            if (e.key === 'ArrowUp' && lift(el, 1) !== el) { (b.kids ||= []).push(el); el = lift(el, 1); }
            else if (e.key === 'ArrowDown' && b.kids?.length) el = b.kids.pop();
            return place(el);
          }
          if (e.key !== 'Enter' || e.shiftKey || e.isComposing) return;
          e.preventDefault();
          const text = area.value.trim();
          if (!text || !el) return;
          b.out.push({ text, selector: selector(el), about: about(el), url: location.href, title: document.title });
          const sent = el;
          box.style.display = 'none'; area.value = ''; el = null;
          place(sent);
          label.textContent = 'Sending…'; sending = true;
          setTimeout(b.done, 3000);
        });
        for (const t of ['keyup', 'keypress']) area.addEventListener(t, (e) => e.stopPropagation());
        // Clicks and keys on the button and the box are ours; the page never sees them.
        for (const t of ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'click', 'dblclick', 'touchstart', 'touchend', 'keydown', 'keyup', 'keypress', 'wheel'])
          host.addEventListener(t, (e) => e.stopPropagation());
        document.documentElement.appendChild(host);
      }
      b.label = LABEL;
      const out = b.out; b.out = [];
      return out;
    }
    """#
}
#endif
