import Foundation

public struct FinalTrackTranscriptionInput: Equatable, Sendable {
    public var track: AudioCaptureTrack
    public var audioFilePath: String

    public init(track: AudioCaptureTrack, audioFilePath: String) {
        self.track = track
        self.audioFilePath = audioFilePath
    }
}

public enum FinalTrackTranscriptionPlan {
    /// 优先使用合并后的完整录音，缺少完整录音时使用可用的分轨文件。
    public static func inputs(for meeting: Meeting, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [FinalTrackTranscriptionInput] {
        if let path = meeting.audioFilePath, !path.isEmpty, fileExists(path) {
            return [FinalTrackTranscriptionInput(track: .mixed, audioFilePath: path)]
        }
        return separateInputs(for: meeting, fileExists: fileExists)
    }

    public static func separateInputs(
        for meeting: Meeting,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [FinalTrackTranscriptionInput] {
        [
            (AudioCaptureTrack.microphone, meeting.microphoneAudioFilePath),
            (AudioCaptureTrack.computer, meeting.computerAudioFilePath)
        ].compactMap { track, path -> FinalTrackTranscriptionInput? in
            guard let path, !path.isEmpty, fileExists(path) else { return nil }
            return FinalTrackTranscriptionInput(track: track, audioFilePath: path)
        }
    }
}
