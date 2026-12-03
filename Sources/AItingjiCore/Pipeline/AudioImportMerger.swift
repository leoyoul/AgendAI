@preconcurrency import AVFoundation
import Foundation

public struct AudioImportMergeResult: Equatable, Sendable {
    public var canonicalURL: URL
    public var clipDurationsMs: [Int]
    public var totalDurationMs: Int

    public init(canonicalURL: URL, clipDurationsMs: [Int], totalDurationMs: Int) {
        self.canonicalURL = canonicalURL
        self.clipDurationsMs = clipDurationsMs
        self.totalDurationMs = totalDurationMs
    }
}

public struct AudioImportMergeProgress: Equatable, Sendable {
    public var currentPartIndex: Int
    public var completedDurationMs: Int
    public var totalDurationMs: Int
    public init(currentPartIndex: Int, completedDurationMs: Int, totalDurationMs: Int) {
        self.currentPartIndex = currentPartIndex
        self.completedDurationMs = completedDurationMs
        self.totalDurationMs = totalDurationMs
    }
}

public enum AudioImportMergerError: Error, Equatable, LocalizedError, Sendable {
    case noParts
    case unreadable(String)
    case noAudioTrack(String)
    case decodingFailed(String)
    case outputTooLarge

    public var errorDescription: String? {
        switch self {
        case .noParts: "没有可合并的音频文件"
        case .unreadable(let name): "无法读取音频文件：\(name)"
        case .noAudioTrack(let name): "音频文件没有音轨：\(name)"
        case .decodingFailed(let name): "音频解码失败：\(name)"
        case .outputTooLarge: "合并后的 WAV 超出 RIFF 32 位容量限制"
        }
    }
}

public protocol AudioImportMerger: Sendable {
    func merge(_ urls: [URL], to canonicalURL: URL,
               progress: (@Sendable (AudioImportMergeProgress) -> Void)?) throws -> AudioImportMergeResult
}

public struct AVFoundationAudioImportMerger: AudioImportMerger {
    public static let maximumPCM16FrameCount = (UInt64(UInt32.max) - 36) / 2

    public init() {}

    public func merge(_ urls: [URL], to canonicalURL: URL,
                      progress: (@Sendable (AudioImportMergeProgress) -> Void)? = nil) throws -> AudioImportMergeResult {
        guard !urls.isEmpty else { throw AudioImportMergerError.noParts }
        let partial = canonicalURL.appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: partial)
        var writer: MeetingAudioWriter?
        do {
            let partFrameCounts = try urls.map(decodedFrameCount)
            let expectedTotalFrames = partFrameCounts.reduce(UInt64(0), +)
            guard expectedTotalFrames <= Self.maximumPCM16FrameCount else { throw AudioImportMergerError.outputTooLarge }
            let totalDuration = Int(expectedTotalFrames * 1_000 / 16_000)
            writer = try MeetingAudioWriter(url: partial)
            var sequence = 1
            var totalFrames: UInt64 = 0
            var clipDurations: [Int] = []
            for (index, url) in urls.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                guard FileManager.default.isReadableFile(atPath: url.path) else {
                    throw AudioImportMergerError.unreadable(url.lastPathComponent)
                }
                let asset = AVURLAsset(url: url)
                guard let track = try awaitTracks(asset).first else {
                    throw AudioImportMergerError.noAudioTrack(url.lastPathComponent)
                }
                let reader = try AVAssetReader(asset: asset)
                let output = makeOutput(track: track)
                guard reader.canAdd(output) else { throw AudioImportMergerError.decodingFailed(url.lastPathComponent) }
                reader.add(output)
                guard reader.startReading() else { throw AudioImportMergerError.decodingFailed(url.lastPathComponent) }
                var clipFrames: UInt64 = 0
                while let sampleBuffer = output.copyNextSampleBuffer() {
                    if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
                    defer { CMSampleBufferInvalidate(sampleBuffer) }
                    guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
                    let length = CMBlockBufferGetDataLength(block)
                    guard length > 0 else { continue }
                    let count = length / MemoryLayout<Float>.size
                    var samples = [Float](repeating: 0, count: count)
                    let status = samples.withUnsafeMutableBytes { ptr in
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: ptr.baseAddress!)
                    }
                    guard status == kCMBlockBufferNoErr else { throw AudioImportMergerError.decodingFailed(url.lastPathComponent) }
                    guard UInt64(count) <= Self.maximumPCM16FrameCount - totalFrames else { throw AudioImportMergerError.outputTooLarge }
                    totalFrames += UInt64(count)
                    clipFrames += UInt64(count)
                    let start = Int((totalFrames - UInt64(count)) * 1_000 / 16_000)
                    let end = Int(totalFrames * 1_000 / 16_000)
                    try writer?.append(AudioChunk(sequence: sequence, startMs: start, endMs: end,
                        samples: samples, format: AudioFormatDescription(sampleRate: 16_000, channels: 1)))
                    sequence += 1
                    let completed = Int(totalFrames * 1_000 / 16_000)
                    progress?(AudioImportMergeProgress(currentPartIndex: index, completedDurationMs: completed, totalDurationMs: totalDuration))
                    if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
                }
                if reader.status == .reading { reader.cancelReading() }
                guard reader.status == .completed, clipFrames > 0, clipFrames == partFrameCounts[index] else {
                    throw AudioImportMergerError.decodingFailed(url.lastPathComponent)
                }
                let previousFrames = totalFrames - clipFrames
                clipDurations.append(Int(totalFrames * 1_000 / 16_000) - Int(previousFrames * 1_000 / 16_000))
            }
            guard totalFrames == expectedTotalFrames else { throw AudioImportMergerError.decodingFailed("音频帧数在解码期间发生变化") }
            try writer?.finish()
            let actualDuration = writer?.durationMs ?? 0
            writer = nil
            guard actualDuration == totalDuration else { throw AudioImportMergerError.decodingFailed("WAV 写入时长与解码帧数不一致") }
            if FileManager.default.fileExists(atPath: canonicalURL.path) {
                _ = try FileManager.default.replaceItemAt(canonicalURL, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: canonicalURL)
            }
            return AudioImportMergeResult(canonicalURL: canonicalURL, clipDurationsMs: clipDurations, totalDurationMs: actualDuration)
        } catch {
            try? writer?.abort()
            writer = nil
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private func awaitTracks(_ asset: AVURLAsset) throws -> [AVAssetTrack] {
        let semaphore = DispatchSemaphore(value: 0)
        let box = AVTracksResultBox()
        asset.loadTracks(withMediaType: .audio) { tracks, error in
            box.result = error.map { .failure($0) } ?? .success(tracks ?? [])
            semaphore.signal()
        }
        semaphore.wait()
        return try box.result!.get()
    }

    private func decodedFrameCount(_ url: URL) throws -> UInt64 {
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw AudioImportMergerError.unreadable(url.lastPathComponent) }
        let asset = AVURLAsset(url: url)
        guard let track = try awaitTracks(asset).first else { throw AudioImportMergerError.noAudioTrack(url.lastPathComponent) }
        let reader = try AVAssetReader(asset: asset)
        let output = makeOutput(track: track)
        guard reader.canAdd(output) else { throw AudioImportMergerError.decodingFailed(url.lastPathComponent) }
        reader.add(output)
        guard reader.startReading() else { throw AudioImportMergerError.decodingFailed(url.lastPathComponent) }
        var frames: UInt64 = 0
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            defer { CMSampleBufferInvalidate(sample) }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            frames += UInt64(CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
        }
        guard reader.status == .completed, frames > 0 else { throw AudioImportMergerError.decodingFailed(url.lastPathComponent) }
        return frames
    }

    private func makeOutput(track: AVAssetTrack) -> AVAssetReaderTrackOutput {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        return output
    }
}

private final class AVTracksResultBox: @unchecked Sendable {
    var result: Result<[AVAssetTrack], Error>?
}


