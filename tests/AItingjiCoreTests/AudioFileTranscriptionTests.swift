import Foundation
import Testing
@testable import AItingjiCore

@Test
func largeRecordingSlicesPCMWithoutGapsAndOffsetsServiceTimestamps() async throws {
    // 111m 20s plus one frame, matching the production failure with a non-integral final millisecond.
    let sampleRate: UInt32 = 16_000
    let frames = 106_880_017
    let url = try sparseRecording(sampleRate: sampleRate, frameCount: frames)
    defer { try? FileManager.default.removeItem(at: url) }
    let uploader = SliceUploadRecorder(payload: #"{"segments":[{"start":0.25,"end":0.5,"text":"语音"}]}"#)

    let segments = try await asrClient(uploader).transcribeAudioFile(at: url)
    let slices = await uploader.slices
    #expect(slices.count == 23)
    #expect(slices.reduce(0) { $0 + $1.byteCount - 44 } == frames * 2)
    #expect(slices.dropLast().allSatisfy { $0.byteCount == 9_600_044 && $0.sampleRate == sampleRate })
    #expect(slices.first?.firstSample == [0x00, 0x80])
    #expect(slices.last?.lastSample == [0xff, 0x7f])
    #expect(segments.map(\.startMs) == (0..<23).map { $0 * 300_000 + 250 })
    #expect(segments.map(\.endMs) == (0..<23).map { $0 * 300_000 + 500 })
}

@Test
func uploadByteLimitAndTextFallbackUseAbsoluteFrameBoundaries() async throws {
    let url = try sparseRecording(sampleRate: 48_000, frameCount: 48_000 * 220 + 37)
    defer { try? FileManager.default.removeItem(at: url) }
    let uploader = SliceUploadRecorder(payload: #"{"text":"中文"}"#)

    let segments = try await asrClient(uploader).transcribeAudioFile(at: url)
    let slices = await uploader.slices
    #expect(slices.map(\.byteCount) == [20_000_000, 1_120_162])
    #expect(segments == [
        ASRSegment(startMs: 0, endMs: 208_333, text: "中文"),
        ASRSegment(startMs: 208_333, endMs: 220_001, text: "中文")
    ])
}

@Test
func anEightHourRecordingUploadsInBoundedSlices() async throws {
    let seconds = 8 * 60 * 60
    let url = try sparseRecording(sampleRate: 16_000, frameCount: seconds * 16_000)
    defer { try? FileManager.default.removeItem(at: url) }
    let uploader = SliceUploadRecorder(payload: #"{"text":"语音"}"#)

    let segments = try await asrClient(uploader).transcribeAudioFile(at: url)
    #expect(await uploader.slices.count == 96)
    #expect(segments.first?.startMs == 0)
    #expect(segments.last?.endMs == seconds * 1_000)
    #expect(zip(segments, segments.dropFirst()).allSatisfy { $0.endMs == $1.startMs })
}

@Test
func aSmallerProviderLimitSplitsAgainWithoutRepeatingSuccessfulAudio() async throws {
    let url = try sparseRecording(sampleRate: 16_000, frameCount: 16_000 * 8)
    defer { try? FileManager.default.removeItem(at: url) }
    let uploader = SliceUploadRecorder(payload: #"{"text":"中文"}"#, statusCodes: [413, 200, 200])

    let segments = try await asrClient(uploader).transcribeAudioFile(at: url)
    #expect(await uploader.slices.map(\.byteCount) == [256_044, 128_044, 128_044])
    #expect(segments.map(\.startMs) == [0, 4_000])
    #expect(segments.map(\.endMs) == [4_000, 8_000])
}

@Test
func aTransientHTTPFailureRetriesButAnAuthFailureReturnsImmediately() async throws {
    let url = try sparseRecording(sampleRate: 16_000, frameCount: 16_000)
    defer { try? FileManager.default.removeItem(at: url) }
    let uploader = SliceUploadRecorder(payload: #"{"text":"转写成功"}"#, statusCodes: [504, 429, 200])
    #expect(try await asrClient(uploader).transcribeAudioFile(at: url).map(\.text) == ["转写成功"])
    #expect(await uploader.slices.count == 3)

    let authFailure = SliceUploadRecorder(payload: #"{"error":"invalid API key"}"#, statusCodes: [401])
    do {
        _ = try await asrClient(authFailure).transcribeAudioFile(at: url)
        Issue.record("Expected the transcription to fail")
    } catch {
        #expect(error.localizedDescription.contains("第 1/1 段"))
        #expect(error.localizedDescription.contains("401"))
    }
    #expect(await authFailure.slices.count == 1)
}

@Test
func legacyPlaceholderHeaderTranscribesWithoutChangingOriginalBytes() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let original = Data(repeating: 0, count: 44) + Data(repeating: 0x22, count: 32_000)
    try original.write(to: url)
    let uploader = SliceUploadRecorder(payload: #"{"text":"旧录音"}"#)

    let segments = try await asrClient(uploader).transcribeAudioFile(at: url)
    #expect(segments == [ASRSegment(startMs: 0, endMs: 1_000, text: "旧录音")])
    #expect(try Data(contentsOf: url) == original)
    #expect(await uploader.slices.first?.firstSample == [0x22, 0x22])
}

private func asrClient(_ uploader: SliceUploadRecorder) -> OpenAICompatibleASRClient<SliceUploadRecorder> {
    let source = ModelSource(
        id: "asr", type: .asr, name: "ASR",
        baseURL: "https://asr.example.test/v1", selectedModel: "whisper-1"
    )
    return OpenAICompatibleASRClient(source: source, uploader: uploader)
}

private func sparseRecording(sampleRate: UInt32, frameCount: Int) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
    var header = WAVEncoder.wrapPCM16Mono(Data(), sampleRate: sampleRate)
    var riffLength = Data()
    riffLength.appendLittleEndian(UInt32(36 + frameCount * 2))
    header.replaceSubrange(4..<8, with: riffLength)
    var pcmLength = Data()
    pcmLength.appendLittleEndian(UInt32(frameCount * 2))
    header.replaceSubrange(40..<44, with: pcmLength)
    try header.write(to: url)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: 44)
    try handle.write(contentsOf: Data([0x00, 0x80]))
    try handle.seek(toOffset: UInt64(44 + (frameCount - 1) * 2))
    try handle.write(contentsOf: Data([0xff, 0x7f]))
    return url
}

private actor SliceUploadRecorder: HTTPDataUploading {
    struct Slice {
        let byteCount: Int
        let sampleRate: UInt32
        let firstSample: [UInt8]
        let lastSample: [UInt8]
    }
    private let payload: Data
    private let statusCodes: [Int]
    private(set) var slices: [Slice] = []

    init(payload: String, statusCodes: [Int] = []) {
        self.payload = Data(payload.utf8)
        self.statusCodes = statusCodes
    }

    func upload(request: HTTPUploadRequest) throws -> HTTPUploadResponse {
        let wave = try #require(request.body.range(of: Data("RIFF".utf8))?.lowerBound)
        let pcmBytes = request.body.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: wave + 40, as: UInt32.self).littleEndian) }
        let sampleRate = request.body.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: wave + 24, as: UInt32.self).littleEndian }
        let pcmStart = wave + 44
        let pcmEnd = pcmStart + pcmBytes
        let index = slices.count
        slices.append(Slice(
            byteCount: pcmBytes + 44,
            sampleRate: sampleRate,
            firstSample: Array(request.body[pcmStart..<(pcmStart + 2)]),
            lastSample: Array(request.body[(pcmEnd - 2)..<pcmEnd])
        ))
        return HTTPUploadResponse(data: payload, statusCode: index < statusCodes.count ? statusCodes[index] : 200)
    }
}
