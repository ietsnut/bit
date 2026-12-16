#if os(macOS)
import Foundation

/// A phone call with the orchestrator. GPT-Live holds the conversation on OpenAI; when there's work to do it hands it
/// to a backend model whose tools Bit runs here, so it sees and drives every session. The key never leaves this Mac:
/// the phone or the window sends microphone audio up and plays the voice that comes back. Calls only start when you
/// place one; it opens with a rundown of what's new and tells you about anything that finishes while you're on.
@MainActor
final class Call {
    var emit: (Message) -> Void = { _ in }
    private(set) var state: String?
    private let tool: (String, [String: Any]) async -> String
    /// What's unread, waiting on you, or working, as of now.
    private let rundown: () -> String
    private var socket: URLSessionWebSocketTask?
    private var generation = 0
    private var handled: Set<String> = []

    init(tool: @escaping (String, [String: Any]) async -> String, rundown: @escaping () -> String) {
        self.tool = tool
        self.rundown = rundown
    }

    /// `~/Library/Application Support/Bit/openai` holds an OpenAI API key with GPT-Live access.
    private static var key: String? {
        (try? String(contentsOf: Adapters.folder.appending(path: "openai"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Creates the call with OpenAI from the device's WebRTC offer, hands the answer back, then joins the call from
    /// here on a side connection to run the tools. Audio goes straight between the device and OpenAI.
    func start(_ offer: String) {
        guard state == nil else { return set(state) }
        guard let key = Call.key else { return set(nil) }
        generation += 1
        let g = generation
        handled = []
        set("connecting")
        log("start")
        // GPT-Live speaks first only when told to in the session's opening input.
        let now = rundown()
        let opening = now.isEmpty
            ? "The user just called you. Greet them now in English in a few words, say nothing new happened, then pause and listen."
            : "The user just called you. Greet them now in English in a few words and give a quick spoken rundown of what's new, most important first (questions waiting on them, then finished work, then what's still running), in a few sentences, then ask what they want to do and pause to listen. Here's the state:\n" + now
        var session = Call.session
        session["input"] = [["type": "message", "role": "developer", "content": [["type": "input_text", "text": opening]]]]
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/live/sessions")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["session": session, "transport": ["type": "webrtc", "sdp": offer]])
        Task {
            let result = try? await URLSession.shared.data(for: req)
            guard g == generation else { return }
            let json = result.flatMap { try? JSONSerialization.jsonObject(with: $0.0) as? [String: Any] }
            guard let id = (json?["session"] as? [String: Any])?["id"] as? String,
                  let answer = (json?["transport"] as? [String: Any])?["sdp"] as? String else {
                log("couldn't create the call: \(result.map { String(decoding: $0.0.prefix(400), as: UTF8.self) } ?? "no response")")
                return set(nil)
            }
            emit(.answered(sdp: answer))
            attach(id, key, g)
        }
    }

    private func attach(_ id: String, _ key: String, _ g: Int) {
        var req = URLRequest(url: URL(string: "wss://api.openai.com/v1/live/sessions/\(id)/attach")!)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let t = URLSession.shared.webSocketTask(with: req)
        t.maximumMessageSize = 1 << 24
        socket = t
        t.resume()
        receive(t, g)
        // However a call goes, it shouldn't run on the meter for more than an hour.
        Task {
            try? await Task.sleep(for: .seconds(3600))
            if g == generation { end() }
        }
    }

    func end() {
        guard socket != nil else {
            generation += 1
            return set(nil)
        }
        write(["type": "session.close"])
        let g = generation
        Task {
            try? await Task.sleep(for: .seconds(3))
            if g == generation { finish() }
        }
        set(nil)
    }

    /// Something an agent did while you're on the call; it's told right away. Nothing happens when there's no call.
    func news(_ text: String) {
        if state == "live" { say(text) }
    }

    // MARK: Connection

    private func set(_ s: String?) {
        state = s
        emit(.calling(state: s))
    }

    private func finish() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        generation += 1
        if state != nil { set(nil) }
    }

    private func write(_ event: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    /// An update during the call. Commentary isn't spoken by itself; an instruction is.
    private func say(_ text: String) {
        write(["type": "session.instructions.append", "delegation_id": NSNull(), "content": "Tell the user now, briefly: " + text])
    }

    /// `~/Library/Logs/Bit/call.log`: what each call did, to see why one went quiet.
    private func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Bit/call.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = Data("\(Date().formatted(.iso8601)) \(s)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line)
            try? h.close()
        } else {
            try? line.write(to: url)
        }
    }

    private func receive(_ t: URLSessionWebSocketTask, _ g: Int) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, g == self.generation else { return }
                guard case .success(let m) = result else { return self.finish() }
                if case .string(let s) = m, let e = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] { self.event(e) }
                self.receive(t, g)
            }
        }
    }

    private func event(_ e: [String: Any]) {
        switch e["type"] as? String {
        case "session.started":
            set("live")
            log("live")
        case "session.paused", "session.resumed":
            log(e["type"] as? String ?? "")
        case "session.input_transcript.delta":
            if let d = e["delta"] as? String { log("heard \(d)") }
        case "session.output_transcript.delta":
            if let d = e["delta"] as? String { log("said \(d)") }
        case "error":
            log("error \(e["error"] ?? "")")
        case "response.event":
            guard let inner = e["event"] as? [String: Any], inner["type"] as? String == "response.output_item.done",
                  let item = inner["item"] as? [String: Any], item["type"] as? String == "function_call",
                  let id = item["call_id"] as? String, let name = item["name"] as? String, handled.insert(id).inserted else { return }
            let args = (item["arguments"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            let g = generation
            Task {
                log("tool \(name) \(args)")
                let output = await tool(name, args)
                guard g == generation else { return }
                write(["type": "response.item.create", "item": ["type": "function_call_output", "call_id": id, "output": output]])
                write(["type": "response.create"])
            }
        case "session.closed":
            log("closed")
            finish()
        default:
            break
        }
    }

    // MARK: Session

    private static let session: [String: Any] = [
        "model": "gpt-live-1.1",
        "instructions": """
        You're Bit, the user's orchestrator, on a phone call. They run coding agents (Claude Code, Codex, Antigravity) on their Mac, \
        and you can see and drive all of their sessions through your backend. Talk like a sharp colleague on the phone: short, natural, \
        no lists, never read out code, file paths or IDs. Delegate anything about sessions, agents, their work, starting or steering \
        work, questions agents asked, or usage to the backend, and tell the user the result in a sentence or two. \
        The agents are general assistants with the user's own tools and accounts, not just coders: they can read and send messages \
        and email, look through chats and documents, check calendars, browse the web, use the Mac, and more. So when the user asks \
        for anything you can't do yourself, hand it to the backend to give to an agent. Never say you can't do something or don't \
        have access; try it through an agent first, and only say it didn't work after an agent tried.
        """,
        "audio": ["output": ["voice": "cedar"]],
        "delegation": [
            "type": "responses",
            "responses": [
                "model": "gpt-6-luna",
                "instructions": """
                You operate the user's coding agent sessions on their Mac through tools. Find sessions with `sessions`, read one with \
                `catch_up` before talking about it, give an existing session work with `send`, and start new work with `start` in one of \
                the listed folders. Write messages to agents as clear, complete instructions in the user's voice. Answer agents' questions \
                with `answer`. Only stop a session or approve something when the user clearly asked for it. \
                The agents aren't only for code: they have the user's tools and accounts and can read and send messages and email, \
                search chats and documents, check calendars, browse the web, use the Mac, and more. For any request you can't answer \
                from your own tools, give it to an agent: `send` it to a fitting session, or `start` one in the most fitting folder \
                (Claude unless the user says otherwise). Never answer that something can't be done or isn't accessible before an agent \
                has tried. Reply for speech: one or two plain sentences, no code, no paths, no IDs.
                """,
                "tools": tools,
                "tool_choice": "auto",
                "parallel_tool_calls": false,
            ],
        ],
    ]

    private static func function(_ name: String, _ about: String, _ properties: [String: [String: Any]] = [:]) -> [String: Any] {
        ["type": "function", "name": name, "description": about,
         "parameters": ["type": "object", "properties": properties, "required": Array(properties.keys), "additionalProperties": false]]
    }

    private static let sid = ["type": "string", "description": "The session's id from `sessions`."]

    private static let tools: [[String: Any]] = [
        function("sessions", "List the sessions, newest first: agent, title, folder, whether it's working, waiting on the user, or done, and the folders new work can start in."),
        function("catch_up", "Read a session: what's happening now, its last reply, and any question it's waiting on.", ["session": sid]),
        function("send", "Send a message to a session's agent. If it's busy, the message waits for its turn.", ["session": sid, "message": ["type": "string"]]),
        function("start", "Start a new session.", [
            "agent": ["type": "string", "enum": Agent.allCases.map(\.rawValue)],
            "folder": ["type": "string", "description": "A folder name from `sessions`."],
            "message": ["type": "string", "description": "The first instruction for the agent."],
        ]),
        function("stop", "Stop what a session's agent is doing.", ["session": sid]),
        function("rename", "Rename a session.", ["session": sid, "title": ["type": "string", "description": "The new title, short."]]),
        function("answer", "Answer the question a session is waiting on: pick an option by name, write an answer, or allow or deny a permission.", ["session": sid, "answer": ["type": "string"]]),
        function("usage", "How much of each agent's plan limits is used."),
    ]
}
#endif
