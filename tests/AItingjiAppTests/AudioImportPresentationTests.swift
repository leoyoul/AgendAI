import AItingjiCore
import Testing
@testable import AItingjiApp

@Suite("Audio import presentation")
struct AudioImportPresentationTests {
    @Test("stage text and progress reflect merge and transcription checkpoints")
    func stageAndProgress() {
        let preparing = AudioImportJob(meetingID: "meeting", parts: [], stage: .preparing)
        let merge = AudioImportPresentation.make(
            job: preparing,
            mergeProgress: AudioImportMergeProgress(currentPartIndex: 1, completedDurationMs: 5_000, totalDurationMs: 10_000)
        )
        #expect(merge.stageText == "正在准备并合并录音")
        #expect(merge.detailText?.contains("第 2 个音频") == true)
        #expect(merge.progress == 0.5)

        let transcribing = AudioImportJob(
            meetingID: "meeting",
            parts: [AudioImportPart(sequence: 0, displayName: "a.wav", durationMs: 30_000)],
            stage: .transcribing,
            nextChunkIndex: 2
        )
        let transcription = AudioImportPresentation.make(job: transcribing)
        #expect(transcription.stageText == "正在转写录音")
        #expect(transcription.detailText == "已处理 2 / 3 个窗口")
        #expect(abs((transcription.progress ?? 0) - (2.0 / 3.0)) < 0.0001)
        #expect(AudioImportPresentation.make(job: AudioImportJob(meetingID: "m", parts: [], stage: .speakerProcessing)).stageText == "正在处理说话人")
        #expect(AudioImportPresentation.make(job: AudioImportJob(meetingID: "m", parts: [], stage: .generatingMinutes)).stageText == "正在生成会议纪要")
    }

    @Test("failed stage selects the expected recovery action")
    func failureActionMatchesFailedStage() {
        let preparingFailure = AudioImportJob(meetingID: "meeting", parts: [], stage: .failed, failedStage: .preparing)
        let transcriptionFailure = AudioImportJob(meetingID: "meeting", parts: [], stage: .failed, failedStage: .transcribing)
        #expect(AudioImportPresentation.make(job: preparingFailure).failureAction == .reselectAudio)
        #expect(AudioImportPresentation.make(job: transcriptionFailure).failureAction == .continueProcessing)
        #expect(AudioImportPresentation.damagedJob(error: "parts_json 损坏").errorText == "parts_json 损坏")
    }

    @Test("durations longer than an hour use hours minutes and seconds")
    func longDurationUsesHours() {
        #expect(AudioImportPresentationDuration.format(3_661_000) == "1:01:01")
        let job = AudioImportJob(meetingID: "meeting", parts: [], stage: .preparing)
        let presentation = AudioImportPresentation.make(
            job: job,
            mergeProgress: AudioImportMergeProgress(currentPartIndex: 0, completedDurationMs: 3_661_000, totalDurationMs: 7_200_000)
        )
        #expect(presentation.detailText?.contains("1:01:01 / 2:00:00") == true)
    }

    @Test("merge progress retains fractional seconds for short clips")
    func shortMergeProgressRetainsFractionalSeconds() {
        let job = AudioImportJob(meetingID: "meeting", parts: [], stage: .preparing)
        let presentation = AudioImportPresentation.make(
            job: job,
            mergeProgress: AudioImportMergeProgress(currentPartIndex: 0, completedDurationMs: 800, totalDurationMs: 2_000)
        )
        #expect(presentation.detailText?.contains("00:00.8 / 00:02.0") == true)
    }
}
