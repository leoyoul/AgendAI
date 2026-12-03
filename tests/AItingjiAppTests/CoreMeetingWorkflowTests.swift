import AItingjiCore
import Foundation
import Testing

@testable import AItingjiApp

@MainActor
@Suite("Core meeting workflow")
struct CoreMeetingWorkflowTests {
  @Test(
    "search covers older meetings, original and corrected text, notes and minutes without archived records"
  )
  func fullTextSearch() async throws {
    let fixture = try await makeFixture()
    defer {
      fixture.store.close()
      try? FileManager.default.removeItem(at: fixture.root)
    }
    for index in 0..<35 {
      try fixture.store.upsertMeeting(
        Meeting(
          id: "recent-\(index)", title: "普通会议", createdAt: Date().addingTimeInterval(Double(index)))
      )
    }
    var archived = fixture.meeting
    archived.id = "archived"
    archived.isArchived = true
    try fixture.store.upsertMeeting(archived)
    try fixture.store.upsertSegment(
      TranscriptSegment(
        id: "archive-segment", meetingID: archived.id, startMs: 0, endMs: 2000, speakerLabel: "发言人",
        rawText: "独有归档内容"))
    try fixture.store.upsertSegment(
      TranscriptSegment(
        id: "segment", meetingID: fixture.meeting.id, startMs: 0, endMs: 2000, speakerLabel: "发言人",
        rawText: "原始录音线索", finalText: "人工修正线索"))
    try fixture.store.upsertMeetingNote(
      MeetingNote(meetingID: fixture.meeting.id, body: "图片旁的补充笔记"))
    let state = makeState(fixture)
    #expect(!state.visibleMeetings.contains { $0.id == fixture.meeting.id })
    for query in ["原始录音", "人工修正", "补充笔记", "审计正文"] {
      #expect(state.searchMeetings(query: query).map(\.id) == [fixture.meeting.id])
    }
    #expect(state.searchMeetings(query: "独有归档内容").isEmpty)
  }

  @Test(
    "body editing persists across reload, updates exports, retains actions and rejects stale edits")
  func bodyEditing() async throws {
    let fixture = try await makeFixture()
    defer {
      fixture.store.close()
      try? FileManager.default.removeItem(at: fixture.root)
    }
    let state = makeState(fixture)
    _ = state.selectMeeting(fixture.meeting.id)
    let original = try #require(state.selectedMeetingMinutesArtifact?.document)
    var edited = original
    edited.summary = "人工确认的会议摘要"
    edited.conclusions = [MeetingMinutesConclusion(topic: "结论", conclusion: "下周发布")]
    try state.saveMeetingMinutesDocument(expected: original, edited: edited)
    let saved = try #require(try fixture.generator.load(meetingID: fixture.meeting.id))
    #expect(saved.document.manuallyEditedAt != nil)
    #expect(saved.document.actions == original.actions)
    #expect(saved.markdown.contains("人工确认的会议摘要"))
    #expect(saved.html.contains("下周发布"))
    #expect(
      makeState(fixture).meetingMinutesArtifacts[fixture.meeting.id]?.document == saved.document)
    #expect(throws: MeetingMinutesEditError.self) {
      try state.saveMeetingMinutesDocument(expected: original, edited: edited)
    }
    #expect(try fixture.generator.load(meetingID: fixture.meeting.id)?.document == saved.document)
    await #expect(throws: MeetingMinutesEditError.self) {
      try await fixture.generator.generate(
        meeting: fixture.meeting, segments: [], source: fixture.source)
    }
    let regenerated = try await fixture.generator.generate(
      meeting: fixture.meeting, segments: [], source: fixture.source, replaceManualContent: true)
    #expect(regenerated.document.manuallyEditedAt == nil)
  }

  @Test(
    "a document modified during a model request is never overwritten, including explicit regeneration"
  )
  func concurrentGeneration() async throws {
    let fixture = try await makeFixture()
    defer {
      fixture.store.close()
      try? FileManager.default.removeItem(at: fixture.root)
    }
    let writer = fixture.generator
    let meeting = fixture.meeting
    let concurrent = MeetingMinutesGenerator(
      storageDirectory: fixture.root.appendingPathComponent("minutes"),
      modelResponseGenerator: { _, _, _ in
        let original = try #require(try writer.load(meetingID: meeting.id))
        var document = original.document
        document.summary = "生成期间更新的正文"
        document.manuallyEditedAt = Date()
        try writer.save(writer.replacingDocument(document, in: original))
        return
          "{\"summary\":\"过期的模型答案\",\"actions\":[],\"conclusions\":[],\"risks\":[],\"milestones\":[],\"archive_items\":[]}"
      })
    var source = fixture.source
    source.baseURL = "https://fixture.invalid/v1"
    await #expect(throws: MeetingMinutesEditError.self) {
      try await concurrent.generate(
        meeting: meeting, segments: [], source: source, replaceManualContent: true)
    }
    #expect(try writer.load(meetingID: meeting.id)?.document.summary == "生成期间更新的正文")
  }

  @Test("transcript exports explicitly select original or corrected words and retain timing")
  func exportVersion() {
    let meeting = Meeting(id: "export", title: "版本导出", createdAt: Date())
    let segment = TranscriptSegment(
      id: "s", meetingID: meeting.id, startMs: 1000, endMs: 3000, speakerLabel: "发言人",
      rawText: "错误原文", finalText: "人工修正", isManual: true)
    let original = MarkdownExporter().export(
      meeting: meeting, segments: [segment], version: .original)
    let corrected = MarkdownExporter().export(
      meeting: meeting, segments: [segment], version: .corrected)
    #expect(original.contains("错误原文") && !original.contains("（人工修正）"))
    #expect(corrected.contains("人工修正"))
    #expect(!corrected.contains("错误原文"))
    #expect(original.contains("[00:01-00:03]"))
  }

  @Test("meeting actions save without a task pool, allow unknown dates and reject stale snapshots")
  func actionsAreMeetingContent() async throws {
    let fixture = try await makeFixture()
    defer {
      fixture.store.close()
      try? FileManager.default.removeItem(at: fixture.root)
    }
    let state = makeState(fixture)
    _ = state.selectMeeting(fixture.meeting.id)
    let original = try #require(state.selectedMeetingMinutesArtifact?.document)
    var action = try #require(original.actions.first)
    action.action = "会后确认报价"
    action.owners = ["新参会人"]
    action.deadline = "客户确认之后"
    try state.saveMeetingMinutesAction(
      meetingID: fixture.meeting.id, actionIndex: 0, expectedDocument: original,
      editedAction: action, ownerPersonID: nil, statusChanged: false)
    let saved = try #require(try fixture.generator.load(meetingID: fixture.meeting.id))
    #expect(saved.document.actions.first?.owners == ["新参会人"])
    #expect(saved.document.actions.first?.deadline == "客户确认之后")
    #expect(saved.markdown.contains("会后确认报价"))
    #expect(try fixture.store.loadWorkItems().isEmpty)
    #expect(throws: MeetingMinutesEditError.self) {
      try state.saveMeetingMinutesAction(
        meetingID: fixture.meeting.id, actionIndex: 0, expectedDocument: original,
        editedAction: action, ownerPersonID: nil, statusChanged: false)
    }
  }

  @Test("a file write failure preserves the saved body and in-memory document")
  func saveFailureKeepsOriginal() async throws {
    let fixture = try await makeFixture()
    defer {
      fixture.store.close()
      try? FileManager.default.removeItem(at: fixture.root)
    }
    let state = makeState(fixture)
    _ = state.selectMeeting(fixture.meeting.id)
    let original = try #require(state.selectedMeetingMinutesArtifact)
    let notes = fixture.root.appendingPathComponent("minutes/\(fixture.meeting.id).notes")
    try FileManager.default.removeItem(at: notes)
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: false)
    var edited = original.document
    edited.summary = "不应保存成功"
    #expect(throws: (any Error).self) {
      try state.saveMeetingMinutesDocument(expected: original.document, edited: edited)
    }
    #expect(state.selectedMeetingMinutesArtifact?.document == original.document)
    #expect(
      try fixture.generator.load(meetingID: fixture.meeting.id)?.document == original.document)
  }

  private struct Fixture {
    let root: URL
    let store: AppPersistenceStore
    let generator: MeetingMinutesGenerator
    let meeting: Meeting
    let source: ModelSource
  }

  private func makeFixture() async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "meeting-core-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = try AppPersistenceStore(path: root.appendingPathComponent("test.sqlite").path)
    let meeting = Meeting(
      id: "older-meeting", title: "审计会议", status: .done, createdAt: Date(timeIntervalSince1970: 100)
    )
    try store.upsertMeeting(meeting)
    let source = ModelSource(
      id: "local", type: .agent, name: "测试纪要模型", baseURL: "mock://minutes", selectedModel: "mock",
      isDefault: true, enabled: true)
    try store.upsertModelSource(source)
    let generator = MeetingMinutesGenerator(
      storageDirectory: root.appendingPathComponent("minutes"))
    let generated = try await generator.generate(meeting: meeting, segments: [], source: source)
    var document = generated.document
    document.summary = "审计正文"
    try generator.save(generator.replacingDocument(document, in: generated))
    return Fixture(root: root, store: store, generator: generator, meeting: meeting, source: source)
  }

  private func makeState(_ fixture: Fixture) -> AppState {
    AppState(
      storeFactory: { fixture.store },
      pendingTranscriptionRootURL: fixture.root.appendingPathComponent("pending"),
      resumePendingTranscriptions: false, meetingMinutesGenerator: fixture.generator)
  }
}
