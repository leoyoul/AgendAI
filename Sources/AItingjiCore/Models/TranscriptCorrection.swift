import CryptoKit
import Foundation

public struct TranscriptChange: Codable, Equatable, Hashable, Sendable {
    public var from: String
    public var to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

public struct TranscriptCorrectionSegment: Equatable, Sendable {
    public var segmentID: String
    public var correctedText: String
    public var originalText: String
    public var changes: [TranscriptChange]

    public init(segmentID: String, correctedText: String, originalText: String, changes: [TranscriptChange]) {
        self.segmentID = segmentID
        self.correctedText = correctedText
        self.originalText = originalText
        self.changes = changes
    }
}

public struct TranscriptCorrectionVersion: Equatable, Sendable {
    public let id: String
    public let sourceFingerprint: String
    public let modelName: String
    public let segments: [TranscriptCorrectionSegment]
    public let markdown: String?

    public var changes: [TranscriptChange] { segments.flatMap(\.changes) }

    public func applying(to source: [TranscriptSegment]) -> [TranscriptSegment] {
        guard sourceFingerprint == TranscriptCorrectionSource.fingerprint(source) else { return source }
        let revised = Dictionary(uniqueKeysWithValues: segments.map { ($0.segmentID, $0.correctedText) })
        return source.map { original in
            guard !original.isManual, let text = revised[original.id] else { return original }
            var segment = original
            segment.finalText = text
            return segment
        }
    }
}

public enum TranscriptCorrectionSource {
    public static func ordered(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.sorted { ($0.startMs, $0.endMs, $0.id) < ($1.startMs, $1.endMs, $1.id) }
    }

    public static func text(_ segment: TranscriptSegment) -> String {
        segment.finalText.isEmpty ? segment.rawText : segment.finalText
    }

    public static func fingerprint(_ segments: [TranscriptSegment]) -> String {
        var hash = SHA256()
        for segment in ordered(segments) {
            for field in [segment.id, String(segment.startMs), String(segment.endMs),
                          segment.rawText, segment.finalText, segment.isManual ? "1" : "0"] {
                hash.update(data: Data("\(field.utf8.count):".utf8))
                hash.update(data: Data(field.utf8))
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
