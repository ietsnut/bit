import Foundation
import SwiftUI

/// The phone's file browser for the Mac's Desktop, and nothing outside it. Paths are relative to the Desktop;
/// files go either way in pieces small enough for the relay.
enum Desk {
    static let piece = 256 * 1024
    static let limit = 2_000_000_000
}

#if os(macOS)
extension Desk {
    static let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Desktop").resolvingSymlinksInPath()

    /// The real place a path points at, or nil when it would lead off the Desktop (through `..` or a link).
    static func url(_ path: String) -> URL? {
        let u = root.appending(path: path).standardizedFileURL.resolvingSymlinksInPath()
        return u.path == root.path || u.path.hasPrefix(root.path + "/") ? u : nil
    }

    static func list(_ path: String) -> [DeskItem]? {
        guard let dir = url(path) else { return nil }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: .skipsHiddenFiles) else { return nil }
        let entries = urls.map { u -> DeskItem in
            let v = try? u.resourceValues(forKeys: Set(keys))
            let folder = v?.isDirectory == true && v?.isPackage != true
            let size: Int64? = folder ? nil : v?.fileSize.map { Int64($0) }
            return DeskItem(name: u.lastPathComponent, folder: folder, size: size, modified: v?.contentModificationDate)
        }
        return entries.sorted { a, b in
            if a.folder != b.folder { return a.folder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Sends a file in pieces, pausing between them so the relay isn't flooded.
    @MainActor static func send(_ id: String, _ path: String, _ emit: @escaping (Message) -> Void) {
        guard let u = url(path), let h = try? FileHandle(forReadingFrom: u), let size = try? h.seekToEnd() else {
            return emit(.failed(id: id, reason: "Can't open that file"))
        }
        guard size <= UInt64(limit) else { return emit(.failed(id: id, reason: "It's over 2 GB")) }
        Task { @MainActor in
            defer { try? h.close() }
            var offset = 0
            try? h.seek(toOffset: 0)
            repeat {
                let data = (try? h.read(upToCount: piece)) ?? Data()
                emit(.piece(id: id, offset: offset, total: Int(size), data: data))
                offset += data.count
                if data.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(15))
            } while offset < Int(size)
        }
    }

    /// Pieces of a file coming from the phone, collected in a temporary file and moved into place when whole.
    @MainActor private static var incoming: [String: (url: URL, got: Int)] = [:]

    @MainActor static func receive(_ id: String, _ path: String, _ offset: Int, _ total: Int, _ data: Data, _ emit: (Message) -> Void) {
        let temp = FileManager.default.temporaryDirectory.appending(path: "bit-upload-" + id.filter { $0.isLetter || $0.isNumber || $0 == "-" })
        if offset == 0 {
            try? FileManager.default.removeItem(at: temp)
            FileManager.default.createFile(atPath: temp.path, contents: nil)
            incoming[id] = (temp, 0)
        }
        guard total <= limit, var got = incoming[id], let h = try? FileHandle(forWritingTo: got.url) else { return }
        try? h.seek(toOffset: UInt64(offset))
        try? h.write(contentsOf: data)
        try? h.close()
        got.got += data.count
        incoming[id] = got
        guard got.got >= total else { return }
        incoming[id] = nil
        let name = (path as NSString).lastPathComponent, folder = (path as NSString).deletingLastPathComponent
        guard !name.isEmpty, !name.hasPrefix("."), let dir = url(folder) else {
            try? FileManager.default.removeItem(at: temp)
            return emit(.failed(id: id, reason: "Can't put it there"))
        }
        // Never overwrites: a name that's taken gets a number.
        var dest = dir.appending(path: name), n = 2
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appending(path: "\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        do {
            try FileManager.default.moveItem(at: temp, to: dest)
            emit(.piece(id: id, offset: total, total: total, data: Data()))
            emit(.listing(path: folder, entries: list(folder)))
        } catch {
            emit(.failed(id: id, reason: error.localizedDescription))
        }
    }
}
#endif

#if os(iOS)
import QuickLook

/// A download or upload in progress, or finished.
struct Transfer: Equatable {
    var name: String
    var done = 0
    var total = 0
    var url: URL?
    var error: String?
}

extension Store {
    func browse(_ path: String) { send(.browse(path: path)) }

    /// Downloads a file into Caches; its transfer gets a url once it's all there.
    func download(_ path: String) -> String {
        let id = UUID().uuidString
        transfers[id] = Transfer(name: (path as NSString).lastPathComponent)
        send(.download(id: id, path: path))
        return id
    }

    /// Sends a file to a folder on the Desktop, in pieces.
    func upload(_ file: File, to folder: String) {
        guard let data = file.data else { return }
        let id = UUID().uuidString, path = folder.isEmpty ? file.name : folder + "/" + file.name
        transfers[id] = Transfer(name: file.name, total: data.count)
        uploads.insert(id)
        Task { @MainActor in
            var offset = 0
            repeat {
                let end = min(offset + Desk.piece, data.count)
                send(.upload(id: id, path: path, offset: offset, total: data.count, data: data.subdata(in: offset..<end)))
                offset = end
                transfers[id]?.done = offset
                try? await Task.sleep(for: .milliseconds(15))
            } while offset < data.count
        }
    }

    func arrived(_ id: String, _ offset: Int, _ total: Int, _ data: Data) {
        guard var t = transfers[id] else { return }
        if uploads.contains(id) {
            // The Mac says the whole upload landed.
            if offset >= total { uploads.remove(id); t.done = total; t.total = total; t.url = nil; transfers[id] = t }
            return
        }
        let dir = URL.cachesDirectory.appending(path: "downloads/\(id)")
        let url = dir.appending(path: t.name)
        if offset == 0 {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if !data.isEmpty, let h = try? FileHandle(forWritingTo: url) {
            try? h.seek(toOffset: UInt64(offset))
            try? h.write(contentsOf: data)
            try? h.close()
        }
        t.total = total
        t.done = max(t.done, offset + data.count)
        if t.done >= total { t.url = url }
        transfers[id] = t
    }
}

/// One folder on the Mac's Desktop: folders open as pages, files open in a preview you can save or share.
struct Files: View {
    static let prefix = "files:"
    let path: String
    let open: (String) -> Void

    @State private var viewing: URL?
    @State private var waiting: String?
    @State private var source: Source?
    @State private var error: String?
    @State private var slow = false
    private var store: Store { .shared }

    private var entries: [DeskItem]? { store.listings[path] ?? nil }
    private var title: String { path.isEmpty ? "Desktop" : (path as NSString).lastPathComponent }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let entries {
                    if entries.isEmpty {
                        Text("Empty").foregroundStyle(Color.faint).padding(.top, 40)
                    }
                    ForEach(entries) { e in row(e) }
                } else if store.listings[path] != nil {
                    Text("Can't open this folder").foregroundStyle(Color.faint).padding(.top, 40)
                } else if slow {
                    // A host from before the file browser doesn't know what's being asked.
                    Text("Your Mac isn't answering. Bit's host there may need a restart to have files.")
                        .multilineTextAlignment(.center).foregroundStyle(Color.faint).padding(.top, 40)
                } else {
                    ProgressView().padding(.top, 40)
                }
            }
            .column()
            .padding(.vertical, Space.s)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .background(Color.surface.ignoresSafeArea())
        .refreshable { store.browse(path) }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu { Sources(source: $source) } label: { glyph("square.and.arrow.up", Color.ink) }
                    .accessibilityLabel("Upload")
            }
        }
        .modifier(Pick(source: $source, add: { store.upload($0, to: path) }, fail: { error = $0 }))
        .safeAreaBar(edge: .bottom) { progress }
        .quickLookPreview($viewing)
        .alert("Couldn't do that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
        .onAppear { store.browse(path) }
        .task {
            try? await Task.sleep(for: .seconds(6))
            slow = true
        }
        .onChange(of: waiting.flatMap { store.transfers[$0] }) { _, t in
            guard let t else { return }
            if let e = t.error { error = e; waiting = nil } else if let url = t.url { viewing = url; waiting = nil }
        }
    }

    private func row(_ e: DeskItem) -> some View {
        let full = path.isEmpty ? e.name : path + "/" + e.name
        return Button {
            if e.folder { open(Files.prefix + full) } else if waiting == nil { waiting = store.download(full) }
        } label: {
            HStack(spacing: Space.m) {
                Image(systemName: e.folder ? "folder" : Files.icon(e.name))
                    .font(.system(size: 18))
                    .foregroundStyle(e.folder ? Color.brand : Color.faint)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.name).foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle)
                    if let detail = Files.detail(e) { Text(detail).font(.footnote).foregroundStyle(Color.faint) }
                }
                Spacer(minLength: 0)
                if e.folder { Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.faint) }
            }
            .padding(.horizontal, Space.xs)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.tap)
    }

    /// The download or uploads still going, as a bar at the bottom.
    @ViewBuilder private var progress: some View {
        let going = store.transfers.values.filter { $0.error == nil && $0.done < $0.total }
        if let t = going.first {
            HStack(spacing: Space.m) {
                Text(t.name).lineLimit(1).truncationMode(.middle).foregroundStyle(Color.ink)
                Spacer(minLength: 0)
                Text(Files.size(Int64(t.done)) + " of " + Files.size(Int64(t.total))).font(.footnote).monospacedDigit().foregroundStyle(Color.faint)
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, Space.margin)
            .padding(.bottom, Space.xs)
        }
    }

    static func detail(_ e: DeskItem) -> String? {
        let date = e.modified.map { $0.formatted(.relative(presentation: .named)) }
        if e.folder { return date }
        return [e.size.map(size), date].compactMap { $0 }.joined(separator: " · ")
    }

    static func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    static func icon(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "svg", "tiff": "photo"
        case "pdf": "doc.richtext"
        case "mov", "mp4", "m4v": "film"
        case "mp3", "m4a", "wav", "aiff": "waveform"
        case "zip", "gz", "tar", "rar", "7z": "doc.zipper"
        case "swift", "ts", "js", "py", "json", "html", "css", "sh", "md", "yml", "yaml", "toml": "chevron.left.forwardslash.chevron.right"
        default: "doc"
        }
    }
}
#endif
