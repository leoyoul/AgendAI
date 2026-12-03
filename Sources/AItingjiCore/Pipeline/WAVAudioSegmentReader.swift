import Foundation

public enum WAVAudioSegmentReaderError: Error, Equatable, Sendable {
    case fileTooSmall
    case unsupportedFormat
    case missingDataChunk
    case truncatedFile
}

public enum WAVAudioSegmentReader {
    private struct Metadata { let rate: Int; let channels: Int; let dataOffset: UInt64; let dataSize: UInt64 }

    public static func durationMs(from url: URL) throws -> Int {
        let m = try metadata(url)
        let frames = m.dataSize / UInt64(m.channels * 2)
        return Int(frames * 1_000 / UInt64(m.rate))
    }

    public static func readChunk(from url: URL, startMs: Int, endMs: Int, sequence: Int) throws -> AudioChunk {
        try readChunkStreaming(from: url, startMs: startMs, endMs: endMs, sequence: sequence)
    }

    public static func readChunkStreaming(from url: URL, startMs: Int, endMs: Int, sequence: Int) throws -> AudioChunk {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let m = try metadata(handle, fileSize: fileSize(url))
        let frameBytes = UInt64(m.channels * 2), frames = m.dataSize / frameBytes
        let startFrame = min(frames, UInt64(max(0, startMs)) * UInt64(m.rate) / 1_000)
        let endFrame = min(frames, UInt64(max(max(0, startMs), endMs)) * UInt64(m.rate) / 1_000)
        let byteCount = Int((endFrame - startFrame) * frameBytes)
        try handle.seek(toOffset: m.dataOffset + startFrame * frameBytes)
        let bytes = try handle.read(upToCount: byteCount) ?? Data()
        guard bytes.count == byteCount else { throw WAVAudioSegmentReaderError.truncatedFile }
        let sampleCount = bytes.count / 2
        let samples = (0..<sampleCount).map { Float(bytes.readInt16LE(at: $0 * 2)) / Float(Int16.max) }
        let start = Int(startFrame * 1_000 / UInt64(m.rate))
        let end = start + Int(UInt64(sampleCount / m.channels) * 1_000 / UInt64(m.rate))
        return AudioChunk(sequence: sequence, startMs: start, endMs: end, samples: samples,
                          format: AudioFormatDescription(sampleRate: Double(m.rate), channels: m.channels))
    }

    public static func forEachChunk(from url: URL, chunkDurationMs: Int, startingSequence: Int = 1,
                                    _ body: (AudioChunk) throws -> Void) throws {
        precondition(chunkDurationMs > 0)
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let m = try metadata(handle, fileSize: fileSize(url))
        let frames = m.dataSize / UInt64(m.channels * 2)
        let totalMs = Int(frames * 1_000 / UInt64(m.rate))
        var start = 0, sequence = startingSequence
        while start < totalMs {
            let chunk = try readChunkStreaming(from: url, startMs: start, endMs: min(totalMs, start + chunkDurationMs), sequence: sequence)
            try body(chunk); start = chunk.endMs; sequence += 1
        }
    }

    public static func readChunks(from url: URL, chunkDurationMs: Int, startingSequence: Int = 1) throws -> [AudioChunk] {
        precondition(chunkDurationMs > 0)
        var chunks: [AudioChunk] = []
        try forEachChunk(from: url, chunkDurationMs: chunkDurationMs, startingSequence: startingSequence) { chunks.append($0) }
        return chunks
    }

    private static func fileSize(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private static func metadata(_ url: URL) throws -> Metadata {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        return try metadata(h, fileSize: fileSize(url))
    }

    private static func metadata(_ h: FileHandle, fileSize: UInt64) throws -> Metadata {
        try h.seek(toOffset: 0)
        let head = try h.read(upToCount: 12) ?? Data()
        guard head.count == 12 else { throw WAVAudioSegmentReaderError.fileTooSmall }
        guard head.ascii(0, 4) == "RIFF", head.ascii(8, 4) == "WAVE" else { throw WAVAudioSegmentReaderError.unsupportedFormat }
        let riffEnd = UInt64(head.u32(4)) + 8
        guard riffEnd <= fileSize else { throw WAVAudioSegmentReaderError.truncatedFile }
        var offset: UInt64 = 12, format: UInt16?, channels = 0, rate = 0, bits = 0
        while offset + 8 <= riffEnd {
            try h.seek(toOffset: offset)
            guard let ch = try h.read(upToCount: 8), ch.count == 8 else { throw WAVAudioSegmentReaderError.truncatedFile }
            let id = ch.ascii(0, 4), size = UInt64(ch.u32(4)), content = offset + 8
            guard content + size <= riffEnd, content + size <= fileSize else { throw WAVAudioSegmentReaderError.truncatedFile }
            if id == "fmt " {
                guard size >= 16 else { throw WAVAudioSegmentReaderError.unsupportedFormat }
                let fmt = try h.read(upToCount: 16) ?? Data()
                guard fmt.count == 16 else { throw WAVAudioSegmentReaderError.truncatedFile }
                format = fmt.u16(0); channels = Int(fmt.u16(2)); rate = Int(fmt.u32(4)); bits = Int(fmt.u16(14))
            } else if id == "data" {
                guard let format, format == 1, channels == 1, rate > 0, bits == 16 else { throw WAVAudioSegmentReaderError.unsupportedFormat }
                guard size % UInt64(channels * 2) == 0 else { throw WAVAudioSegmentReaderError.truncatedFile }
                return Metadata(rate: rate, channels: channels, dataOffset: content, dataSize: size)
            }
            offset = content + size + (size % 2)
        }
        throw WAVAudioSegmentReaderError.missingDataChunk
    }
}

private extension Data {
    func ascii(_ offset: Int, _ count: Int) -> String { String(decoding: self[offset..<(offset + count)], as: UTF8.self) }
    func u16(_ offset: Int) -> UInt16 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian } }
    func u32(_ offset: Int) -> UInt32 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian } }
    func readInt16LE(at offset: Int) -> Int16 { Int16(bitPattern: u16(offset)) }
}
