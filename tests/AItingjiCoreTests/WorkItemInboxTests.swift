import Foundation
import Testing
@testable import AItingjiCore

@Test
func workItemInboxDefaultsAndCodableBackwardsCompatibility() throws {
    let pending = WorkItem(title: "待确认", status: .pendingConfirmation)
    let imported = WorkItem(title: "已导入")
    #expect(pending.inboxState == .pending)
    #expect(pending.importedAt == nil)
    #expect(imported.inboxState == .imported)
    #expect(imported.importedAt == imported.createdAt)

    let oldJSON = """
    {"id":"legacy","title":"旧任务","status":"not_started","priority":"normal","source":"manual","createdAt":0,"updatedAt":0}
    """
    let decoded = try JSONDecoder().decode(WorkItem.self, from: Data(oldJSON.utf8))
    #expect(decoded.inboxState == .imported)
    #expect(decoded.importedAt == decoded.createdAt)
}

@Test
func workItemInboxMigrationRunsOnceAndMapsLegacyStatus() throws {
    let database = try Database(path: ":memory:")
    defer { database.close() }
    try database.migrate()
    let repository = WorkItemRepository(database: database)
    let timestamp = Date(timeIntervalSince1970: 100)
    try repository.create(WorkItem(id: "legacy-pending", title: "待确认", status: .pendingConfirmation, createdAt: timestamp))
    try repository.create(WorkItem(id: "legacy-active", title: "进行中", status: .inProgress, createdAt: timestamp))
    try database.execute("ALTER TABLE work_items DROP COLUMN inbox_state;")
    try database.execute("ALTER TABLE work_items DROP COLUMN imported_at;")

    try database.migrate()
    #expect(try repository.get(id: "legacy-pending")?.inboxState == .pending)
    #expect(try repository.get(id: "legacy-pending")?.importedAt == nil)
    #expect(try repository.get(id: "legacy-active")?.inboxState == .imported)
    #expect(try repository.get(id: "legacy-active")?.importedAt == timestamp)

    try database.execute(
        "UPDATE work_items SET inbox_state = 'ignored', imported_at = NULL WHERE id = 'legacy-active';"
    )
    try database.migrate()
    #expect(try repository.get(id: "legacy-active")?.inboxState == .ignored)
    #expect(try repository.get(id: "legacy-active")?.importedAt == nil)
}

@Test
func externalMergesRefreshOriginPreserveWorkItemAndKeepInboxDecision() throws {
    let database = try Database(path: ":memory:")
    defer { database.close() }
    try database.migrate()
    let repository = WorkItemRepository(database: database)
    let original = WorkItem(
        id: "external-local", title: "本地改名", detail: "本地详情", status: .inProgress,
        priority: .high, tags: ["自定义"], inboxState: .pending
    )
    let oldExternal = WorkItemExternalOrigin(
        profile: "corp:user-a", resourceType: "todo", resourceID: "todo-1",
        sourceStatus: "in_progress", syncedAt: Date(timeIntervalSince1970: 1), businessIdentity: "CRM-17"
    )
    let oldOrigin = WorkItemOrigin(
        id: "external-origin", workItemID: original.id, source: .dingtalkTodo,
        sourceKey: "todo:corp:user-a:todo-1", rawTitle: "旧来源标题", external: oldExternal
    )
    try repository.create(original, origins: [oldOrigin])

    var incoming = WorkItem(id: "fresh-candidate", title: "来源新标题", detail: "来源详情", source: .dingtalkTodo)
    incoming.inboxState = .pending
    let newExternal = WorkItemExternalOrigin(
        profile: "corp:user-a", resourceType: "todo", resourceID: "todo-1",
        url: "https://example.invalid/todo-1", sourceStatus: "in_progress",
        syncedAt: Date(timeIntervalSince1970: 20), businessIdentity: "CRM-17"
    )
    let candidate = WorkItemImportCandidate(
        item: incoming,
        origin: WorkItemOrigin(
            id: "candidate-origin", workItemID: incoming.id, source: .dingtalkTodo,
            sourceKey: "todo:corp:user-a:todo-1", rawTitle: "最新来源标题", rawOwnerNames: ["来源负责人"],
            rawDeadline: "周五", external: newExternal
        )
    )
    _ = try repository.mergeGeneratedWorkItems([candidate])
    _ = try repository.mergeGeneratedWorkItems([candidate])

    let loaded = try #require(try repository.get(id: original.id))
    #expect(loaded.title == "本地改名")
    #expect(loaded.detail == "本地详情")
    #expect(loaded.priority == .high)
    #expect(loaded.tags == ["自定义"])
    #expect(loaded.inboxState == .pending)
    let origin = try #require(repository.listOrigins(workItemID: original.id).first)
    #expect(origin.rawTitle == "最新来源标题")
    #expect(origin.rawOwnerNames == ["来源负责人"])
    #expect(origin.rawDeadline == "周五")
    #expect(origin.external == newExternal)
    #expect(try repository.list().count == 1)
}

@Test
func externalBusinessIdentityIsExplicitAndAccountScoped() throws {
    let database = try Database(path: ":memory:")
    defer { database.close() }
    try database.migrate()
    let repository = WorkItemRepository(database: database)

    func candidate(id: String, key: String, profile: String, identity: String?) -> WorkItemImportCandidate {
        let item = WorkItem(id: id, title: "同名任务", source: .dingtalkTodo, inboxState: .pending)
        return WorkItemImportCandidate(
            item: item,
            origin: WorkItemOrigin(
                id: "origin-\(id)", workItemID: id, source: .dingtalkTodo,
                sourceKey: key, rawTitle: "同名任务",
                external: WorkItemExternalOrigin(
                    profile: profile, resourceType: "todo", resourceID: id,
                    sourceStatus: "active", businessIdentity: identity
                )
            )
        )
    }

    let first = candidate(id: "a-1", key: "account-a:item-1", profile: "corp:user-a", identity: "BUS-1")
    let correlated = candidate(id: "a-2", key: "account-a:item-2", profile: "corp:user-a", identity: "BUS-1")
    let isolated = candidate(id: "b-1", key: "account-b:item-1", profile: "corp:user-b", identity: "BUS-1")
    let noIdentity = candidate(id: "a-3", key: "account-a:item-3", profile: "corp:user-a", identity: nil)
    let noIdentityAgain = candidate(id: "a-4", key: "account-a:item-4", profile: "corp:user-a", identity: nil)

    let firstResult = try repository.mergeGeneratedWorkItems([first])
    let correlatedResult = try repository.mergeGeneratedWorkItems([correlated])
    let isolatedResult = try repository.mergeGeneratedWorkItems([isolated])
    let noIdentityResult = try repository.mergeGeneratedWorkItems([noIdentity, noIdentityAgain])
    #expect(firstResult.first?.id == correlatedResult.first?.id)
    #expect(isolatedResult.first?.id == "b-1")
    #expect(noIdentityResult.map(\.id) == ["a-3", "a-4"])
    #expect(try repository.list().count == 4)
}

@Test
func deletedAndIgnoredExternalItemsAreNotResurrectedAndCompletedPendingItemsExitInbox() throws {
    let database = try Database(path: ":memory:")
    defer { database.close() }
    try database.migrate()
    let repository = WorkItemRepository(database: database)

    func candidate(id: String, key: String, state: WorkItemInboxState, sourceStatus: String) -> WorkItemImportCandidate {
        let item = WorkItem(id: id, title: "外部任务", source: .dingtalkTodo, inboxState: state)
        return WorkItemImportCandidate(
            item: item,
            origin: WorkItemOrigin(
                id: "origin-\(id)", workItemID: id, source: .dingtalkTodo,
                sourceKey: key, rawTitle: item.title,
                external: WorkItemExternalOrigin(
                    profile: "corp:user", resourceType: "todo", resourceID: id,
                    sourceStatus: sourceStatus
                )
            )
        )
    }

    let deleted = candidate(id: "deleted", key: "todo:deleted", state: .pending, sourceStatus: "active")
    _ = try repository.mergeGeneratedWorkItems([deleted])
    try repository.delete(id: "deleted")
    #expect(try repository.mergeGeneratedWorkItems([deleted]).isEmpty)
    #expect(try repository.get(id: "deleted") == nil)

    let completed = candidate(id: "completed", key: "todo:completed", state: .pending, sourceStatus: "COMPLETED")
    let completedItem = try #require(repository.mergeGeneratedWorkItems([completed]).first)
    #expect(completedItem.inboxState == .ignored)

    let imported = candidate(id: "imported", key: "todo:imported", state: .imported, sourceStatus: "completed")
    _ = try repository.mergeGeneratedWorkItems([imported])
    #expect(try repository.get(id: "imported")?.inboxState == .imported)

    let ignored = candidate(id: "ignored", key: "todo:ignored", state: .ignored, sourceStatus: "active")
    _ = try repository.mergeGeneratedWorkItems([ignored])
    _ = try repository.mergeGeneratedWorkItems([candidate(id: "ignored-new", key: "todo:ignored", state: .pending, sourceStatus: "active")])
    #expect(try repository.get(id: "ignored")?.inboxState == .ignored)
    #expect(try repository.get(id: "ignored-new") == nil)
}
