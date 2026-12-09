import Foundation

public enum WAVAudioSegmentReaderError: LocalizedError, Equatable, Sendable {
    case fileTooSmall
    case unsupportedFormat
    case missingDataChunk
    case truncatedFile

    public var errorDescription: String? {
        switch self {
        case .fileTooSmall: "录音文件不完整。"
        case .unsupportedFormat: "录音格式不受支持，需要 16 位单声道 PCM WAV。"
        case .missingDataChunk: "WAV 录音缺少音频数据。"
        case .truncatedFile: "WAV 录音数据不完整。"
        }
    }
}

public enum WAVAudioSegmentReader {
    private struct Metadata: Sendable { let rate: Int; let channels: Int; let dataOffset: UInt64; let dataSize: UInt64 }

    struct UploadFile: Sendable {
        private let url: URL
        private let metadata: Metadata

        init(url: URL) throws {
            self.url = url
            metadata = try WAVAudioSegmentReader.metadata(url)
        }

        var sampleRate: UInt64 { UInt64(metadata.rate) }
        var frameCount: UInt64 { metadata.dataSize / 2 }

        func milliseconds(at frame: UInt64) -> Int {
            Int((frame * 1_000 + sampleRate / 2) / sampleRate)
        }

        func wavData(for frames: Range<UInt64>, measureLevel: Bool) throws -> (Data, PCMAudioLevel?) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let byteCount = Int(frames.count * 2)
            try handle.seek(toOffset: metadata.dataOffset + frames.lowerBound * 2)
            let pcm = try handle.read(upToCount: byteCount) ?? Data()
            guard pcm.count == byteCount else { throw WAVAudioSegmentReaderError.truncatedFile }
            return (WAVEncoder.wrapPCM16Mono(pcm, sampleRate: UInt32(sampleRate)), measureLevel ? PCMAudioLevel(pcm: pcm) : nil)
        }
    }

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
        if head.allSatisfy({ $0 == 0 }), fileSize >= 44 {
            // 旧版可能留下全零占位头。按当时的录音规格读取 PCM，保留原文件。
            try h.seek(toOffset: 0)
            let header = try h.read(upToCount: 44) ?? Data()
            if header.count == 44, header.allSatisfy({ $0 == 0 }) {
                guard (fileSize - 44).isMultiple(of: 2) else { throw WAVAudioSegmentReaderError.truncatedFile }
                return Metadata(rate: 16_000, channels: 1, dataOffset: 44, dataSize: fileSize - 44)
            }
        }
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
                guard let format, format == 1, channels == 1, rate > 0,
                      rate <= Int(UInt32.max / 2), bits == 16 else { throw WAVAudioSegmentReaderError.unsupportedFormat }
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
