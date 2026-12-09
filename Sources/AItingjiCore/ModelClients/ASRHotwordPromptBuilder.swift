import Foundation

public enum ASRHotwordPromptBuilder {
    public static let defaultLimit = 120
    public static let hardLimit = 256

    public static func limit(_ value: Int?) -> Int {
        min(hardLimit, max(0, value ?? defaultLimit))
    }

    public static func build(entries: [TerminologyEntry], maxCharacters: Int = defaultLimit) -> String {
        var prompt = ""
        var seen = Set<String>()
        let budget = limit(maxCharacters)
        for entry in entries where entry.isActive && entry.asrHotword {
            let word = entry.canonicalName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !word.isEmpty, seen.insert(word.lowercased()).inserted else { continue }
            let next = prompt.isEmpty ? word : prompt + "、" + word
            if next.unicodeScalars.count <= budget { prompt = next }
        }
        return prompt
    }

    public static func isEcho(_ text: String, of prompt: String) -> Bool {
        func normalized(_ value: String) -> String {
            String(value.lowercased().filter { $0.isLetter || $0.isNumber })
        }

        let clean = normalized(text)
        guard !clean.isEmpty else { return false }
        if clean == normalized(prompt) { return true }
        let words = prompt.split(separator: "、").map { normalized(String($0)) }
            .filter { $0.count >= 2 }.sorted { $0.count > $1.count }
        var remaining = clean[...]
        var matched = 0
        var count = 0
        var unmatchedRun = 0
        var longestUnmatchedRun = 0
        while !remaining.isEmpty {
            if let word = words.first(where: { remaining.hasPrefix($0) }) {
                matched += word.count
                count += 1
                unmatchedRun = 0
                remaining = remaining.dropFirst(word.count)
            } else {
                unmatchedRun += 1
                longestUnmatchedRun = max(longestUnmatchedRun, unmatchedRun)
                remaining = remaining.dropFirst()
            }
        }
        return count >= 2 && longestUnmatchedRun <= 3 && Double(matched) / Double(clean.count) >= 0.65
    }
}

struct PCMAudioLevel {
    var rmsDBFS: Double
    var peak: Double
    var activeFrameRatio: Double

    var isQuiet: Bool {
        rmsDBFS < -50 && (peak < 0.01 || activeFrameRatio < 0.001 && peak < 0.04)
    }

    init(pcm: Data) {
        let frameCount = pcm.count / 2
        var sumSquares = 0.0
        var peak = 0
        var activeFrames = 0
        pcm.withUnsafeBytes { bytes in
            for index in 0..<frameCount {
                let raw = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                let amplitude = abs(Int(Int16(littleEndian: raw)))
                sumSquares += Double(amplitude * amplitude)
                peak = max(peak, amplitude)
                if amplitude >= 328 { activeFrames += 1 }
            }
        }
        self.peak = Double(peak) / 32_768
        activeFrameRatio = Double(activeFrames) / Double(max(1, frameCount))
        let rms = sqrt(sumSquares / Double(max(1, frameCount))) / 32_768
        rmsDBFS = rms > 0 ? 20 * log10(rms) : -.infinity
    }
}
