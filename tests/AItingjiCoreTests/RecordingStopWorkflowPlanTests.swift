import AItingjiCore
import Testing

@Suite("Recording stop workflow plan")
struct RecordingStopWorkflowPlanTests {
    @Test("automatic workflow runs full-recording transcription before generating minutes")
    func automaticWorkflow() {
        #expect(
            RecordingStopWorkflowPlan.automatic.steps == [
                .finishAudioCapture,
                .retranscribeFullRecording,
                .generateMeetingMinutes,
                .updateMeetingTitle
            ]
        )
    }

    @Test("automatic workflow excludes realtime draining and legacy speaker/polish steps")
    func excludesLegacyProcessing() {
        let steps = RecordingStopWorkflowPlan.automatic.steps

        #expect(!steps.contains(.drainPendingRealtimeTranscription))
        #expect(!steps.contains(.separateSpeakers))
        #expect(!steps.contains(.polishRealtimeTranscript))
    }
}
