import AVFoundation
import SwiftUI

/// Audio in chats: files an agent's reply names, and ones you attached. The Mac keeps the bytes under their hash;
/// the iPhone fetches them once. One thing plays at a time.
@MainActor @Observable
final class Player: NSObject, AVAudioPlayerDelegate {
    static let shared = Player()
    /// What's in the player, playing or paused.
    private(set) var ref: String?
    private(set) var playing = false
    /// Bumped when a file arrives, so rows waiting on it look again.
    private(set) var arrivals = 0
    /// Tapped before its bytes were here: it plays once they are.
    private(set) var waiting: String?
    private(set) var broken: Set<String> = []
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var incoming: [String: Data] = [:]

    #if os(iOS)
    private override init() {
        super.init()
        // A phone call or another app took the sound: the row shows it stopped.
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Player.shared.pause() }
        }
    }
    #endif

    static func here(_ ref: String) -> Bool { FileManager.default.fileExists(atPath: Blobs.url(ref).path) }

    var time: TimeInterval { player?.currentTime ?? 0 }

    func toggle(_ file: File) {
        guard let r = file.ref else { return }
        if r == ref, playing { return pause() }
        guard Player.here(r) else {
            waiting = r
            return Store.shared.send(.fetch(ref: r))
        }
        play(r, file.mime)
    }

    private func play(_ r: String, _ mime: String?) {
        waiting = nil
        if r != ref || player == nil {
            player?.stop()
            player = try? AVAudioPlayer(contentsOf: Blobs.url(r))
            player?.delegate = self
            ref = r
        }
        #if os(iOS)
        // Playback, so it's heard with the silent switch on too, like a voice message.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        playing = player?.play() ?? false
        if !playing { broken.insert(r) }
    }

    func pause() {
        player?.pause()
        rest()
    }

    /// Moves to a fraction of the file, loading it into the player if something else was there.
    func seek(_ file: File, _ to: Double) {
        guard let r = file.ref, Player.here(r) else { return }
        if r != ref { play(r, file.mime); pause() }
        guard let player else { return }
        player.currentTime = min(max(0, to), 0.999) * player.duration
    }

    private func rest() {
        guard playing else { return }
        playing = false
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully: Bool) {
        Task { @MainActor in self.rest() }
    }

    /// A large file comes in pieces, in order; a gap means another device's copy got in between, and that one completes.
    func piece(_ ref: String, _ offset: Int, _ total: Int, _ data: Data) {
        if offset == 0 { incoming[ref] = Data() }
        guard incoming[ref]?.count == offset else { return }
        incoming[ref]!.append(data)
        guard incoming[ref]!.count >= total, let whole = incoming.removeValue(forKey: ref) else { return }
        Blobs.save(whole, ref)
        arrived(ref)
    }

    func arrived(_ ref: String) {
        arrivals += 1
        if waiting == ref { play(ref, nil) }
    }
}

/// How a file looks and how long it is: read once, off the main thread, and kept.
struct Wave: Sendable {
    static let bars = 44
    let peaks: [Float]
    let length: TimeInterval

    private static let kept = Mutexed()
    private final class Mutexed: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String: Wave] = [:]
        subscript(_ r: String) -> Wave? {
            get { lock.withLock { all[r] } }
            set { lock.withLock { all[r] = newValue } }
        }
    }

    static func of(_ ref: String) async -> Wave? {
        if let w = kept[ref] { return w }
        let w = await Task.detached(priority: .utility) { read(Blobs.url(ref)) }.value
        if let w { kept[ref] = w }
        return w
    }

    /// Looks at a short stretch per bar rather than every sample, so an hour of audio is as quick as a second.
    private static func read(_ url: URL) -> Wave? {
        guard let f = try? AVAudioFile(forReading: url), f.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 4096) else { return nil }
        let step = f.length / Int64(bars)
        var peaks: [Float] = []
        for i in 0..<bars {
            f.framePosition = Int64(i) * step
            var sum: Float = 0
            if (try? f.read(into: buffer, frameCount: 4096)) != nil, let s = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                for n in 0..<Int(buffer.frameLength) { sum += s[n] * s[n] }
                sum = (sum / Float(buffer.frameLength)).squareRoot()
            }
            peaks.append(sum)
        }
        let top = max(peaks.max() ?? 0, 0.0001)
        return Wave(peaks: peaks.map { $0 / top }, length: Double(f.length) / f.processingFormat.sampleRate)
    }
}

/// One audio file in the chat: play or pause, its name, and its waveform, which you can tap or drag to move through it.
struct AudioRow: View {
    let file: File
    @State private var wave: Wave?
    /// Where your finger is while dragging.
    @State private var drag: Double?
    private var player: Player { .shared }

    private var ref: String { file.ref ?? "" }
    private var mine: Bool { player.ref == ref }
    private var playing: Bool { mine && player.playing }
    private var broken: Bool { player.broken.contains(ref) }

    var body: some View {
        HStack(spacing: Space.m) {
            Button { player.toggle(file) } label: {
                ZStack {
                    Circle().fill(Color.brand)
                    if player.waiting == ref {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .font(.system(size: compact ? 16 : 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: side, height: side)
                .contentShape(.circle)
            }
            .buttonStyle(Press())
            .disabled(broken)
            .accessibilityLabel((playing ? "Pause " : "Play ") + file.name)
            VStack(alignment: .leading, spacing: 5) {
                Text(file.name).font(Fonts.small.weight(.medium)).foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle)
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !playing)) { _ in
                    HStack(spacing: Space.s) {
                        bars
                        Text(clock).font(.system(size: compact ? 12 : 11)).monospacedDigit().foregroundStyle(Color.faint)
                    }
                }
            }
        }
        .padding(Space.s + 2)
        .frame(maxWidth: 320)
        .background(Color.fill.opacity(0.6), in: .rect(cornerRadius: Radius.medium + 4, style: .continuous))
        // Small files come over on their own, so their waveform and length show; large ones wait for a tap.
        .task(id: player.arrivals) {
            guard wave == nil else { return }
            if Player.here(ref) { wave = await Wave.of(ref) }
            else if !asked, (file.size ?? .max) < 3_000_000 { asked = true; Store.shared.send(.fetch(ref: ref)) }
        }
    }

    @State private var asked = false
    private var side: CGFloat { compact ? 40 : 32 }

    private var at: Double {
        if let drag { return drag }
        guard mine, let length = wave?.length, length > 0 else { return 0 }
        return min(1, player.time / length)
    }

    private var bars: some View {
        GeometryReader { g in
            let at = at, gap: CGFloat = 2, w = max(1, (g.size.width - gap * CGFloat(Wave.bars - 1)) / CGFloat(Wave.bars))
            Canvas { c, size in
                for i in 0..<Wave.bars {
                    let h = max(w, CGFloat(wave?.peaks[i] ?? 0) * size.height)
                    let bar = Path(roundedRect: CGRect(x: CGFloat(i) * (w + gap), y: (size.height - h) / 2, width: w, height: h), cornerRadius: w / 2)
                    c.fill(bar, with: .color(at > 0 && Double(i) / Double(Wave.bars) < at ? Color.brand : Color.faint.opacity(0.55)))
                }
            }
            .contentShape(.rect)
            .onTapGesture { p in player.seek(file, p.x / g.size.width) }
            .highPriorityGesture(DragGesture(minimumDistance: 6)
                .onChanged { drag = min(1, max(0, $0.location.x / g.size.width)) }
                .onEnded { _ in
                    if let drag { player.seek(file, drag) }
                    drag = nil
                }, isEnabled: wave != nil)
        }
        .frame(height: compact ? 22 : 18)
        .accessibilityHidden(true)
    }

    private var clock: String {
        if broken { return "Can't play" }
        guard let length = wave?.length else { return "–:––" }
        let t = Int((at > 0 ? at * length : length).rounded(at > 0 ? .down : .toNearestOrAwayFromZero))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

#if os(macOS)
import UniformTypeIdentifiers

/// The audio files a reply names, by path: neither Claude nor Codex sends sound itself, but they make and find files.
enum Heard {
    private static let kinds = "mp3|m4a|wav|aac|aiff|aif|flac|caf|ogg|opus"
    static let limit = 50_000_000
    // A link's target, a code span, or a bare path; the first two may hold spaces.
    private static let shapes = [#"\]\(<?([^)>\n]+\.(?:\#(kinds)))>?\)"#, #"`([^`\n]+\.(?:\#(kinds)))`"#, #"([^\s`()<>\[\]"'*|]+\.(?:\#(kinds)))(?![\w/])"#]
        .map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    static func files(_ text: String, _ dir: String) -> [File] {
        var seen = Set<String>(), out: [(Int, File)] = []
        for shape in shapes {
            for m in shape.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard out.count < 10, let r = Range(m.range(at: 1), in: text), let path = path(String(text[r]), dir), seen.insert(path).inserted,
                      let f = file(path) else { continue }
                out.append((m.range.location, f))
            }
        }
        return out.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// The file as it is now, kept under its hash; nil when it's missing, no audio or too large.
    static func file(_ path: String) -> File? {
        let ext = (path as NSString).pathExtension.lowercased()
        var folder: ObjCBool = false
        guard kinds.components(separatedBy: "|").contains(ext), FileManager.default.fileExists(atPath: path, isDirectory: &folder), !folder.boolValue,
              let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int, size > 0, size <= limit,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? ""
        return Blobs.stash([File(name: (path as NSString).lastPathComponent, mime: mime.hasPrefix("audio/") ? mime : "audio/\(ext)", data: data)])?.first
    }

    private static func path(_ s: String, _ dir: String) -> String? {
        if s.hasPrefix("file://") { return URL(string: s)?.path }
        guard !s.contains("://") else { return nil }
        let full = s.hasPrefix("~") ? (s as NSString).expandingTildeInPath : s.hasPrefix("/") ? s : dir + "/" + s
        let plain = FileManager.default.fileExists(atPath: full) ? full : full.removingPercentEncoding ?? full
        return URL(fileURLWithPath: plain).standardizedFileURL.path
    }
}
#endif
