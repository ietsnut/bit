#if os(macOS)
import CryptoKit
import Foundation
import Network
import ServiceManagement

/// The Mac app's own line to the background host: a WebSocket on 127.0.0.1, sealed with the same key as the relay.
/// The host runs as its own process (`Bit --host`, a launch agent), so quitting or updating the app never stops a running agent.
@MainActor
final class Local {
    static let port: UInt16 = 47823
    static let url = URL(string: "ws://127.0.0.1:\(port)")!

    var onMessage: (Relay.Envelope) -> Void = { _ in }
    var onOpen: () -> Void = {}
    var key: SymmetricKey
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]

    init(key: SymmetricKey) {
        self.key = key
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 1 << 25
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Local.port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c) } }
        l.start(queue: .main)
        listener = l
    }

    func send(_ m: Message) {
        guard !clients.isEmpty, let data = Relay.seal(m, key) else { return }
        for c in clients.values { write(c, data, .binary) }
    }

    private func accept(_ c: NWConnection) {
        let id = ObjectIdentifier(c)
        clients[id] = c
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    self?.write(c, Data("mac:1".utf8), .text)
                    self?.onOpen()
                case .failed, .cancelled:
                    self?.clients[id] = nil
                default: break
                }
            }
        }
        c.start(queue: .main)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, context, _, error in
            Task { @MainActor in
                guard let self else { return }
                if error != nil { c.cancel(); self.clients[ObjectIdentifier(c)] = nil; return }
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if meta?.opcode == .close { c.cancel(); self.clients[ObjectIdentifier(c)] = nil; return }
                if meta?.opcode == .binary, let data { for e in Relay.open(data, self.key)?.each ?? [] { self.onMessage(e) } }
                self.receive(c)
            }
        }
    }

    private func write(_ c: NWConnection, _ data: Data, _ op: NWProtocolWebSocket.Opcode) {
        let meta = NWProtocolWebSocket.Metadata(opcode: op)
        c.send(content: data, contentContext: NWConnection.ContentContext(identifier: "m", metadata: [meta]), isComplete: true, completion: .contentProcessed { _ in })
    }
}

/// `Bit --host`: the headless half of the Mac app. One per Mac; it keeps the agents and the relay going.
enum Daemon {
    static func run() -> Never {
        let folder = Adapters.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.appending(path: "host.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { exit(0) }
        let key = Key.load() ?? {
            let k = SymmetricKey(size: .bits256)
            Key.save(k)
            return k
        }()
        _ = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Agents run on this Mac")
        MainActor.assumeIsolated {
            Host.shared = Host(key: key)
        }
        RunLoop.main.run()
        exit(0)
    }

    /// The launch agent that runs `Bit --host`: macOS starts it at login and restarts it if it stops.
    static let service = SMAppService.agent(plistName: "com.mulholland.bit.host.plist")

    /// Registers the host once; after that macOS keeps it running on its own.
    static func start() {
        if service.status != .enabled { try? service.register() }
    }

    /// `Bit --register-host`, for install.sh: registers the host afresh, which loads it in launchd and starts it,
    /// for when macOS lists it as enabled but never loaded it.
    static func reregister() -> Never {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            try? await service.unregister()
            do { try service.register() } catch { FileHandle.standardError.write(Data("Couldn't register the host: \(error.localizedDescription)\n".utf8)) }
            done.signal()
        }
        done.wait()
        exit(service.status == .enabled ? 0 : 1)
    }
}
#endif
