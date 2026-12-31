import Foundation
import FreefallClient

/// All audio stays in memory on this Mac. The planner only gets the words
/// after the wake phrase, and only from a final, complete utterance.
enum HandsFreeRequest {
    static func command(_ transcript: String) -> String? {
        // Dictation can split the name into two words or add punctuation.
        let line = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix = line.range(of: #"^free\s*fall(?:[\s,.:!?…–—-]+)"#,
                                      options: [.regularExpression, .caseInsensitive]) else { return nil }
        let text = String(line[prefix.upperBound...])
        return text.contains(where: { $0.isLetter || $0.isNumber }) ? text : nil
    }
}

/// MicStreamer emits 40 ms chunks of 24 kHz mono PCM16. Keep a little lead-in
/// so the first consonant survives the start threshold. Never send a fragment
/// of an overlong recording (including its tail) as a complete request.
struct HandsFreeSegmenter {
    enum Event: Equatable { case utterance(Data), tooLong }
    private var lead: [Data] = []
    private var audio = Data()
    private var voiced = 0
    private var quiet = 0
    private var dropping = false
    private var background = 0.001
    private var peak = 0.0

    mutating func push(_ chunk: Data) -> Event? {
        guard chunk.count == 1920 else { return nil }
        let level = chunk.withUnsafeBytes { bytes -> Double in
            var sum = 0.0
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                let sample = Double(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)) / 32768
                sum += sample * sample
            }
            return (sum / 960).squareRoot()
        }
        let threshold = max(0.005, background * 3)
        if audio.isEmpty && !dropping {
            lead.append(chunk)
            if lead.count > 9 { lead.removeFirst() }
            if level < threshold {
                background += (level - background) * 0.05
                voiced = 0
                return nil
            }
            voiced += 1
            guard voiced >= 3 else { return nil }
            for part in lead { audio.append(part) }
            lead.removeAll()
            peak = level
            return nil
        }
        peak = max(level, peak * 0.98)
        quiet = level < max(threshold * 0.75, peak * 0.10) ? quiet + 1 : 0
        if !dropping { audio.append(chunk) }
        if quiet >= 20 {
            defer { self = HandsFreeSegmenter() }
            return dropping ? nil : .utterance(audio)
        }
        if audio.count >= 30 * 48_000 {
            audio = Data()
            dropping = true
            return .tooLong
        }
        return nil
    }
}
