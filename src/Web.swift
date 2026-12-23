import Foundation
import SwiftUI

/// Websites the Mac serves to itself (localhost and friends), opened on the phone as if it were the Mac:
/// the phone's browser asks for each page, script and image through the relay, and the Mac fetches it locally.
/// In the phone's browser they're on `bit-http://` (or `bit-https://`), so every relative link comes back here too.
enum Lan {
    static func local(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host) || host.hasSuffix(".localhost")
    }

    /// A localhost web address as the phone's browser loads it, and back.
    static func wrap(_ url: URL) -> URL {
        guard let s = url.scheme?.lowercased(), s == "http" || s == "https", local(url),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.scheme = "bit-" + s
        return c.url ?? url
    }

    static func unwrap(_ url: URL) -> URL {
        guard let s = url.scheme?.lowercased(), s.hasPrefix("bit-http"),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.scheme = String(s.dropFirst(4))
        return c.url ?? url
    }
}

#if os(macOS)
/// Fetches localhost for the phone. Cookies stay in this session's jar, so logins last while the host runs.
/// Redirects go back to the phone, so its browser ends up on the right address.
enum Fetcher {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 60
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// Headers that described the bytes as they came over the wire, not as they're handed on.
    private static let dropped: Set<String> = ["content-encoding", "content-length", "transfer-encoding", "connection", "keep-alive"]

    @MainActor static func load(_ id: String, _ method: String, _ address: String, _ headers: [String: String], _ body: Data,
                                _ emit: @escaping (Message) -> Void) {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), Lan.local(url) else {
            return emit(.page(id: id, status: -1, headers: ["reason": "Only this Mac's own sites open here"], data: Data(), last: true))
        }
        var r = URLRequest(url: url)
        r.httpMethod = method
        for (k, v) in headers where !dropped.contains(k.lowercased()) && k.lowercased() != "host" { r.setValue(v, forHTTPHeaderField: k) }
        if !body.isEmpty { r.httpBody = body }
        Task { @MainActor in
            do {
                let (whole, response) = try await session.data(for: r)
                let h = response as? HTTPURLResponse
                var out: [String: String] = [:]
                for (k, v) in h?.allHeaderFields ?? [:] {
                    if let k = k as? String, let v = v as? String, !dropped.contains(k.lowercased()) { out[k] = v }
                }
                var status = h?.statusCode ?? 200, data = whole
                if method != "HEAD" { (status, out, data) = Ranged.answer(status, out, whole, r.value(forHTTPHeaderField: "Range")) }
                var offset = 0
                repeat {
                    let end = min(offset + Desk.piece, data.count)
                    emit(.page(id: id, status: offset == 0 ? status : 0, headers: offset == 0 ? out : [:],
                               data: data.subdata(in: offset..<end), last: end >= data.count))
                    offset = end
                    if offset < data.count { try? await Task.sleep(for: .milliseconds(15)) }
                } while offset < data.count
            } catch {
                let reason = (error as? URLError)?.code == .cannotConnectToHost ? "Nothing is running at \(url.host() ?? "localhost"):\(url.port ?? 80) on the Mac" : error.localizedDescription
                emit(.page(id: id, status: -1, headers: ["reason": reason], data: Data(), last: true))
            }
        }
    }
}

/// Answers a request for part of a file, for sites whose server always sends it whole. WebKit plays audio and video
/// only when it can ask for parts, and Python's little web server, for one, can't give them.
enum Ranged {
    static func answer(_ status: Int, _ headers: [String: String], _ data: Data, _ range: String?) -> (Int, [String: String], Data) {
        var h = headers.filter { $0.key.lowercased() != "content-length" }
        guard status == 200, let range, let (from, to) = bounds(range, data.count) else {
            h["Content-Length"] = String(data.count)
            return (status, h, data)
        }
        let part = data.subdata(in: from..<to + 1)
        h["Content-Length"] = String(part.count)
        h["Content-Range"] = "bytes \(from)-\(to)/\(data.count)"
        h["Accept-Ranges"] = "bytes"
        return (206, h, part)
    }

    /// The first and last byte of a single range (`0-1`, `500-` or `-500`), or nil when it can't be met.
    static func bounds(_ range: String, _ count: Int) -> (Int, Int)? {
        guard count > 0, range.lowercased().hasPrefix("bytes="), !range.contains(",") else { return nil }
        let p = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard p.count == 2 else { return nil }
        if p[0].isEmpty { return Int(p[1]).flatMap { $0 > 0 ? (max(0, count - $0), count - 1) : nil } }
        guard let from = Int(p[0]), from >= 0, from < count else { return nil }
        let to = p[1].isEmpty ? count - 1 : min(Int(p[1]) ?? -1, count - 1)
        return to >= from ? (from, to) : nil
    }
}
#endif

#if os(iOS)
import WebKit

/// The phone's end: each request the browser makes goes to the Mac, and its answer streams back.
@MainActor
final class Tunnel {
    static let shared = Tunnel()
    typealias Out = AsyncThrowingStream<URLSchemeTaskResult, any Error>.Continuation

    private struct Load {
        var request: URLRequest
        let out: Out
        let page: Bool
        var hops = 0
        var answered = false
    }

    private var loads: [String: Load] = [:]

    struct Handler: URLSchemeHandler {
        func reply(for request: URLRequest) -> AsyncThrowingStream<URLSchemeTaskResult, any Error> {
            AsyncThrowingStream { out in
                let id = UUID().uuidString
                out.onTermination = { _ in Task { @MainActor in Tunnel.shared.loads[id] = nil } }
                Task { @MainActor in Tunnel.shared.start(id, request, out) }
            }
        }
    }

    private func start(_ id: String, _ request: URLRequest, _ out: Out) {
        // A page itself (rather than what it pulls in) is the one whose redirects the address bar has to follow.
        let page = request.mainDocumentURL == request.url || (request.value(forHTTPHeaderField: "Accept") ?? "").hasPrefix("text/html")
        loads[id] = Load(request: request, out: out, page: page)
        ask(id)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            if let l = loads[id], !l.answered { fail(id, "The Mac didn't answer") }
        }
    }

    private func ask(_ id: String) {
        guard let l = loads[id], let url = l.request.url else { return }
        var headers: [String: String] = [:]
        // The site should see its own address, not the phone's stand-in.
        for (k, v) in l.request.allHTTPHeaderFields ?? [:] { headers[k] = v.replacingOccurrences(of: "bit-http", with: "http") }
        let body = l.request.httpBody ?? l.request.httpBodyStream.map(Tunnel.drain) ?? Data()
        Store.shared.send(.web(id: id, method: l.request.httpMethod ?? "GET", url: Lan.unwrap(url).absoluteString, headers: headers, body: body))
    }

    private static func drain(_ s: InputStream) -> Data {
        s.open()
        defer { s.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while s.hasBytesAvailable {
            let n = s.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }

    func arrived(_ id: String, _ status: Int, _ headers: [String: String], _ data: Data, _ last: Bool) {
        guard var l = loads[id], let url = l.request.url else { return }
        if status == -1 { return fail(id, headers["reason"] ?? "It didn't load") }
        if !l.answered {
            if (300..<400).contains(status), let to = headers.first(where: { $0.key.lowercased() == "location" })?.value,
               let next = URL(string: to, relativeTo: Lan.unwrap(url))?.absoluteURL {
                return redirect(id, l, Lan.wrap(next), status)
            }
            l.answered = true
            loads[id] = l
            var h = headers
            for (k, v) in headers where k.lowercased() == "location" { h[k] = v.replacingOccurrences(of: "http://", with: "bit-http://") }
            if let r = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: h) { l.out.yield(.response(r)) }
        }
        if !data.isEmpty { l.out.yield(.data(data)) }
        if last {
            l.out.finish()
            loads[id] = nil
        }
    }

    /// A page that moved: the browser is sent there itself, so its address and relative links are right.
    /// Anything else is followed here, quietly.
    private func redirect(_ id: String, _ l: Load, _ to: URL, _ status: Int) {
        loads[id] = nil
        if l.page {
            let href = to.absoluteString.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            let html = "<meta http-equiv=\"refresh\" content=\"0;url=\(href)\">"
            if let r = HTTPURLResponse(url: l.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html; charset=utf-8"]) {
                l.out.yield(.response(r))
                l.out.yield(.data(Data(html.utf8)))
            }
            return l.out.finish()
        }
        guard l.hops < 10 else { return l.out.finish(throwing: URLError(.httpTooManyRedirects)) }
        var next = l
        next.request.url = to
        next.hops += 1
        if status != 307 && status != 308 { next.request.httpMethod = "GET"; next.request.httpBody = nil }
        let nid = UUID().uuidString
        loads[nid] = next
        ask(nid)
    }

    private func fail(_ id: String, _ reason: String) {
        guard let l = loads[id] else { return }
        loads[id] = nil
        if l.page && !l.answered, let url = l.request.url,
           let r = HTTPURLResponse(url: url, statusCode: 502, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html; charset=utf-8"]) {
            let text = reason.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            let html = """
            <meta name="viewport" content="width=device-width,initial-scale=1"><style>body{font:17px -apple-system;color:#888;\
            display:flex;height:90vh;align-items:center;justify-content:center;text-align:center;padding:24px}</style><p>\(text)</p>
            """
            l.out.yield(.response(r))
            l.out.yield(.data(Data(html.utf8)))
            return l.out.finish()
        }
        l.out.finish(throwing: URLError(.cannotLoadFromNetwork))
    }
}

/// Keeps links between the Mac's own sites in this browser; links elsewhere open in Safari.
private struct Decider: WebPage.NavigationDeciding {
    func decidePolicy(for action: WebPage.NavigationAction, preferences: inout WebPage.NavigationPreferences) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let s = url.scheme?.lowercased() else { return .allow }
        if s == "http" || s == "https" {
            if Lan.local(url) {
                Task { @MainActor in Localhost.open?(Lan.wrap(url)) }
            } else {
                await UIApplication.shared.open(url)
            }
            return .cancel
        }
        return .allow
    }
}

/// Sets light or dark on the sheet it sits in only; preferredColorScheme would change the whole app.
private struct Look: UIViewRepresentable {
    let dark: Bool
    final class Probe: UIView {
        var dark = false { didSet { apply() } }
        override func didMoveToWindow() { super.didMoveToWindow(); apply() }
        func apply() {
            var r: UIResponder? = self
            while let next = r?.next, !(r is UIViewController && (r as! UIViewController).presentingViewController != nil) { r = next }
            (r as? UIViewController)?.overrideUserInterfaceStyle = dark ? .dark : .light
        }
    }
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ v: Probe, context: Context) { v.dark = dark }
}

/// A localhost site from the Mac, in a sheet over the chat.
struct Localhost: View {
    let url: URL
    @State private var page: WebPage = {
        var c = WebPage.Configuration()
        c.urlSchemeHandlers[URLScheme("bit-http")!] = Tunnel.Handler()
        c.urlSchemeHandlers[URLScheme("bit-https")!] = Tunnel.Handler()
        return WebPage(configuration: c, navigationDecider: Decider())
    }()
    @State private var scheme: ColorScheme = .light
    @Environment(\.dismiss) private var dismiss

    /// How light the page's background is, 0 to 1; a page without one is white.
    private static let lightness = """
    const bg = e => getComputedStyle(e).backgroundColor;
    let c = bg(document.body);
    if (/^rgba\\(.*, 0\\)$|transparent/.test(c)) c = bg(document.documentElement);
    if (/^rgba\\(.*, 0\\)$|transparent/.test(c)) return 1;
    const [r, g, b] = c.match(/[\\d.]+/g).map(Number);
    return (0.299 * r + 0.587 * g + 0.114 * b) / 255;
    """

    /// Where a plain http://localhost link the page itself follows gets sent.
    @MainActor static var open: ((URL) -> Void)?

    var body: some View {
        NavigationStack {
            WebView(page)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(page.title.isEmpty ? (Lan.unwrap(page.url ?? url).host(percentEncoded: false) ?? "") : page.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("Back", systemImage: "chevron.left") {
                            if let item = page.backForwardList.backList.last { _ = page.load(item) }
                        }
                        .disabled(page.backForwardList.backList.isEmpty)
                        Button("Reload", systemImage: "arrow.clockwise") { _ = page.reload() }
                    }
                }
        }
        // The sheet takes the page's look, so its buttons don't vanish against it.
        .background(Look(dark: scheme == .dark))
        .onChange(of: page.isLoading) { _, loading in
            guard !loading else { return }
            Task {
                if let light = try? await page.callJavaScript(Localhost.lightness) as? Double { scheme = light < 0.5 ? .dark : .light }
            }
        }
        .onAppear {
            Localhost.open = { [page] u in _ = page.load(URLRequest(url: u)) }
            if page.url == nil { _ = page.load(URLRequest(url: Lan.wrap(url))) }
        }
        .onDisappear { Localhost.open = nil }
    }
}
#endif
