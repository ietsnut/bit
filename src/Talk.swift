import AVFoundation
import Foundation
import WebRTC
#if os(iOS)
import CallKit
import UIKit
#endif

/// The audio side of a call, over WebRTC straight to OpenAI. This device makes an offer, the Mac turns it into a call
/// and hands back the answer; WebRTC then carries the microphone up and the voice down, with its own echo cancellation.
@MainActor @Observable
final class Talk {
    static let shared = Talk()
    /// Where the call is, as the Mac reports it: `connecting`, `live`, or nil.
    var state: String?
    /// This device placed the call, so it's the one with the microphone open.
    private(set) var active = false
    var muted = false {
        didSet { track?.isEnabled = !muted }
    }
    @ObservationIgnored private var peer: RTCPeerConnection?
    @ObservationIgnored private var track: RTCAudioTrack?
    @ObservationIgnored private var channel: RTCDataChannel?
    @ObservationIgnored private var offered = false
    @ObservationIgnored private let watcher = Watcher()

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()

    #if os(macOS)
    /// On the Mac a call is just the window and its microphone.
    func call() {
        guard state == nil, !active else { return hangUp() }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else { return }
            start()
        }
    }

    func hangUp() {
        Store.shared.send(.hangup)
        stop()
    }
    #endif

    func changed(_ s: String?) {
        state = s
        #if os(iOS)
        Dial.shared.changed(s)
        #else
        if s == nil { stop() }
        #endif
    }

    /// Opens the connection and sends the offer to the Mac once its network candidates are gathered.
    func start() {
        guard peer == nil else { return }
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherOnce
        let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Talk.factory.peerConnection(with: config, constraints: none, delegate: watcher) else { return }
        let t = Talk.factory.audioTrack(with: Talk.factory.audioSource(with: none), trackId: "mic")
        pc.add(t, streamIds: ["bit"])
        channel = pc.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
        peer = pc
        track = t
        active = true
        offered = false
        watcher.gathered = { Task { @MainActor in Talk.shared.offer() } }
        pc.offer(for: RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true"], optionalConstraints: nil)) { sdp, _ in
            guard let sdp else { return }
            pc.setLocalDescription(sdp) { _ in }
        }
        // Gathering can wait on slow interfaces; what's there after two seconds is plenty.
        Task {
            try? await Task.sleep(for: .seconds(2))
            if peer === pc { offer() }
        }
    }

    private func offer() {
        guard !offered, let sdp = peer?.localDescription?.sdp else { return }
        offered = true
        Store.shared.send(.offer(sdp: sdp))
    }

    func answered(_ sdp: String) {
        peer?.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { _ in }
    }

    func stop() {
        peer?.close()
        peer = nil
        track = nil
        channel = nil
        active = false
        muted = false
    }

    /// WebRTC reports from its own threads; only finished candidate gathering matters here.
    private final class Watcher: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
        var gathered: () -> Void = {}
        func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceGatheringState) { if state == .complete { gathered() } }
        func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
        func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
        func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
        func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
        func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
        func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
        func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
        func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    }
}

#if os(iOS)
/// Makes calling Bit a real phone call: the system call screen, Recents, and the lock screen.
@MainActor
final class Dial: NSObject, CXProviderDelegate {
    static let shared = Dial()
    private let provider: CXProvider
    private let controller = CXCallController()
    private var current: UUID?

    override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        config.includesCallsInRecents = true
        config.iconTemplateImageData = UIImage(named: "Mark")?.pngData()
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: .main)
        // CallKit owns the audio session; WebRTC starts its audio when CallKit hands it over.
        RTCAudioSession.sharedInstance().useManualAudio = true
        RTCAudioSession.sharedInstance().isAudioEnabled = false
    }

    func call() {
        guard current == nil else { return hangUp() }
        let id = UUID()
        current = id
        let handle = CXHandle(type: .generic, value: "Bit")
        controller.request(CXTransaction(action: CXStartCallAction(call: id, handle: handle))) { [weak self] error in
            if error != nil { Task { @MainActor in self?.current = nil } }
        }
    }

    func hangUp() {
        guard let current else { return }
        controller.request(CXTransaction(action: CXEndCallAction(call: current))) { _ in }
    }

    /// The Mac's side of the call moved along.
    func changed(_ s: String?) {
        guard let current else { return }
        if s == "live" { provider.reportOutgoingCall(with: current, connectedAt: nil) }
        if s == nil {
            provider.reportCall(with: current, endedAt: nil, reason: .remoteEnded)
            self.current = nil
            Talk.shared.stop()
        }
    }

    private static func prepare() {
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        try? session.setConfiguration(config)
        session.unlockForConfiguration()
    }

    // MARK: CXProviderDelegate

    nonisolated func providerDidReset(_ provider: CXProvider) {
        Task { @MainActor in
            current = nil
            Talk.shared.stop()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        Task { @MainActor in
            Dial.prepare()
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
            Talk.shared.start()
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        Task { @MainActor in
            Dial.prepare()
            Talk.shared.start()
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        Task { @MainActor in
            Store.shared.send(.hangup)
            Talk.shared.stop()
            current = nil
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        Task { @MainActor in
            Talk.shared.muted = action.isMuted
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = true
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
    }
}
#endif
