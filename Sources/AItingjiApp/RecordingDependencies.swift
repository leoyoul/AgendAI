import AItingjiCore
import Foundation

/// 可替换设备和模型边界；默认仍使用本机采集、权限和 ASR 实现。
@MainActor
struct RecordingDependencies {
    var makeCapture: ((CaptureSource) -> any AudioCaptureSession)?
    var permissions: (() -> CapturePermissionSnapshot)?
    var warmUp: (() async throws -> Void)?
    var transcribe: ((AudioChunk, ModelSource) async throws -> ASRSegment)?
    var transcribeFile: ((URL, Int, ModelSource) async throws -> [ASRSegment])?
    var resolveSupplementaryASR: (@Sendable (ModelSource) async throws -> ModelSource)?
    var asrHedgeDelay: Duration = .seconds(12)
    var audioRootURL: URL?
    var audioImportMerger: any AudioImportMerger = AVFoundationAudioImportMerger()
    var makeAudioBookmark: ((URL) throws -> Data)?
    var resolveAudioBookmark: ((Data) throws -> (URL, Bool))?
    var audioImportClock: () -> Date = Date.init
    var processAudioImportSpeakers: ((Meeting.ID) async throws -> Bool)?
}
