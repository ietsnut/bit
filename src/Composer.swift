import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import AVFoundation
import Speech
#endif

/// The message box, after Archive's: one glass card that grows from a single line into a stack once there's something in it.
struct Composer<Extra: View>: View {
    @Binding var draft: String
    @Binding var files: [File]
    let running: Bool
    let ready: Bool
    let send: () -> Void
    let stop: () -> Void
    /// Sends the queued messages into the running turn; nil when there's nothing to steer.
    var steer: (() -> Void)? = nil
    /// The agent's slash commands, suggested while the message is a `/` and a name.
    var commands: [Command] = []
    /// The agent's guess at your next message, shown while the box is empty; never sent for you.
    /// The reply the agent guesses you'll send next: the placeholder, and on the Mac Tab takes it.
    var suggestion: String?
    /// For commands rather than prose: no attachments, autocorrect or capitals.
    var plain = false
    /// The chat is scrolled up: an empty composer folds into a round button to make room for reading (iPhone).
    var away = false
    /// Told when it folds and unfolds.
    var folds: (Bool) -> Void = { _ in }
    /// The latest suggestion, kept in state so the key monitor (set up once) reads it live.
    @State private var suggested: String?
    @ViewBuilder var extra: Extra
    #if os(macOS)
    @State private var focused = false
    /// The text view's height: one line up to eight, then it scrolls.
    @State private var height: CGFloat = 18
    /// Hands the text view's latest text to `draft` now, ahead of its usual pause.
    @State private var flush = Flush()
    #else
    @FocusState private var focused: Bool
    #endif
    @State private var source: Source?
    @State private var error: String?
    @State private var voice = Voice()
    /// Sending waits for dictation to finish its last words.
    @State private var finishing = false
    /// When something last went out: the send button turns into stop right under the pointer, so a second tap that soon isn't a stop.
    @State private var sent = Date.distantPast
    #if os(macOS)
    @State private var monitor: Any?
    #endif

    var body: some View {
        #if os(iOS)
        let compact = draft.isEmpty && !focused && files.isEmpty
        let folded = compact && away && !voice.on
        #else
        let compact = false
        #endif
        let layout = compact ? AnyLayout(HStackLayout(alignment: .bottom, spacing: Space.xs)) : AnyLayout(VStackLayout(alignment: .leading, spacing: Space.s))
        VStack(alignment: .leading, spacing: Space.xs) {
            if let error {
                Text(error).font(Fonts.small).foregroundStyle(Color.danger).padding(.horizontal, Space.l)
            }

            layout {
                if !compact, !files.isEmpty { Chips(files: $files) }
                if compact, !plain { plus }
                #if os(macOS)
                // AppKit's own text view: a keystroke costs SwiftUI one small update, not a re-measure of everything typed.
                Editor(text: $draft, focused: $focused, height: $height, flush: flush, submit: submit)
                    .frame(height: height)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(suggestion ?? "Message").foregroundStyle(Color.faint).lineLimit(1).allowsHitTesting(false)
                        }
                    }
                    .padding(.horizontal, Space.s)
                    .padding(.top, Space.s)
                #else
                TextField("", text: $draft, prompt: Text(suggestion ?? "Message").foregroundStyle(Color.faint), axis: .vertical)
                    .focused($focused)
                    #if os(iOS)
                    .autocorrectionDisabled(plain)
                    .textInputAutocapitalization(plain ? .never : nil)
                    .font(plain ? Fonts.mono : nil)
                    #endif
                    .foregroundStyle(Color.ink)
                    .lineLimit(1...8)
                    .textFieldStyle(.plain)
                    .frame(minHeight: compact ? (Bit.compact ? 36 : 28) : nil)
                    .padding(.horizontal, Space.s)
                    .padding(.top, compact ? 0 : Space.s)
                #endif
                if compact {
                    mic
                    steering
                    button
                } else {
                    HStack(spacing: Space.xs) {
                        if !plain { plus }
                        extra
                        Spacer(minLength: 0)
                        clear
                        mic
                        steering
                        button
                    }
                }
            }
            #if os(iOS)
            // The same card, only narrower: the field stays, so a tap on the button goes straight to typing.
            .opacity(folded ? 0 : 1)
            .allowsHitTesting(!folded)
            .accessibilityHidden(folded)
            .frame(width: folded ? 36 : nil, height: folded ? 36 : nil, alignment: .leading)
            .clipped()
            .overlay {
                if folded {
                    Button { focused = true } label: { glyph("square.and.pencil", Color.ink, 20) }
                        .buttonStyle(.tap)
                        .accessibilityLabel("Message")
                        .transition(.opacity)
                }
            }
            #endif
            .padding(Bit.compact ? Space.s : 6)
            .contentShape(.rect(cornerRadius: Radius.large, style: .continuous))
            .onTapGesture { focused = true }
            #if os(iOS)
            .glass(folded ? 26 : Radius.large)
            .animation(.snappy, value: folded)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: folded) { folds(folded) }
            .onDisappear { folds(false) }
            #else
            .background(Color.fill, in: RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
            #endif
            .animation(.snappy, value: compact)
            // Floats just above the composer, so the chat behind it doesn't move.
            .overlay(alignment: .top) {
                if !matches.isEmpty {
                    // A zero-height strip on the composer's top edge, the list hanging up out of it.
                    Suggestions(list: matches) { complete($0) }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(height: 0, alignment: .bottom)
                        .offset(y: -Space.s)
                        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottom)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: matches)
        }
        .column(Space.s)
        #if os(iOS)
        .padding(.vertical, Space.s)
        #else
        .padding(.top, Space.s)
        .padding(.bottom, Space.m)
        #endif
        #if os(macOS)
        // Ready to type on the Mac; on iPhone the keyboard waits for a tap.
        .task {
            try? await Task.sleep(for: .milliseconds(350))
            focused = true
        }
        // Coming back to the window (from another app, the Dock or a minimize) puts you straight in the composer.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in focused = true }
        #endif
        .modifier(Pick(source: $source) { add($0) } fail: { error = $0 })
        .onChange(of: draft) { error = nil }
        .onChange(of: suggestion, initial: true) { suggested = suggestion }
        #if os(macOS)
        // ⌘V with files or a screenshot on the clipboard attaches them; plain text pastes into the field as usual.
        .onAppear {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                // ⇧↩ or ⌥↩ starts a new line; ↩ alone sends. Tab takes the first suggested command.
                let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if focused, e.keyCode == 48, mods.isEmpty, let first = matches.first {
                    complete(first)
                    return nil
                }
                // Tab in an empty composer takes the suggested reply, to edit or send.
                if focused, e.keyCode == 48, mods.isEmpty, draft.isEmpty, flush.empty, let s = suggested {
                    draft = s
                    return nil
                }
                if focused, e.keyCode == 36 || e.keyCode == 76, mods == .shift || mods == .option,
                   let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                    editor.insertNewlineIgnoringFieldEditor(nil)
                    return nil
                }
                guard focused, e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      e.charactersIgnoringModifiers?.lowercased() == "v", paste() else { return e }
                return nil
            }
        }
        .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
        #endif
    }

    #if os(macOS)
    /// Attaches what's on the clipboard when it's files or an image; false when it's for the text field.
    private func paste() -> Bool {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            File.load(urls, { add($0) }, { error = $0 })
            return true
        }
        guard pb.string(forType: .string) == nil,
              let (data, type) = pb.data(forType: .png).map({ ($0, UTType.png) }) ?? pb.data(forType: .tiff).map({ ($0, UTType.tiff) }) else { return false }
        Task { add(await File.make("Pasted image.\(type.preferredFilenameExtension ?? "png")", data, type)) }
        return true
    }
    #endif

    /// Commands that fit what's typed after the `/`: names that start with it first, then names that contain it.
    private var matches: [Command] {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return [] }
        let q = draft.dropFirst().lowercased()
        let starts = commands.filter { $0.name.lowercased().hasPrefix(q) }
        let contains = q.isEmpty ? [] : commands.filter { !$0.name.lowercased().hasPrefix(q) && $0.name.lowercased().contains(q) }
        let all = starts + contains
        return all.count == 1 && all[0].name.lowercased() == q ? [] : Array(all.prefix(Bit.compact ? 5 : 7))
    }

    private func complete(_ c: Command) {
        draft = "/\(c.name) "
        focused = true
    }

    private func add(_ f: File) {
        withAnimation(.snappy) { files.append(f) }
    }

    private var plus: some View {
        #if os(iOS)
        Menu {
            Sources(source: $source)
        } label: {
            glyph("plus", Color.ink, 20)
        }
        .menuStyle(.button)
        .buttonStyle(.plain).hand()
        .menuIndicator(.hidden)
        .fixedSize()
        #else
        Button { source = .files } label: { glyph("plus", Color.ink, 20) }.buttonStyle(Press())
        #endif
    }

    /// Clears the message and its attachments, shown once there's something to clear.
    @ViewBuilder private var clear: some View {
        if !draft.isEmpty || !files.isEmpty {
            Button {
                voice.stop()
                draft = ""
                files = []
            } label: {
                glyph("xmark", Color.ink)
            }
            .buttonStyle(.tap)
            .help("Clear")
            .transition(.scale.combined(with: .opacity))
        }
    }

    @ViewBuilder private var mic: some View {
        Button {
            if voice.on {
                voice.stop()
                Sound.off.play()
            } else {
                Sound.on.play()
                #if os(macOS)
                flush()
                #endif
                let before = draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? draft : draft + " "
                Task { await voice.start { draft = before + $0 } failed: { error = $0 } }
            }
        } label: {
            glyph(voice.on ? "mic.fill" : "mic", voice.on ? Color.danger : Color.ink)
                .symbolEffect(.pulse, isActive: voice.on)
        }
        .buttonStyle(.tap)
        .help("Dictate")
    }

    /// Left of stop while messages wait: a curved arrow that sends them all into the turn now.
    @ViewBuilder private var steering: some View {
        if let steer, running {
            Button { sent = Date(); steer() } label: { glyph("arrow.uturn.forward", Color.ink) }
                .buttonStyle(.tap)
                .help("Send the queued messages now")
                .transition(.scale.combined(with: .opacity))
        }
    }

    /// Sends, first letting dictation finish so the last words make it in.
    private func submit() {
        sent = Date()
        #if os(macOS)
        flush()
        #endif
        guard voice.on else { return send() }
        guard !finishing else { return }
        finishing = true
        Task {
            await voice.finish()
            finishing = false
            send()
        }
    }

    private var button: some View {
        Button {
            if running && !ready { if Date().timeIntervalSince(sent) > 1.5 { stop() } } else { submit() }
        } label: {
            let busy = running && !ready
            SwiftUI.Group {
                if finishing {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: busy ? "stop.fill" : "arrow.up")
                        .font(.system(size: compact ? 16 : 13, weight: .bold))
                        .imageScale(busy ? .small : .medium)
                        .foregroundStyle(busy ? Color.surface : ready ? Color.white : Color.muted)
                }
            }
                .frame(width: compact ? 36 : 28, height: compact ? 36 : 28)
                .background(ready ? Color.brand : busy ? Color.ink : Bit.compact ? Color.fill : Color.line, in: .circle)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.tap)
        .disabled(!ready && !running)
        .keyboardShortcut(running && !ready ? KeyboardShortcut(.escape, modifiers: []) : KeyboardShortcut(.return, modifiers: .command))
    }
}

func glyph(_ name: String, _ color: Color, _ size: CGFloat = 18) -> some View {
    Image(systemName: name)
        .font(.system(size: compact ? size : size - 3, weight: .regular))
        .foregroundStyle(color)
        .frame(width: compact ? 36 : 28, height: compact ? 36 : 28)
        .contentShape(.circle)
}

extension View {
    func glass(_ radius: CGFloat = Radius.large) -> some View {
        #if os(iOS)
        glassEffect(.regular.tint(Color.raised.opacity(0.6)), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        #else
        background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.large, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [Color.primary.opacity(0.22), Color.primary.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        #endif
    }

    func column(_ margin: CGFloat = Space.margin) -> some View {
        frame(maxWidth: 620 + 2 * (Space.margin - margin)).padding(.horizontal, margin).frame(maxWidth: .infinity)
    }
}

/// The slash commands that fit what's typed, above the composer.
struct Suggestions: View {
    let list: [Command]
    let pick: (Command) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(list) { c in
                Button { pick(c) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Text("/" + c.name).foregroundStyle(Color.ink).fontWeight(.medium)
                        if let hint = c.hint { Text(hint).foregroundStyle(Color.faint) }
                        if let about = c.about { Text(about).foregroundStyle(Color.faint).lineLimit(1).truncationMode(.tail) }
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1)
                    .font(.system(size: Bit.compact ? 15 : 13))
                    .padding(.horizontal, Space.m)
                    .frame(height: Bit.compact ? 40 : 30)
                    .contentShape(.rect)
                }
                .buttonStyle(.tap)
            }
        }
        .padding(.vertical, Space.xs)
        #if os(iOS)
        .glass()
        #else
        .background(Color.fill, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
        #endif
    }
}

// MARK: Attachments

enum Source { case camera, library, files }

extension File {
    /// Images go over as JPEGs of at most 2000 px, like Archive; anything else as it is.
    static func make(_ name: String, _ data: Data, _ type: UTType?) async -> File {
        await Task.detached {
            if let type, type.conforms(to: .image), !type.conforms(to: .gif), let jpeg = shrink(data, 2000) {
                return File(name: (name as NSString).deletingPathExtension + ".jpg", mime: "image/jpeg", data: jpeg)
            }
            return File(name: name, mime: type?.preferredMIMEType ?? "application/octet-stream", data: data)
        }.value
    }

    @MainActor static func load(_ urls: [URL], _ add: @escaping (File) -> Void, _ fail: @escaping (String) -> Void) {
        Task {
            for url in urls where url.isFileURL {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    if data.count > 25_000_000 { fail("\(url.lastPathComponent) is over 25 MB"); continue }
                    add(await make(url.lastPathComponent, data, UTType(filenameExtension: url.pathExtension)))
                } catch { fail(error.localizedDescription) }
            }
        }
    }
}

#if os(iOS)
struct Sources: View {
    @Binding var source: Source?

    var body: some View {
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            Button("Take Photo", systemImage: "camera") { source = .camera }
        }
        Button("Photo Library", systemImage: "photo.on.rectangle") { source = .library }
        Button("Choose File", systemImage: "doc") { source = .files }
    }
}
#endif

struct Pick: ViewModifier {
    @Binding var source: Source?
    let add: (File) -> Void
    let fail: (String) -> Void
    @State private var picks: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: shown(.files), allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): File.load(urls, add, fail)
                case .failure(let e): fail(e.localizedDescription)
                }
            }
            .photosPicker(isPresented: shown(.library), selection: $picks, maxSelectionCount: 10, matching: .images)
            .onChange(of: picks) { _, items in
                guard !items.isEmpty else { return }
                picks = []
                Task {
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self) { add(await File.make("Photo", data, item.supportedContentTypes.first)) }
                    }
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: shown(.camera)) {
                Camera { image in Task { if let data = image.jpegData(compressionQuality: 1) { add(await File.make("Photo.jpg", data, .jpeg)) } } }.ignoresSafeArea()
            }
            #endif
    }

    private func shown(_ s: Source) -> Binding<Bool> {
        Binding(get: { source == s }, set: { if !$0, source == s { source = nil } })
    }
}

struct Chips: View {
    @Binding var files: [File]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Space.s) {
                ForEach(files) { f in
                    chip(f)
                        .overlay(alignment: .topTrailing) {
                            Button { withAnimation(.snappy) { files.removeAll { $0.id == f.id } } } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: Bit.compact ? 26 : 22))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.black.opacity(0.7))
                                    .padding(Space.xs)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.tap)
                        }
                }
            }
            .padding(.horizontal, Space.s)
            .padding(.top, Space.s)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder private func chip(_ f: File) -> some View {
        if f.image, let data = f.data, let image = picture(data) {
            image.resizable().scaledToFill()
                .frame(width: 72, height: 72)
                .clipShape(.rect(cornerRadius: Radius.medium, style: .continuous))
        } else {
            FileChip(file: f).padding(.trailing, Space.l).frame(minHeight: 72)
        }
    }
}

struct FileChip: View {
    let file: File

    var body: some View {
        Label(file.name, systemImage: file.audio ? "waveform" : "doc")
            .font(Fonts.small)
            .foregroundStyle(Color.ink)
            .lineLimit(1)
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .frame(maxWidth: 240, alignment: .leading)
            .background(Color.fill, in: .rect(cornerRadius: Radius.medium, style: .continuous))
    }
}

func picture(_ data: Data) -> Image? {
    #if os(iOS)
    UIImage(data: data).map { Image(uiImage: $0) }
    #else
    NSImage(data: data).map { Image(nsImage: $0) }
    #endif
}

#if os(iOS)
struct Camera: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let take: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let camera: Camera
        init(_ camera: Camera) { self.camera = camera }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { camera.take(image) }
            camera.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { camera.dismiss() }
    }
}

#endif

#if os(macOS)
/// Lets the composer pull the text view's latest text before it reads `draft` (to send, or dictate onto it).
final class Flush {
    var run: (() -> Void)?
    /// Whether the text view is empty right now, ahead of `draft`.
    var empty = true
    func callAsFunction() { run?() }
}

/// The Mac's message field: an NSTextView that grows from one line to `lines`, then scrolls.
/// Return sends, Shift- or Option-Return (via the composer's key monitor) starts a new line.
struct Editor: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    @Binding var height: CGFloat
    let flush: Flush
    var font = NSFont.systemFont(ofSize: 14)
    var lines = 8
    let submit: () -> Void

    final class Field: NSTextView {
        var focus: ((Bool) -> Void)?
        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { focus?(true) }
            return ok
        }
        override func resignFirstResponder() -> Bool {
            let ok = super.resignFirstResponder()
            if ok { focus?(false) }
            return ok
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: Editor
        /// What the binding was last given, so an update that only echoes it back doesn't reset the view.
        var sent = ""
        init(_ p: Editor) { parent = p }

        private var later: DispatchWorkItem?
        weak var view: NSTextView?

        /// Typing reaches SwiftUI only when it shows: the box turning empty or not, a `/` command, then a pause.
        /// Every keystroke through a binding would redraw the composer each time.
        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            let t = tv.string
            parent.flush.empty = t.isEmpty
            measure(tv)
            later?.cancel()
            if t.isEmpty != sent.isEmpty || t.hasPrefix("/") || sent.hasPrefix("/") {
                push()
            } else {
                let w = DispatchWorkItem { [weak self] in self?.push() }
                later = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
            }
        }

        func push() {
            later?.cancel()
            guard let t = view?.string, t != sent else { return }
            sent = t
            parent.text = t
        }

        func textView(_ tv: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), !tv.hasMarkedText() else { return false }
            parent.submit()
            return true
        }

        func measure(_ tv: NSTextView) {
            let line = ceil(NSLayoutManager().defaultLineHeight(for: parent.font))
            var used = line
            if let lm = tv.layoutManager, let tc = tv.textContainer {
                lm.ensureLayout(for: tc)
                used = max(line, ceil(lm.usedRect(for: tc).height))
            }
            let h = min(used, line * CGFloat(parent.lines))
            if abs(h - parent.height) > 0.5 { parent.height = h }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // TextKit 1: it lays out only what a keystroke changed; TextKit 2 redoes the whole paragraph each time.
        let tv = Field(usingTextLayoutManager: false)
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.font = font
        tv.textColor = NSColor(Color.ink)
        tv.insertionPointColor = NSColor(Color.ink)
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        // No system suggestion panel, substitutions or Writing Tools popping up under the field.
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.enabledTextCheckingTypes = 0
        tv.writingToolsBehavior = .none
        tv.string = text
        context.coordinator.sent = text
        context.coordinator.view = tv
        flush.run = { [weak coordinator = context.coordinator] in coordinator?.push() }
        flush.empty = text.isEmpty
        let coordinator = context.coordinator
        tv.focus = { on in
            if !on { coordinator.push() }
            DispatchQueue.main.async { if coordinator.parent.focused != on { coordinator.parent.focused = on } }
        }
        let sv = NSScrollView()
        sv.documentView = tv
        sv.drawsBackground = false
        sv.hasVerticalScroller = false
        sv.hasHorizontalScroller = false
        sv.borderType = .noBorder
        DispatchQueue.main.async { coordinator.measure(tv) }
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = sv.documentView as? Field else { return }
        // Set from outside (a sent message cleared, a command completed, a draft restored): show it.
        if text != c.sent {
            c.sent = text
            flush.empty = text.isEmpty
            tv.string = text
            tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            DispatchQueue.main.async { c.measure(tv) }
        }
        if focused, let w = tv.window, w.firstResponder !== tv {
            DispatchQueue.main.async { w.makeFirstResponder(tv) }
        }
    }
}
#endif
