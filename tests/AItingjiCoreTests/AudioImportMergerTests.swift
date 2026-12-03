import AItingjiCore
import AVFoundation
import Foundation
import Testing
import XCTest

private final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AudioImportMergeProgress] = []
    func append(_ value: AudioImportMergeProgress) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [AudioImportMergeProgress] { lock.lock(); defer { lock.unlock() }; return storage }
}

private func generatedAudio(_ ext: String, rate: Double, channels: AVAudioChannelCount, codec: AudioFormatID? = nil) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString).\(ext)")
    var settings: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
    if let codec {
        settings[AVFormatIDKey] = codec
        if codec == kAudioFormatMPEG4AAC { settings[AVEncoderBitRateKey] = 96_000 }
    } else {
        settings[AVFormatIDKey] = kAudioFormatLinearPCM; settings[AVLinearPCMBitDepthKey] = 16
        settings[AVLinearPCMIsFloatKey] = false; settings[AVLinearPCMIsBigEndianKey] = false
    }
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let format = file.processingFormat
    let frames = AVAudioFrameCount(rate / 2)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    if let data = buffer.floatChannelData {
        for channel in 0..<Int(channels) { for frame in 0..<Int(frames) { data[channel][frame] = channel == 0 ? 0.2 : 0.6 } }
    }
    try file.write(from: buffer)
    return url
}

@Test
func audioImportMergerConcatenatesInputsAndReportsMonotonicDurationProgress() throws {
    let first = try generatedAudio("wav", rate: 8_000, channels: 2)
    let second = try generatedAudio("caf", rate: 44_100, channels: 1)
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("merged-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second); try? FileManager.default.removeItem(at: output) }
    let collector = ProgressCollector()
    let result = try AVFoundationAudioImportMerger().merge([first, second], to: output) { collector.append($0) }
    let progress = collector.values
    #expect(result.clipDurationsMs.count == 2)
    #expect(result.totalDurationMs >= 990 && result.totalDurationMs <= 1_010)
    #expect(abs(try WAVAudioSegmentReader.durationMs(from: output) - result.totalDurationMs) <= 1)
    #expect(result.clipDurationsMs.reduce(0, +) == result.totalDurationMs)
    #expect(progress.count >= 2)
    #expect(zip(progress, progress.dropFirst()).allSatisfy { $0.completedDurationMs < $1.completedDurationMs })
    #expect(progress.last?.completedDurationMs == result.totalDurationMs)
    #expect(progress.last?.totalDurationMs == result.totalDurationMs)
    #expect(progress.map(\.currentPartIndex).allSatisfy { $0 == 0 || $0 == 1 })
    let chunk = try WAVAudioSegmentReader.readChunkStreaming(from: output, startMs: 0, endMs: result.totalDurationMs, sequence: 0)
    #expect(chunk.format.sampleRate == 16_000)
    #expect(chunk.format.channels == 1)
    #expect(chunk.samples[1_000] > 0.1)
    #expect(chunk.samples[1_000] > chunk.samples[9_000] + 0.1)
}

@Test
func audioImportMergerCanDecodeRuntimeGeneratedM4AWhenCodecAvailable() throws {
    let input: URL
    do { input = try generatedAudio("m4a", rate: 48_000, channels: 1, codec: kAudioFormatMPEG4AAC) }
    catch {
        let codecUnavailableCodes = [Int(kAudioFileUnsupportedFileTypeError), Int(kAudioFileUnsupportedDataFormatError)]
        let nsError = error as NSError
        guard nsError.domain == NSOSStatusErrorDomain, codecUnavailableCodes.contains(nsError.code) else { throw error }
        throw XCTSkip("当前系统没有可用的 M4A 编码器：\(error.localizedDescription)")
    }
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("m4a-merged-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: input); try? FileManager.default.removeItem(at: output) }
    let result = try AVFoundationAudioImportMerger().merge([input], to: output, progress: nil)
    #expect(result.totalDurationMs > 0)
    #expect(try WAVAudioSegmentReader.durationMs(from: output) > 0)
}

@Test
func audioImportMergerRejectsEmptyAndCorruptInputsAndCleansPartial() throws {
    let empty = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).caf")
    let corrupt = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt-\(UUID().uuidString).wav")
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("failed-\(UUID().uuidString).wav")
    FileManager.default.createFile(atPath: empty.path, contents: Data())
    FileManager.default.createFile(atPath: corrupt.path, contents: Data("bad media".utf8))
    defer { try? FileManager.default.removeItem(at: empty); try? FileManager.default.removeItem(at: corrupt); try? FileManager.default.removeItem(at: output) }
    #expect(throws: (any Error).self) { try AVFoundationAudioImportMerger().merge([], to: output, progress: nil) }
    #expect(throws: (any Error).self) { try AVFoundationAudioImportMerger().merge([empty], to: output, progress: nil) }
    #expect(throws: (any Error).self) { try AVFoundationAudioImportMerger().merge([corrupt], to: output, progress: nil) }
    #expect(!FileManager.default.fileExists(atPath: output.appendingPathExtension("partial").path))
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(AVFoundationAudioImportMerger.maximumPCM16FrameCount * 2 + 36 <= UInt64(UInt32.max))
    try Data("keep-existing".utf8).write(to: output)
    #expect(throws: (any Error).self) { try AVFoundationAudioImportMerger().merge([corrupt], to: output, progress: nil) }
    #expect(try Data(contentsOf: output) == Data("keep-existing".utf8))
}

@Test
func audioImportMergerCancellationRemovesPartialAndPreservesCanonical() async throws {
    let input = try generatedAudio("wav", rate: 48_000, channels: 1)
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("cancelled-\(UUID().uuidString).wav")
    let existing = Data("prior-canonical".utf8)
    try existing.write(to: output)
    defer { try? FileManager.default.removeItem(at: input); try? FileManager.default.removeItem(at: output) }

    let task = Task {
        try AVFoundationAudioImportMerger().merge([input], to: output) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
    do {
        _ = try await task.value
        Issue.record("预期取消的合并却成功完成")
    } catch is CancellationError {
        #expect(true)
    }
    #expect(!FileManager.default.fileExists(atPath: output.appendingPathExtension("partial").path))
    #expect(try Data(contentsOf: output) == existing)
}

