import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@MainActor
@Test func appMinutesPrefersCurrentCorrectionAndFallsBackAfterEditing() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try AppPersistenceStore(path: directory.appendingPathComponent("test.sqlite").path)
    let meeting = Meeting(id: "meeting", title: "纪要验收", status: .done, createdAt: .now)
    let segment = TranscriptSegment(id: "segment", meetingID: meeting.id, startMs: 0, endMs: 1_000,
                                    speakerLabel: "发言人", rawText: "用 Girra 追踪缺陷。")
    try store.upsertMeeting(meeting)
    try store.upsertSegment(segment)
    try store.upsertModelSource(ModelSource(id: "model", type: .agent, name: "测试模型",
                                             baseURL: "http://127.0.0.1/v1", selectedModel: "test",
                                             isDefault: true, enabled: true))
    try store.upsertMeetingNote(MeetingNote(id: "note", meetingID: meeting.id, body: "笔记独有验证字串", includeInMinutes: true))
    let proofreader = TranscriptProofreader { system, input in
        #expect(system.contains("paragraphStarts"))
        #expect(!input.contains("笔记独有验证字串"))
        return #"{"topic":"缺陷跟踪","paragraphStarts":[],"segments":[{"id":"segment#0","changes":[{"from":"Girra","to":"Jira"}]}]}"#
    }
    let result = try await proofreader.correct(segments: [segment], title: meeting.title, organize: true,
                                               terminology: [.init(id: "jira", canonicalName: "Jira", aliases: ["Girra"])], people: [])
    _ = try store.publishTranscriptCorrection(meetingID: meeting.id, fingerprint: TranscriptCorrectionSource.fingerprint([segment]),
                                              modelName: "test", result: result, startedAt: .now)

    let probe = CorrectionMinutesInputProbe()
    let generator = MeetingMinutesGenerator(
        storageDirectory: directory.appendingPathComponent("minutes"),
        modelResponseGenerator: { _, _, text in
            await probe.capture(text)
            return #"{"title":"纪要验收","summary":"验收纪要"}"#
        }
    )
    let state = AppState(storeFactory: { store }, pendingTranscriptionRootURL: directory.appendingPathComponent("pending"),
                         resumePendingTranscriptions: false, meetingMinutesGenerator: generator, batteryStateOverride: { false })
    #expect(state.selectMeeting(meeting.id))
    #expect(state.selectedOrganizedMarkdown?.contains("### 缺陷跟踪（00:00–00:01）") == true)
    #expect(state.selectedOrganizedMarkdown?.contains("笔记独有验证字串") == false)
    state.generateSelectedMeetingMinutes()
    await state.waitForMeetingMinutesGeneration(meetingID: meeting.id)
    #expect(await probe.inputs.first?.contains("用 Jira 追踪缺陷。") == true)
    #expect(await probe.inputs.first?.contains("### 缺陷跟踪") == true)
    #expect(await probe.inputs.first?.contains("笔记独有验证字串") == true)

    state.updateSegmentText(segmentID: segment.id, text: "人工核对后的稿件。")
    #expect(state.selectedTranscriptCorrection == nil)
    #expect(state.selectedOrganizationIsStale)
    state.generateSelectedMeetingMinutes()
    await state.waitForMeetingMinutesGeneration(meetingID: meeting.id)
    #expect(await probe.inputs.last?.contains("用 Girra 追踪缺陷。") == true)
    #expect(try store.loadSnapshot().segmentsByMeeting[meeting.id]?.first?.rawText == segment.rawText)
}

private actor CorrectionMinutesInputProbe {
    var inputs: [String] = []

    func capture(_ text: String) { inputs.append(text) }
}
