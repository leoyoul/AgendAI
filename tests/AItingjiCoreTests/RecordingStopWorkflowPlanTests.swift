import AItingjiCore
import Testing

@Suite("Recording stop workflow plan")
struct RecordingStopWorkflowPlanTests {
    @Test("automatic workflow runs full-recording transcription without automatic minutes")
    func automaticWorkflow() {
        #expect(
            RecordingStopWorkflowPlan.automatic.steps == [
                .finishAudioCapture,
                .retranscribeFullRecording
            ]
        )
    }

    @Test("automatic workflow excludes automatic minutes, realtime draining, and legacy steps")
    func excludesLegacyProcessing() {
        let steps = RecordingStopWorkflowPlan.automatic.steps

        #expect(!steps.contains(.generateMeetingMinutes))
        #expect(!steps.contains(.updateMeetingTitle))
        #expect(!steps.contains(.drainPendingRealtimeTranscription))
        #expect(!steps.contains(.separateSpeakers))
        #expect(!steps.contains(.polishRealtimeTranscript))
    }
}
