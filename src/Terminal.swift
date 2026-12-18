#if os(iOS)
import SwiftUI

/// A terminal on the Mac: every command and what it printed, as one block of text.
/// While a command runs, what you send goes to it as input (an answer to a prompt, say).
struct Terminal: View {
    static let id = "terminal"

    @State private var draft = ""
    @State private var files: [File] = []
    @State private var position = ScrollPosition(edge: .bottom)
    private var store: Store { .shared }

    var body: some View {
        ScrollView {
            Text(Markdown.linked(AttributedString(transcript)))
                .font(Fonts.mono)
                .foregroundStyle(Color.ink)
                .tint(Color.brand)
                .selectable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .column()
                .padding(.vertical, Space.l)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .font(Fonts.body)
        .background(Color.surface.ignoresSafeArea())
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Composer(draft: $draft, files: $files, running: store.terminalRunning, ready: ready, send: send, stop: { store.send(.interrupt) }, plain: true) {
                EmptyView()
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.runs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { store.send(.clear) } label: { glyph("xmark", Color.ink) }
                        .accessibilityLabel("Clear")
                }
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .onAppear { store.send(.hello) }
        .onChange(of: transcript) { withAnimation(.snappy) { position.scrollTo(edge: .bottom) } }
    }

    /// Every command and what it printed, as one block of text like a terminal.
    private var transcript: String {
        let text = store.runs.map { run -> String in
            var s = "$ " + run.command + "\n" + run.output
            if !s.hasSuffix("\n") { s += "\n" }
            if run.done, run.code == nil { s += "^C\n" } else if let c = run.code, c != 0 { s += "exit \(c)\n" }
            return s
        }.joined(separator: "\n")
        return String((text.isEmpty ? "$ " : text.trimmingCharacters(in: .newlines)).suffix(60_000))
    }

    private var ready: Bool {
        store.online && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        guard ready else { return }
        // The keyboard's curly quotes and long dashes would mean something else to the shell.
        let line = draft.replacingOccurrences(of: "[“”]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[‘’]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "—", with: "--")
        draft = ""
        Task { @MainActor in draft = "" }
        Sound.sent.play()
        store.send(.run(line: line))
        withAnimation(.snappy) { position.scrollTo(edge: .bottom) }
    }
}
#endif
