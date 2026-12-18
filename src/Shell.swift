#if os(macOS)
import Foundation

/// A terminal on this Mac for the phone: one zsh that keeps its folder and variables between commands.
/// A line runs as a command, or, while one is running, goes to it as typed input (an answer to a prompt, say).
/// After each command the shell prints a marker with its exit code and folder, so the host knows it's done.
@MainActor
final class Shell {
    var emit: (Message) -> Void = { _ in }

    private var process: Process?
    private var input: FileHandle?
    private var runs: [Run] = []
    private var dir = FileManager.default.homeDirectoryForCurrentUser.path
    /// Bytes not yet shown: a cut-off character or marker waits here for the rest.
    private var pending = Data()
    private var unsent = ""
    private var flushing = false

    private static let mark: UInt8 = 0x1E, sep: UInt8 = 0x1F

    var state: Message { .terminal(runs: runs, dir: short) }

    private var running: Bool { runs.last.map { !$0.done } ?? false }

    private var short: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return dir == home ? "~" : dir.hasPrefix(home + "/") ? "~" + dir.dropFirst(home.count) : dir
    }

    func run(_ line: String) {
        if process == nil { start() }
        if running {
            print(line + "\n")
            flush()
            write(line + "\n")
            return
        }
        let command = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        let run = Run(command: command)
        runs.append(run)
        if runs.count > 200 { runs.removeFirst(runs.count - 200) }
        emit(.started(run))
        // The marker is on the same line, so zsh reads it before the command can read what follows as its input.
        write("{\n\(command)\n}; printf '\\036%s\\037%s\\036' \"$?\" \"$PWD\"\n")
    }

    /// Stops the command and everything it started, by starting a fresh shell in the same folder.
    func interrupt() {
        guard running else { return }
        stop()
        end(nil)
    }

    func clear() {
        runs = runs.filter { !$0.done }
        emit(state)
    }

    private func end(_ code: Int32?) {
        send()
        guard let i = runs.indices.last, !runs[i].done else { return }
        runs[i].done = true
        runs[i].code = code
        emit(.ended(id: runs[i].id, code: code, dir: short))
    }

    private func start() {
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(filePath: "/bin/zsh")
        p.arguments = ["-l"]
        p.currentDirectoryURL = URL(filePath: dir)
        var env = Adapters.env
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        env["PAGER"] = "cat"
        env["GIT_PAGER"] = "cat"
        p.environment = env
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stdout
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            Task { @MainActor in self?.receive(data, p) }
        }
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.process === p else { return }
                self.process = nil
                self.input = nil
                self.end(nil)
            }
        }
        do { try p.run() } catch { return }
        process = p
        input = stdin.fileHandleForWriting
    }

    private func stop() {
        guard let p = process else { return }
        process = nil
        input = nil
        pending = Data()
        Shell.kill(p.processIdentifier)
    }

    /// The shell and everything under it.
    private static func kill(_ pid: Int32) {
        let pgrep = Process(), out = Pipe()
        pgrep.executableURL = URL(filePath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        pgrep.standardOutput = out
        try? pgrep.run()
        pgrep.waitUntilExit()
        let children = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").compactMap { Int32($0) }
        Darwin.kill(pid, SIGKILL)
        for c in children { kill(c) }
    }

    private func write(_ s: String) {
        try? input?.write(contentsOf: Data(s.utf8))
    }

    private func receive(_ data: Data, _ p: Process) {
        guard process === p else { return }
        pending.append(data)
        while true {
            guard let a = pending.firstIndex(of: Shell.mark) else {
                print(take(pending.endIndex))
                break
            }
            print(take(a))
            // A marker: \x1E code \x1F folder \x1E.
            guard let b = pending[(a + 1)...].firstIndex(of: Shell.mark) else { break }
            let body = pending[(a + 1)..<b]
            pending = Data(pending[(b + 1)...])
            let parts = body.split(separator: Shell.sep, maxSplits: 1).map { String(decoding: $0, as: UTF8.self) }
            if parts.count == 2 { dir = parts[1] }
            end(parts.first.flatMap { Int32($0) })
        }
        flush()
    }

    /// The bytes before `end` as text, keeping a character cut off at the end for the next read.
    private func take(_ end: Data.Index) -> String {
        var cut = end
        for back in 0...3 where end - back >= pending.startIndex {
            if String(data: pending[pending.startIndex..<(end - back)], encoding: .utf8) != nil { cut = end - back; break }
        }
        let s = String(decoding: pending[pending.startIndex..<cut], as: UTF8.self)
        pending = Data(pending[cut...])
        return s
    }

    private func print(_ s: String) {
        guard !s.isEmpty, running else { return }
        unsent += Shell.plain(s)
    }

    /// Colors and cursor codes out, carriage returns as new lines.
    private static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)|\u{1B}[()][A-Z0-9]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Output goes out a few times a second rather than per read.
    private func flush() {
        guard !flushing, !unsent.isEmpty else { return }
        flushing = true
        Task {
            try? await Task.sleep(for: .milliseconds(80))
            flushing = false
            send()
        }
    }

    private func send() {
        guard !unsent.isEmpty, let i = runs.indices.last else { return }
        runs[i].output = String((runs[i].output + unsent).suffix(50_000))
        emit(.printed(id: runs[i].id, text: unsent))
        unsent = ""
    }
}
#endif
