import Foundation
#if os(iOS)
import ActivityKit
import AppIntents
#endif

/// The Live Activity: one for all of Bit, on the Lock Screen and in the Dynamic Island. The Mac's host and the app
/// build the same state from the chats, so either can update it.
struct Live {
    /// How long a finished chat stays on it, and how long everything has to be quiet before it ends (a queued
    /// message starts the next turn right away).
    static let linger: TimeInterval = 900
    static let settle: TimeInterval = 8

    struct ContentState: Codable, Hashable {
        var rows: [Row]

        /// Waiting on you first, then working, then what finished and you haven't seen.
        init(_ metas: [Meta], now: Date = Date()) {
            let first = { (a: Meta, b: Meta) in (a.started ?? a.updated, a.id) < (b.started ?? b.updated, b.id) }
            let asking = metas.filter { $0.ask != nil }.sorted(by: first)
            let working = metas.filter { $0.ask == nil && $0.busy }.sorted(by: first)
            let done = metas.filter { m in
                guard m.ask == nil, !m.busy, let end = m.ended, now.timeIntervalSince(end) < Live.linger else { return false }
                return m.read.map { $0 < end } ?? true
            }.sorted { $0.ended! > $1.ended! }
            rows = (asking + working + done).prefix(3).map(Row.init)
        }

        var busy: Bool { rows.contains { $0.state == .asking || $0.state == .working } }
        /// What the whole thing shows when there's room for one mark.
        var state: Row.State { rows.first?.state ?? .done }
        /// The question on top, when it can be answered right there.
        var question: Row? { rows.first.flatMap { $0.choices.isEmpty ? nil : $0 } }
        var agents: [Agent] {
            if state == .asking { return rows.first.map { [$0.agent] } ?? [] }
            return rows.reduce(into: []) { if !$0.contains($1.agent) { $0.append($1.agent) } }
        }
    }

    struct Row: Codable, Hashable, Identifiable {
        enum State: String, Codable { case asking, working, done, failed }
        var id: String
        var agent: Agent
        var title: String
        var state: State
        /// The question, or how it ended.
        var line: String?
        var ask: String?
        var choices: [Choice] = []

        init(_ m: Meta) {
            id = m.id
            agent = m.agent
            title = String(m.title.prefix(60))
            state = m.ask != nil ? .asking : m.busy ? .working : m.failed == true ? .failed : .done
            if let a = m.ask {
                ask = a.id
                line = String((a.message.isEmpty ? a.fields.first?.title ?? "Needs your input" : a.message).prefix(140))
                choices = Choice.of(a)
            } else if !m.busy {
                line = m.result.map { String($0.prefix(100)) }
            }
        }

        /// Opens the chat.
        var url: URL { URL(string: "bit://chat/" + (id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))! }
    }

    /// An answer that's one tap.
    struct Choice: Codable, Hashable {
        var title: String
        var accept = true
        var key: String?
        var value: String?

        /// Allow or deny, or a single question with up to three options. Anything else is answered in the chat.
        static func of(_ a: Ask) -> [Choice] {
            guard a.url == nil else { return [] }
            if a.fields.isEmpty { return [Choice(title: "Deny", accept: false), Choice(title: "Allow")] }
            guard let f = a.fields.first(where: { $0.kind == .one }), (1...3).contains(f.options.count),
                  // The other fields may only be this question's own "other answer".
                  a.fields.allSatisfy({ $0.key == f.key || ($0.kind == .text && [f.key + "_note", f.key + "_custom", f.key + "_other"].contains($0.key)) }) else { return [] }
            return f.options.map { Choice(title: String($0.title.prefix(40)), key: f.key, value: $0.value) }
        }
    }

    /// The chat a `bit://chat/…` link opens.
    static func chat(_ url: URL) -> String? {
        guard url.scheme == "bit", url.host() == "chat" else { return nil }
        return String(url.path(percentEncoded: false).dropFirst())
    }
}

#if os(iOS)
extension Live: ActivityAttributes {
    /// Set by the app: iOS runs the intent in the app's process, in the background, never in the widget's.
    @MainActor static var answer: (_ session: String, _ ask: String, _ choice: Choice) async -> Void = { _, _, _ in }
}

/// A button on the Live Activity: answers the agent's question without opening Bit.
struct AnswerIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer"
    static let isDiscoverable = false
    /// An answer can let an agent act on the Mac, so a locked iPhone asks for Face ID first.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Chat") var session: String
    @Parameter(title: "Question") var ask: String
    @Parameter(title: "Accept") var accept: Bool
    @Parameter(title: "Field") var key: String?
    @Parameter(title: "Value") var value: String?

    init() {}

    init(_ row: Live.Row, _ choice: Live.Choice) {
        session = row.id
        ask = row.ask ?? ""
        accept = choice.accept
        key = choice.key
        value = choice.value
    }

    func perform() async throws -> some IntentResult {
        await Live.answer(session, ask, Live.Choice(title: "", accept: accept, key: key, value: value))
        return .result()
    }
}
#endif
