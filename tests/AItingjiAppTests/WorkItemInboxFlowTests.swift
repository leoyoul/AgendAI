import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@MainActor
@Suite("Unified inbox flow")
struct WorkItemInboxFlowTests {
    @Test("Manual draft works without user or people and persists only on save")
    func manualDraftLifecycle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AppPersistenceStore(path: directory.appendingPathComponent("test.sqlite").path)
        let app = AppState(storeFactory: { store }, pendingTranscriptionRootURL: directory.appendingPathComponent("asr"), resumePendingTranscriptions: false)
        let draft = app.makeManualWorkItemDraft()
        #expect(draft.ownerPersonIDs.isEmpty)
        #expect(app.workItems.isEmpty)
        #expect(app.workItems.first { $0.id == draft.id } == nil) // cancelling leaves no row
        #expect(app.saveNewManualWorkItem(draft) == draft.id)
        #expect(app.pendingConfirmationWorkItems.contains { $0.id == draft.id })
    }

    @Test("Manual draft defaults to a valid current user; imports still require owner and deadline")
    func manualDraftOwnerAndImportValidation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AppPersistenceStore(path: directory.appendingPathComponent("test.sqlite").path)
        let owner = VoiceprintPerson(id: "owner", displayName: "负责人")
        try store.upsertPerson(owner)
        let app = AppState(storeFactory: { store }, pendingTranscriptionRootURL: directory.appendingPathComponent("asr"), resumePendingTranscriptions: false)
        app.currentUserPersonID = owner.id
        #expect(app.makeManualWorkItemDraft().ownerPersonIDs == [owner.id])
        let noDeadline = app.makeManualWorkItemDraft()
        #expect(app.saveNewManualWorkItem(noDeadline) == noDeadline.id)
        #expect(!app.confirmWorkItem(noDeadline.id))
        #expect(app.workItems.first { $0.id == noDeadline.id }?.inboxState == .pending)

        var unknownOwner = app.makeManualWorkItemDraft()
        unknownOwner.ownerPersonIDs = ["missing-person"]
        #expect(app.saveNewManualWorkItem(unknownOwner) == nil)
        var invalidDates = app.makeManualWorkItemDraft()
        invalidDates.plannedStartDate = try #require(WorkItemDate.date(from: "2026-10-26"))
        invalidDates.plannedEndDate = try #require(WorkItemDate.date(from: "2026-10-25"))
        #expect(app.saveNewManualWorkItem(invalidDates) == nil)
        var bypassedInbox = app.makeManualWorkItemDraft()
        bypassedInbox.inboxState = .imported
        #expect(app.saveNewManualWorkItem(bypassedInbox) == nil)
        var bypassedStatus = app.makeManualWorkItemDraft()
        bypassedStatus.status = .inProgress
        #expect(app.saveNewManualWorkItem(bypassedStatus) == nil)
        #expect(app.workItems.count == 1)
    }

    @Test("Execution state does not import a task; only explicit import removes it from the pool")
    func explicitImportAndReturn() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AppPersistenceStore(path: directory.appendingPathComponent("test.sqlite").path)
        let owner = VoiceprintPerson(id: "owner", displayName: "负责人")
        try store.upsertPerson(owner)
        let end = try #require(WorkItemDate.date(from: "2026-10-25"))
        let item = WorkItem(id: "inbox", title: "我的工作", ownerPersonIDs: [owner.id], plannedEndDate: end,
                            status: .pendingConfirmation, inboxState: .pending)
        try store.createWorkItem(item)
        let app = AppState(storeFactory: { store }, pendingTranscriptionRootURL: directory.appendingPathComponent("asr"), resumePendingTranscriptions: false)
        #expect(app.setWorkItemStatus(item.id, status: .inProgress))
        #expect(app.pendingConfirmationWorkItems.contains { $0.id == item.id })
        #expect(!app.calendarReadyWorkItems.contains { $0.id == item.id })
        #expect(app.confirmWorkItem(item.id))
        let imported = try #require(app.workItems.first { $0.id == item.id })
        #expect(imported.inboxState == .imported)
        #expect(imported.status == .inProgress)
        #expect(imported.plannedStartDate == end)
        #expect(imported.importedAt != nil)
        #expect(!app.pendingConfirmationWorkItems.contains { $0.id == item.id })
        #expect(app.setWorkItemStatus(item.id, status: .pendingConfirmation))
        #expect(!app.pendingConfirmationWorkItems.contains { $0.id == item.id })
        #expect(app.returnWorkItemToInbox(item.id))
        #expect(app.pendingConfirmationWorkItems.contains { $0.id == item.id })
        #expect(app.workItems.first { $0.id == item.id }?.importedAt == nil)
    }

    @Test("Batch imports valid tasks and reports incomplete ones; ignored tasks survive restart")
    func partialBatchAndIgnore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AppPersistenceStore(path: directory.appendingPathComponent("test.sqlite").path)
        let owner = VoiceprintPerson(id: "owner", displayName: "负责人")
        try store.upsertPerson(owner)
        let end = try #require(WorkItemDate.date(from: "2026-10-25"))
        try store.createWorkItem(WorkItem(id: "ready", title: "已补齐", ownerPersonIDs: [owner.id], plannedEndDate: end, status: .pendingConfirmation, inboxState: .pending))
        try store.createWorkItem(WorkItem(id: "missing", title: "缺少期限", ownerPersonIDs: [owner.id], status: .pendingConfirmation, inboxState: .pending))
        let app = AppState(storeFactory: { store }, pendingTranscriptionRootURL: directory.appendingPathComponent("asr"), resumePendingTranscriptions: false)
        let errors = app.importWorkItems(ids: ["ready", "missing"])
        #expect(errors.count == 1)
        #expect(errors.first?.contains("缺少期限") == true)
        #expect(app.workItems.first { $0.id == "ready" }?.inboxState == .imported)
        #expect(app.workItems.first { $0.id == "missing" }?.plannedEndDate == nil)
        #expect(app.ignoreWorkItem("missing"))
        let reopened = AppState(storeFactory: { store }, pendingTranscriptionRootURL: directory.appendingPathComponent("asr2"), resumePendingTranscriptions: false)
        #expect(!reopened.pendingConfirmationWorkItems.contains { $0.id == "missing" || $0.id == "ready" })
        #expect(reopened.workItems.first { $0.id == "missing" }?.inboxState == .ignored)
    }
}
