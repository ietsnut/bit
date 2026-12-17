import AudioToolbox
import Foundation

/// Small, soft cues: the mic turning on and off, a message going out, an agent finishing.
/// They're made here as short sine tones and played as system sounds, so they mix with music and follow the silent switch.
enum Sound: String, CaseIterable {
    case on, off, sent, ping

    func play() {
        guard !ProcessInfo.processInfo.arguments.contains("-demo"), let id = Sound.ids[self] else { return }
        AudioServicesPlaySystemSound(id)
    }

    /// A note: when it starts, its pitch (gliding to `to`), how long it rings and how loud.
    private struct Note { var at: Double; var hz: Double; var to: Double? = nil; var length: Double; var gain: Double }

    private var notes: [Note] {
        switch self {
        case .on: [Note(at: 0, hz: 659, length: 0.09, gain: 0.22), Note(at: 0.07, hz: 988, length: 0.14, gain: 0.2)]
        case .off: [Note(at: 0, hz: 988, length: 0.09, gain: 0.2), Note(at: 0.07, hz: 659, length: 0.14, gain: 0.22)]
        case .sent: [Note(at: 0, hz: 560, to: 940, length: 0.12, gain: 0.2)]
        case .ping: [Note(at: 0, hz: 784, length: 0.35, gain: 0.18), Note(at: 0.1, hz: 1175, length: 0.5, gain: 0.15)]
        }
    }

    private static let ids: [Sound: SystemSoundID] = {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "sounds")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var ids: [Sound: SystemSoundID] = [:]
        for s in Sound.allCases {
            let url = folder.appending(path: "\(s.rawValue)-1.wav")
            if !FileManager.default.fileExists(atPath: url.path) { try? s.wav().write(to: url, options: .atomic) }
            var id: SystemSoundID = 0
            if AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr { ids[s] = id }
        }
        return ids
    }()

    /// 16-bit mono PCM: each note a sine with a hint of its octave, a 4 ms fade in and an exponential fade out.
    private func wav() -> Data {
        let rate = 44100.0
        let end = notes.map { $0.at + $0.length }.max() ?? 0
        var samples = [Double](repeating: 0, count: Int(end * rate) + 1)
        for n in notes {
            let start = Int(n.at * rate), count = Int(n.length * rate)
            var phase = 0.0
            for i in 0..<count where start + i < samples.count {
                let t = Double(i) / rate, p = t / n.length
                let hz = n.to.map { n.hz + ($0 - n.hz) * (1 - pow(1 - p, 2)) } ?? n.hz
                phase += 2 * .pi * hz / rate
                let envelope = min(1, t / 0.004) * exp(-5 * p) * (1 - p)
                samples[start + i] += n.gain * envelope * (sin(phase) + 0.15 * sin(2 * phase))
            }
        }
        var data = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); put(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate) * 2); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(bytes)
        for s in samples { put(Int16(max(-1, min(1, s)) * 32767)) }
        return data
    }
}
