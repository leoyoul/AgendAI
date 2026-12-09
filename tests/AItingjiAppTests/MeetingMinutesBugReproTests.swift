import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@MainActor
@Suite("Meeting minutes bug repro")
struct MeetingMinutesBugReproTests {
    @Test("content-only pending edit keeps an explicitly assigned deadline")
    func pendingContentEditClearsPlannedEndDate() async throws {
        let fixture = try await makeFixture(actionTitle: "原始任务")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        var before = try #require(fixture.appState.workItems.first(where: {
            $0.sourceMeetingID == fixture.meeting.id && $0.title == "原始任务"
        }))
        #expect(before.plannedEndDate == nil, "a missing source deadline stays empty")
        before.plannedEndDate = try #require(WorkItemDate.date(from: "2026-10-25"))
        #expect(fixture.appState.updateWorkItem(before))
        let initialEnd = try #require(before.plannedEndDate)

        let document = try #require(fixture.appState.meetingMinutesArtifacts[fixture.meeting.id]?.document)
        var edited = try #require(document.actions.first)
        edited.deliverable = "只改交付物"
        try fixture.appState.saveMeetingMinutesAction(
            meetingID: fixture.meeting.id,
            actionIndex: 0,
            expectedDocument: document,
            editedAction: edited,
            ownerPersonID: nil,
            statusChanged: false
        )
        #expect(fixture.appState.retryMeetingWorkItemSync(meetingID: fixture.meeting.id))

        let after = try #require(fixture.appState.workItems.first(where: { $0.id == before.id }))
        #expect(
            after.plannedEndDate == initialEnd,
            "pending content-only edit must keep plannedEndDate; got \(String(describing: after.plannedEndDate))"
        )
    }

    @Test("reset regeneration must not leave an orphan task for the replaced action")
    func resetRegenerationLeavesOrphanTask() async throws {
        let responses = ResponseQueue([
            Self.minutesJSON(summary: "摘要1", action: "旧任务标题", evidence: "00:01"),
            Self.minutesJSON(summary: "摘要2", action: "全新任务标题", evidence: "00:02")
        ])
        let fixture = try await makeFixture(actionTitle: "旧任务标题", responses: responses)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let document = try #require(fixture.appState.meetingMinutesArtifacts[fixture.meeting.id]?.document)
        var edited = try #require(document.actions.first)
        edited.action = "人工改过的旧任务"
        edited.deadline = "2026-10-20"
        edited.owners = [fixture.owner.displayName]
        try fixture.appState.saveMeetingMinutesAction(
            meetingID: fixture.meeting.id,
            actionIndex: 0,
            expectedDocument: document,
            editedAction: edited,
            ownerPersonID: fixture.owner.id,
            statusChanged: false
        )
        #expect(fixture.appState.retryMeetingWorkItemSync(meetingID: fixture.meeting.id))
        #expect(fixture.appState.workItems.filter { $0.sourceMeetingID == fixture.meeting.id }.count == 1)

        let regenerated = try await fixture.generator.generate(
            meeting: fixture.meeting,
            segments: [TranscriptSegment(
                id: "seg-reset",
                meetingID: fixture.meeting.id,
                startMs: 0,
                endMs: 1_000,
                speakerLabel: "speaker_1",
                rawText: "内容2"
            )],
            source: fixture.source,
            preserveManualActions: false
        )
        #expect(regenerated.document.actions.first?.action == "全新任务标题")
        #expect(regenerated.document.actions.first?.id != edited.id)
        try fixture.generator.save(regenerated)
        fixture.store.close()

        let reopenedStore = try AppPersistenceStore(path: fixture.databaseURL.path)
        defer { reopenedStore.close() }
        let reopened = AppState(
            storeFactory: { reopenedStore },
            pendingTranscriptionRootURL: fixture.directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false,
            meetingMinutesGenerator: fixture.generator
        )
        #expect(reopened.retryMeetingWorkItemSync(meetingID: fixture.meeting.id))
        let meetingTasks = reopened.workItems.filter { $0.sourceMeetingID == fixture.meeting.id }
        #expect(
            meetingTasks.count == 1,
            "reset regen left \(meetingTasks.count) tasks: \(meetingTasks.map(\.title))"
        )
        #expect(meetingTasks.first?.title == "全新任务标题")
    }

    private struct Fixture {
        var directory: URL
        var databaseURL: URL
        var store: AppPersistenceStore
        var generator: MeetingMinutesGenerator
        var source: ModelSource
        var appState: AppState
        var meeting: Meeting
        var owner: VoiceprintPerson
    }

    private final class ResponseQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String]

        init(_ values: [String]) {
            self.values = values
        }

        func next(fallback: String) -> String {
            lock.lock()
            defer { lock.unlock() }
            if values.isEmpty { return fallback }
            return values.removeFirst()
        }
    }

    private static func minutesJSON(summary: String, action: String, evidence: String) -> String {
        """
        {"meeting_title":"复现会议","subtitle":"纪要","summary":"\(summary)","meeting_date":"2026年10月14日","conclusions":[],"actions":[{"action":"\(action)","owners":["李明"],"deadline":"待确认","deliverable":"交付","dependencies":[],"acceptance_criteria":"验收","status":"待确认","evidence":"\(evidence)"}],"risks":[],"milestones":[],"archive_items":[]}
        """
    }

    private func makeFixture(
        actionTitle: String,
        responses: ResponseQueue? = nil
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinglan-bug-repro-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("test.sqlite")
        let store = try AppPersistenceStore(path: databaseURL.path)
        let baseDate = Date(timeIntervalSince1970: 1_792_310_400)
        let meeting = Meeting(
            id: "bug-repro-meeting-\(UUID().uuidString)",
            title: "复现会议",
            status: .done,
            createdAt: baseDate,
            startedAt: baseDate,
            endedAt: baseDate.addingTimeInterval(1_800)
        )
        let owner = VoiceprintPerson(id: "bug-repro-owner-\(UUID().uuidString)", displayName: "李明")
        try store.upsertMeeting(meeting)
        try store.upsertPerson(owner)

        let fallback = Self.minutesJSON(summary: "摘要", action: actionTitle, evidence: "00:01")
        let queue = responses ?? ResponseQueue([fallback])
        let minutesDirectory = directory.appendingPathComponent("minutes", isDirectory: true)
        let generator = MeetingMinutesGenerator(
            storageDirectory: minutesDirectory,
            modelResponseGenerator: { _, _, _ in
                queue.next(fallback: fallback)
            }
        )
        let source = ModelSource(
            id: "bug-repro-mock",
            type: .meetingMinutes,
            name: "纪要测试模型",
            baseURL: "https://example.test/v1",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        )
        _ = try await generator.generate(
            meeting: meeting,
            segments: [TranscriptSegment(
                id: "seg",
                meetingID: meeting.id,
                startMs: 0,
                endMs: 1_000,
                speakerLabel: "speaker_1",
                rawText: "内容"
            )],
            source: source
        )

        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false,
            meetingMinutesGenerator: generator
        )
        #expect(appState.selectMeeting(meeting.id))
        #expect(appState.retryMeetingWorkItemSync(meetingID: meeting.id))
        return Fixture(
            directory: directory,
            databaseURL: databaseURL,
            store: store,
            generator: generator,
            source: source,
            appState: appState,
            meeting: meeting,
            owner: owner
        )
    }
}
