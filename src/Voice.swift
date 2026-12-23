import AVFoundation
import Speech
import SwiftUI

/// Dictation into the draft with Apple's on-device SpeechAnalyzer, on the iPhone and the Mac.
/// It keeps one session open through pauses until you stop it, so nothing is dropped between sentences.
@MainActor @Observable
final class Voice {
    var on = false
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var analyzer: SpeechAnalyzer?
    @ObservationIgnored private var input: AsyncStream<AnalyzerInput>.Continuation?
    @ObservationIgnored private var reading: Task<Void, Never>?

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    func start(_ heard: @escaping (String) -> Void, failed: @escaping (String) -> Void) async {
        stop()
        guard await AVAudioApplication.requestRecordPermission() else {
            return failed("Allow the microphone for Bit in Settings.")
        }
        on = true
        // What's playing would end up in the dictation.
        Player.shared.pause()
        do {
            var locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
            if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
            guard let locale else {
                throw Failure(errorDescription: "Dictation isn't available in this language.")
            }
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            // The first time, the language model downloads; after that it's on the device.
            if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await install.downloadAndInstall()
            }
            guard on else { return }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw Failure(errorDescription: "Dictation isn't available right now.")
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()

            #if os(iOS)
            // Taking the microphone silences other sounds; let the start tone finish first.
            try? await Task.sleep(for: .milliseconds(200))
            guard on else { return }
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            #endif
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let from = node.outputFormat(forBus: 0)
            guard let converter = AVAudioConverter(from: from, to: format) else {
                throw Failure(errorDescription: "The microphone's audio can't be read.")
            }
            node.installTap(onBus: 0, bufferSize: 1024, format: from, block: Self.tap(converter, format, input))
            engine.prepare()
            try engine.start()
            try await analyzer.start(inputSequence: stream)

            self.engine = engine
            self.analyzer = analyzer
            self.input = input
            guard on else { return stop() }
            // Finished stretches are kept; the one being spoken is replaced as the guess improves.
            reading = Task { [weak self] in
                var kept = ""
                do {
                    for try await result in transcriber.results {
                        guard let self, self.on else { return }
                        let text = String(result.text.characters)
                        if result.isFinal {
                            kept = Self.join(kept, text)
                            heard(kept)
                        } else {
                            heard(Self.join(kept, text))
                        }
                    }
                } catch {}
            }
        } catch {
            stop()
            failed(error.localizedDescription)
        }
    }

    /// Stops listening but lets the transcriber finish the words it's still working on, for at most a few seconds.
    func finish() async {
        guard on, let analyzer else { return stop() }
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        input?.finish()
        input = nil
        let reading = reading
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.stop() }
        }
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await reading?.value
        timeout.cancel()
        stop()
    }

    func stop() {
        guard on || engine != nil else { return }
        on = false
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        input?.finish()
        input = nil
        reading?.cancel()
        reading = nil
        let analyzer = self.analyzer
        self.analyzer = nil
        Task { await analyzer?.cancelAndFinishNow() }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    nonisolated private static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespaces), b = b.trimmingCharacters(in: .whitespaces)
        return a.isEmpty ? b : b.isEmpty ? a : a + " " + b
    }

    /// Converts the microphone's audio to what the analyzer wants and feeds it in, off the main thread.
    nonisolated private static func tap(_ converter: AVAudioConverter, _ format: AVAudioFormat, _ input: AsyncStream<AnalyzerInput>.Continuation) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { buffer, _ in
            let ratio = format.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed {
                    status.pointee = .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, out.frameLength > 0 { input.yield(AnalyzerInput(buffer: out)) }
        }
    }
}
