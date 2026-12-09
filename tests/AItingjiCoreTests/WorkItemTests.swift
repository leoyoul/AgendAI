import Foundation
import Testing
@testable import AItingjiCore

@Test
func workItemStatusTransitionsAreUnrestrictedAndOverdueRule() {
    for source in WorkItemStatus.allCases {
        for target in WorkItemStatus.allCases {
            #expect(source.canTransition(to: target))
        }
    }

    let calendar = testCalendar()
    let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: Date()))!
    let overdue = WorkItem(
        title: "逾期任务",
        plannedEndDate: yesterday,
        status: .inProgress
    )
    #expect(overdue.isOverdue(calendar: calendar))
    #expect(!WorkItem(title: "已完成", plannedEndDate: yesterday, status: .completed).isOverdue(calendar: calendar))
    #expect(!WorkItem(title: "已取消", plannedEndDate: yesterday, status: .cancelled).isOverdue(calendar: calendar))
}

@Test
func workItemCalendarReadinessRequiresConfirmationFields() {
    let date = makeDate(year: 2026, month: 9, day: 16, calendar: testCalendar())
    let ready = WorkItem(
        title: "可排期任务",
        ownerPersonIDs: ["person-1"],
        plannedEndDate: date,
        status: .notStarted
    )
    #expect(ready.isCalendarReady)
    #expect(!ready.needsConfirmation)

    #expect(!WorkItem(
        title: "待确认任务",
        ownerPersonIDs: ["person-1"],
        plannedEndDate: date,
        status: .pendingConfirmation
    ).isCalendarReady)
    #expect(!WorkItem(
        title: "缺少负责人",
        plannedEndDate: date,
        status: .notStarted
    ).isCalendarReady)
    #expect(!WorkItem(
        title: "缺少截止日期",
        ownerPersonIDs: ["person-1"],
        status: .notStarted
    ).isCalendarReady)
}

@Test
func workItemDateParserSupportsCommonFormatsAndRejectsInvalidDates() {
    let calendar = testCalendar()
    let reference = makeDate(year: 2026, month: 9, day: 16, calendar: calendar)

    #expect(WorkItemDate.key(WorkItemDateParser.parse("2026年10月2日", referenceDate: reference, calendar: calendar)!, calendar: calendar) == "2026-10-02")
    #expect(WorkItemDate.key(WorkItemDateParser.parse("10月3日截止", referenceDate: reference, calendar: calendar)!, calendar: calendar) == "2026-10-03")
    #expect(WorkItemDate.key(WorkItemDateParser.parse("2026/10/04（待确认）", referenceDate: reference, calendar: calendar)!, calendar: calendar) == "2026-10-04")
    #expect(WorkItemDate.key(WorkItemDateParser.parse("10/05 截止", referenceDate: reference, calendar: calendar)!, calendar: calendar) == "2026-10-05")
    #expect(WorkItemDateParser.parse("2026年2月30日", referenceDate: reference, calendar: calendar) == nil)
    #expect(WorkItemDateParser.parse("待确认", referenceDate: reference, calendar: calendar) == nil)
}

@Test
func workItemDefaultDeadlineIsSevenDaysAfterStartAcrossMonthAndYear() {
    let calendar = testCalendar()
    let normalStart = makeDate(year: 2026, month: 9, day: 16, calendar: calendar)
    let yearEndStart = makeDate(year: 2026, month: 12, day: 28, calendar: calendar)

    #expect(WorkItemDate.key(WorkItemDate.addingDays(normalStart, 7, calendar: calendar), calendar: calendar) == "2026-09-23")
    #expect(WorkItemDate.key(WorkItemDate.addingDays(yearEndStart, 7, calendar: calendar), calendar: calendar) == "2027-01-04")
}

@Test
func workItemRepositoryRoundTripsEditableFieldsAndRejectsInvalidDateRange() throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let calendar = testCalendar()
    let start = makeDate(year: 2026, month: 9, day: 16, calendar: calendar)
    let end = makeDate(year: 2026, month: 9, day: 20, calendar: calendar)
    let item = WorkItem(
        id: "work-item-round-trip",
        title: "准备发布说明",
        detail: "整理变更内容",
        deliverable: "发布说明文档",
        acceptanceCriteria: "产品确认",
        ownerPersonIDs: ["person-1", "person-2"],
        ownerNameHints: ["未匹配同事"],
        sourceDeadlineText: "9月20日前",
        plannedStartDate: start,
        plannedEndDate: end,
        status: .inProgress,
        priority: .high,
        tags: ["发布", "产品"],
        completionNote: "已完成初稿",
        completedAt: nil,
        sourceMeetingID: "meeting-1",
        sourceMeetingTitle: "版本评审",
        source: .meetingMinutes,
        createdAt: start,
        updatedAt: end
    )

    try repository.create(item)
    let loaded = try #require(try repository.get(id: item.id))
    #expect(loaded.title == item.title)
    #expect(loaded.ownerPersonIDs == item.ownerPersonIDs)
    #expect(loaded.ownerNameHints == item.ownerNameHints)
    #expect(loaded.plannedStartDate == start)
    #expect(loaded.plannedEndDate == end)
    #expect(loaded.priority == .high)
    #expect(loaded.tags == item.tags)
    #expect(loaded.source == .meetingMinutes)

    let invalid = WorkItem(
        id: "invalid-range",
        title: "日期错误",
        plannedStartDate: end,
        plannedEndDate: start
    )
    #expect(throws: WorkItemRepositoryError.invalidDateRange) {
        try repository.create(invalid)
    }
}

@Test
func generatedWorkItemsMergeIdempotentlyAndPreserveUserEdits() throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let calendar = testCalendar()
    let meetingDate = makeDate(year: 2026, month: 9, day: 16, calendar: calendar)
    let deadline = makeDate(year: 2026, month: 9, day: 20, calendar: calendar)
    let generated = WorkItem(
        id: "generated-minutes-id",
        title: "确认发布范围",
        ownerPersonIDs: ["person-1"],
        plannedStartDate: meetingDate,
        plannedEndDate: deadline,
        status: .pendingConfirmation,
        sourceMeetingID: "meeting-1",
        sourceMeetingTitle: "版本评审",
        source: .meetingMinutes
    )
    let minutesOrigin = WorkItemOrigin(
        id: "origin-minutes",
        workItemID: generated.id,
        source: .meetingMinutes,
        sourceKey: "minutes:meeting-1:action-1",
        meetingID: "meeting-1",
        meetingTitle: "版本评审",
        rawTitle: generated.title,
        rawOwnerNames: ["张三"],
        rawDeadline: "9月20日"
    )

    let first = try repository.mergeGeneratedWorkItems([
        WorkItemImportCandidate(item: generated, origin: minutesOrigin)
    ])
    #expect(first.map(\.id) == [generated.id])

    var edited = generated
    edited.title = "用户已改标题"
    edited.status = .inProgress
    edited.priority = .high
    edited.tags = ["重点"]
    edited.updatedAt = deadline
    try repository.update(edited)

    let analysisOrigin = WorkItemOrigin(
        id: "origin-analysis",
        workItemID: "generated-analysis-id",
        source: .meetingAnalysis,
        sourceKey: "analysis:meeting-1:todo-1",
        meetingID: "meeting-1",
        meetingTitle: "版本评审",
        rawTitle: generated.title
    )
    let analysisCandidate = WorkItemImportCandidate(
        item: WorkItem(
            id: "generated-analysis-id",
            title: generated.title,
            ownerPersonIDs: generated.ownerPersonIDs,
            plannedStartDate: meetingDate,
            plannedEndDate: deadline,
            status: .pendingConfirmation,
            sourceMeetingID: "meeting-1",
            sourceMeetingTitle: "版本评审",
            source: .meetingAnalysis
        ),
        origin: analysisOrigin
    )
    _ = try repository.mergeGeneratedWorkItems([analysisCandidate])
    _ = try repository.mergeGeneratedWorkItems([WorkItemImportCandidate(item: generated, origin: minutesOrigin)])

    let loaded = try #require(try repository.get(id: generated.id))
    #expect(loaded.title == "用户已改标题")
    #expect(loaded.status == .inProgress)
    #expect(loaded.priority == .high)
    #expect(loaded.tags == ["重点"])
    #expect((try repository.list()).count == 1)
    #expect((try repository.listOrigins(workItemID: generated.id)).count == 2)
}

@Test
func minutesSynchronizationIsIdempotentAndPreservesExecutionFields() throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let start = makeDate(year: 2026, month: 9, day: 16, calendar: testCalendar())
    let end = makeDate(year: 2026, month: 9, day: 20, calendar: testCalendar())
    let existing = WorkItem(
        id: "minutes-sync-item", title: "旧标题", detail: "旧详情",
        ownerPersonIDs: ["old-owner"], plannedStartDate: start, plannedEndDate: end,
        status: .inProgress, priority: .high, tags: ["人工标签"],
        completionNote: "执行记录", completedAt: end
    )
    let oldOrigin = WorkItemOrigin(
        id: "minutes-sync-old-origin", workItemID: existing.id,
        source: .meetingMinutes, sourceKey: "minutes:old-key", rawTitle: "旧标题"
    )
    try repository.create(existing, origins: [oldOrigin])

    let candidateItem = WorkItem(
        id: "generated-new-id", title: "新标题", detail: "新详情", deliverable: "交付物",
        acceptanceCriteria: "验收标准", ownerPersonIDs: ["new-owner"], ownerNameHints: ["张三"],
        sourceDeadlineText: "9月25日前", plannedStartDate: start.addingTimeInterval(86_400),
        plannedEndDate: end.addingTimeInterval(5 * 86_400), status: .notStarted,
        priority: .low, tags: ["生成标签"]
    )
    let candidate = WorkItemImportCandidate(
        item: candidateItem,
        origin: WorkItemOrigin(
            id: "minutes-sync-new-origin", workItemID: candidateItem.id,
            source: .meetingMinutes, sourceKey: "minutes:new-key", rawTitle: candidateItem.title
        )
    )
    let first = try repository.synchronizeMinutesWorkItem(
        candidate, previousSourceKey: "minutes:old-key", statusChanged: false
    )
    let second = try repository.synchronizeMinutesWorkItem(
        candidate, previousSourceKey: "minutes:old-key", statusChanged: false
    )
    #expect(first.id == existing.id)
    #expect(second.id == existing.id)
    #expect(try repository.list().count == 1)
    #expect(first.title == "新标题")
    #expect(first.plannedStartDate == start)
    #expect(first.plannedEndDate == candidateItem.plannedEndDate)
    #expect(first.status == .inProgress)
    #expect(first.completedAt == existing.completedAt)
    #expect(first.priority == .high)
    #expect(first.tags == ["人工标签"])
    #expect(first.completionNote == "执行记录")
    #expect(Set(try repository.listOrigins(workItemID: existing.id).map(\.sourceKey)) == ["minutes:old-key", "minutes:new-key"])

    var invalidRangeItem = candidateItem
    invalidRangeItem.plannedEndDate = start.addingTimeInterval(-86_400)
    let invalidRangeCandidate = WorkItemImportCandidate(item: invalidRangeItem, origin: candidate.origin)
    #expect(throws: WorkItemRepositoryError.invalidDateRange) {
        try repository.synchronizeMinutesWorkItem(
            invalidRangeCandidate, previousSourceKey: "minutes:old-key", statusChanged: false
        )
    }
    #expect(try repository.get(id: existing.id)?.plannedEndDate == candidateItem.plannedEndDate)
}

@Test
func minutesSynchronizationAppliesExplicitStatusChangesAndRejectsAmbiguousSources() throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let first = WorkItem(id: "sync-first", title: "第一项")
    let second = WorkItem(id: "sync-second", title: "第二项")
    try repository.create(first, origins: [WorkItemOrigin(
        id: "sync-first-origin", workItemID: first.id, source: .meetingMinutes,
        sourceKey: "minutes:stable", rawTitle: first.title
    )])
    try repository.create(second, origins: [WorkItemOrigin(
        id: "sync-second-origin", workItemID: second.id, source: .meetingMinutes,
        sourceKey: "minutes:previous", rawTitle: second.title
    )])
    let candidateItem = WorkItem(
        id: "sync-candidate", title: "完成项", ownerPersonIDs: ["owner"],
        plannedEndDate: makeDate(year: 2026, month: 10, day: 1, calendar: testCalendar()),
        status: .completed, completedAt: Date(timeIntervalSince1970: 123)
    )
    let candidate = WorkItemImportCandidate(item: candidateItem, origin: WorkItemOrigin(
        id: "sync-candidate-origin", workItemID: candidateItem.id,
        source: .meetingMinutes, sourceKey: "minutes:stable", rawTitle: candidateItem.title
    ))
    #expect(throws: WorkItemRepositoryError.ambiguousOrigin(sourceKey: "minutes:stable, minutes:previous")) {
        try repository.synchronizeMinutesWorkItem(candidate, previousSourceKey: "minutes:previous", statusChanged: true)
    }
    let single = try repository.synchronizeMinutesWorkItem(candidate, previousSourceKey: "", statusChanged: true)
    #expect(single.id == first.id)
    #expect(single.status == .completed)
    #expect(single.completedAt == candidateItem.completedAt)
}

@Test
func minutesSynchronizationCallbackFailureRollsBackNewItemAndOrigin() throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let item = WorkItem(id: "callback-candidate", title: "回滚任务", status: .pendingConfirmation)
    let candidate = WorkItemImportCandidate(item: item, origin: WorkItemOrigin(
        id: "callback-origin", workItemID: item.id, source: .meetingMinutes,
        sourceKey: "minutes:callback", rawTitle: item.title
    ))
    #expect(throws: WorkItemRepositoryError.invalidRecord) {
        try repository.synchronizeMinutesWorkItem(
            candidate, previousSourceKey: "", statusChanged: false,
            beforeCommit: { throw WorkItemRepositoryError.invalidRecord }
        )
    }
    #expect(try repository.get(id: item.id) == nil)
    #expect(try repository.listOrigins(workItemID: item.id).isEmpty)

    let existing = WorkItem(
        id: "callback-existing", title: "提交前标题", status: .pendingConfirmation
    )
    try repository.create(existing, origins: [WorkItemOrigin(
        id: "callback-existing-origin", workItemID: existing.id,
        source: .meetingMinutes, sourceKey: "minutes:callback-old", rawTitle: existing.title
    )])
    var changed = existing
    changed.title = "不应保留的更新"
    let updateCandidate = WorkItemImportCandidate(item: changed, origin: WorkItemOrigin(
        id: "callback-update-origin", workItemID: changed.id,
        source: .meetingMinutes, sourceKey: "minutes:callback-new", rawTitle: changed.title
    ))
    #expect(throws: WorkItemRepositoryError.invalidRecord) {
        try repository.synchronizeMinutesWorkItem(
            updateCandidate, previousSourceKey: "minutes:callback-old", statusChanged: false,
            beforeCommit: { throw WorkItemRepositoryError.invalidRecord }
        )
    }
    #expect(try repository.get(id: existing.id)?.title == existing.title)
    #expect(try repository.listOrigins(workItemID: existing.id).map(\.sourceKey) == ["minutes:callback-old"])
}

@Test(arguments: [false, true])
func minutesSynchronizationOfDeletedTaskRunsCallbackAndKeepsDeletion(legacy: Bool) throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let item = WorkItem(id: "deleted-minutes", title: "删除前的任务")
    let stableKey = "minutes:meeting:action:stable-id"
    let previousKey = legacy ? "minutes:meeting:legacy-fingerprint" : stableKey
    try repository.create(item, origins: [WorkItemOrigin(
        workItemID: item.id, source: .meetingMinutes,
        sourceKey: previousKey, rawTitle: item.title
    )])
    try repository.delete(id: item.id)
    let candidate = WorkItemImportCandidate(
        item: WorkItem(id: "deleted-minutes-candidate", title: "删除后编辑的纪要"),
        origin: WorkItemOrigin(
            workItemID: "deleted-minutes-candidate", source: .meetingMinutes,
            sourceKey: stableKey, rawTitle: "删除后编辑的纪要"
        )
    )
    var callbackCount = 0
    try repository.synchronizeMinutesWorkItem(
        candidate, previousSourceKey: previousKey, statusChanged: false,
        beforeCommit: { callbackCount += 1 }
    )
    #expect(callbackCount == 1)
    #expect(try repository.list().isEmpty)
    #expect(try repository.listOrigins(workItemID: item.id).isEmpty)
    #expect(try repository.listOrigins(workItemID: candidate.item.id).isEmpty)
    // Reopening/restoring minutes merges by the new stable key alone.
    #expect(try repository.mergeGeneratedWorkItems([candidate]).isEmpty)
    #expect(try repository.list().isEmpty)
}

@Test(arguments: [false, true])
func minutesSynchronizationOfDeletedTaskPropagatesCallbackFailure(legacy: Bool) throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let item = WorkItem(id: "deleted-callback-task", title: "已删除任务")
    let stableKey = "minutes:callback:action:stable-id"
    let previousKey = legacy ? "minutes:callback:legacy-fingerprint" : stableKey
    try repository.create(item, origins: [WorkItemOrigin(
        workItemID: item.id, source: .meetingMinutes,
        sourceKey: previousKey, rawTitle: item.title
    )])
    try repository.delete(id: item.id)
    let candidate = WorkItemImportCandidate(item: item, origin: WorkItemOrigin(
        workItemID: item.id, source: .meetingMinutes,
        sourceKey: stableKey, rawTitle: item.title
    ))
    #expect(throws: WorkItemRepositoryError.invalidRecord) {
        try repository.synchronizeMinutesWorkItem(
            candidate, previousSourceKey: previousKey, statusChanged: false,
            beforeCommit: { throw WorkItemRepositoryError.invalidRecord }
        )
    }
    #expect(try repository.list().isEmpty)
    #expect(try repository.listOrigins(workItemID: item.id).isEmpty)
    let tombstones = try database.query("SELECT source_key FROM work_item_source_tombstones")
        .compactMap { $0["source_key"]?.stringValue }
    // A failed save must roll back a newly carried-forward stable tombstone.
    #expect(tombstones == [previousKey])
}

@Test
func deletingMeetingDetachesSourceButKeepsWorkItemAndSnapshot() throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let item = WorkItem(
        id: "detached-item",
        title: "跟进会议结论",
        sourceMeetingID: "meeting-to-delete",
        sourceMeetingTitle: "会议标题快照",
        source: .meetingMinutes
    )
    let origin = WorkItemOrigin(
        id: "detached-origin",
        workItemID: item.id,
        source: .meetingMinutes,
        sourceKey: "minutes:meeting-to-delete:action-1",
        meetingID: "meeting-to-delete",
        meetingTitle: "会议标题快照",
        rawTitle: item.title
    )
    try repository.create(item, origins: [origin])
    try repository.detachMeetingSource(meetingID: "meeting-to-delete")

    let loaded = try #require(try repository.get(id: item.id))
    let loadedOrigin = try #require(try repository.listOrigins(workItemID: item.id).first)
    #expect(loaded.sourceMeetingID == nil)
    #expect(loaded.sourceMeetingTitle == "会议标题快照")
    #expect(loadedOrigin.meetingID == nil)
    #expect(loadedOrigin.meetingTitle == "会议标题快照")
}

@Test
func batchDeletingWorkItemsRemovesOriginsAndRollsBackWhenAnIDIsMissing() throws {
    let database = try makeWorkItemDatabase()
    defer { database.close() }
    let repository = WorkItemRepository(database: database)
    let first = WorkItem(id: "batch-first", title: "第一项")
    let second = WorkItem(id: "batch-second", title: "第二项")
    let firstOrigin = WorkItemOrigin(
        id: "batch-origin-first",
        workItemID: first.id,
        source: .meetingMinutes,
        sourceKey: "batch:first",
        rawTitle: first.title
    )
    let secondOrigin = WorkItemOrigin(
        id: "batch-origin-second",
        workItemID: second.id,
        source: .meetingAnalysis,
        sourceKey: "batch:second",
        rawTitle: second.title
    )

    try repository.create(first, origins: [firstOrigin])
    try repository.create(second, origins: [secondOrigin])

    #expect(throws: WorkItemRepositoryError.missingWorkItem) {
        try repository.delete(ids: [first.id, "missing-batch-item"])
    }
    #expect(try repository.get(id: first.id) != nil)
    #expect(try repository.get(id: second.id) != nil)

    try repository.delete(ids: [first.id, first.id, second.id])
    #expect(try repository.list().isEmpty)
    #expect(try repository.listOrigins(workItemID: first.id).isEmpty)
    #expect(try repository.listOrigins(workItemID: second.id).isEmpty)

    try repository.delete(ids: [])
}

private func makeWorkItemDatabase() throws -> Database {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("ai-tingji-work-items-\(UUID().uuidString).sqlite")
        .path
    let database = try Database(path: path)
    try database.migrate()
    return database
}

private func testCalendar() -> Calendar {
    Calendar.current
}

private func makeDate(year: Int, month: Int, day: Int, calendar: Calendar) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day))!
}
