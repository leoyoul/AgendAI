import Foundation

public enum WorkItemRepositoryError: Error, Equatable, LocalizedError, Sendable {
    case invalidTitle
    case invalidDateRange
    case invalidStatusTransition
    case missingWorkItem
    case invalidRecord
    case ambiguousOrigin(sourceKey: String)
    case missingConfirmationFields

    public var errorDescription: String? {
        switch self {
        case .invalidTitle: "任务标题不能为空。"
        case .invalidDateRange: "计划结束日期不能早于计划开始日期。"
        case .invalidStatusTransition: "任务状态不能这样变更。"
        case .missingWorkItem: "找不到工作项。"
        case .invalidRecord: "工作项数据无效。"
        case .ambiguousOrigin(let sourceKey): "来源键“\(sourceKey)”关联到多个工作项，无法同步。"
        case .missingConfirmationFields: "已确认任务必须包含一名负责人和计划结束日期。"
        }
    }
}

public struct WorkItemRepository: Sendable {
    private let database: Database
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(database: Database) {
        self.database = database
    }

    public func create(_ item: WorkItem, origins: [WorkItemOrigin] = []) throws {
        try validate(item)
        try database.transaction {
            try insert(item)
            for origin in origins {
                try insert(origin)
            }
        }
    }

    public func update(_ item: WorkItem) throws {
        try validate(item)
        var persisted = item
        if persisted.inboxState == .imported, persisted.importedAt == nil {
            persisted.importedAt = Date()
        }
        let changes = try database.executeReturningChanges(
            """
            UPDATE work_items SET
                title = ?, detail = ?, deliverable = ?, acceptance_criteria = ?,
                owner_person_ids = ?, owner_name_hints = ?, source_deadline_text = ?,
                planned_start_date = ?, planned_end_date = ?, status = ?, priority = ?,
                tags_json = ?, completion_note = ?, completed_at = ?, source_meeting_id = ?,
                source_meeting_title = ?, source = ?, updated_at = ?, inbox_state = ?, imported_at = ?
            WHERE id = ?
            """,
            bindings: bindings(for: persisted, includeCreatedAt: false) + [.text(item.id)]
        )
        guard changes == 1 else { throw WorkItemRepositoryError.missingWorkItem }
    }

    public func delete(id: WorkItem.ID) throws {
        try database.transaction {
            try tombstoneOrigins(workItemIDs: [id])
            let changes = try database.executeReturningChanges(
                "DELETE FROM work_items WHERE id = ?",
                bindings: [.text(id)]
            )
            guard changes == 1 else { throw WorkItemRepositoryError.missingWorkItem }
        }
    }

    public func delete(ids: [WorkItem.ID]) throws {
        var uniqueIDs: [WorkItem.ID] = []
        for id in ids where !id.isEmpty {
            if !uniqueIDs.contains(id) {
                uniqueIDs.append(id)
            }
        }
        guard !uniqueIDs.isEmpty else { return }

        let placeholders = Array(repeating: "?", count: uniqueIDs.count).joined(separator: ", ")
        try database.transaction {
            try tombstoneOrigins(workItemIDs: uniqueIDs)
            let changes = try database.executeReturningChanges(
                "DELETE FROM work_items WHERE id IN (\(placeholders))",
                bindings: uniqueIDs.map(SQLiteValue.text)
            )
            guard changes == uniqueIDs.count else {
                throw WorkItemRepositoryError.missingWorkItem
            }
        }
    }

    public func detachMeetingSource(meetingID: Meeting.ID) throws {
        try database.transaction {
            try database.execute(
                "UPDATE work_items SET source_meeting_id = NULL, updated_at = ? WHERE source_meeting_id = ?",
                bindings: [.real(Date().timeIntervalSince1970), .text(meetingID)]
            )
            try database.execute(
                "UPDATE work_item_origins SET meeting_id = NULL WHERE meeting_id = ?",
                bindings: [.text(meetingID)]
            )
        }
    }

    public func get(id: WorkItem.ID) throws -> WorkItem? {
        try database.query(
            "SELECT * FROM work_items WHERE id = ?",
            bindings: [.text(id)]
        ).first.map(decode)
    }

    public func list() throws -> [WorkItem] {
        try database.query(
            "SELECT * FROM work_items ORDER BY COALESCE(planned_start_date, '9999-12-31'), updated_at DESC, id"
        ).map(decode)
    }

    public func listOrigins(workItemID: WorkItem.ID) throws -> [WorkItemOrigin] {
        try database.query(
            """
            SELECT * FROM work_item_origins
            WHERE work_item_id = ?
            ORDER BY created_at, id
            """,
            bindings: [.text(workItemID)]
        ).map(decodeOrigin)
    }

    public func loadWorkItemOrigins(workItemID: WorkItem.ID) throws -> [WorkItemOrigin] {
        try listOrigins(workItemID: workItemID)
    }

    /// Regenerated minutes replace only unimported actions from that document.
    /// Imported, ignored, and multi-source tasks retain their local history.
    public func reconcileMinutesWorkItems(meetingID: Meeting.ID, activeSourceKeys: Set<String>) throws {
        try database.transaction {
            let originsByItem = Dictionary(grouping: try loadAllWorkItemOrigins(), by: \.workItemID)
            let obsolete = try list().filter { item in
                guard item.inboxState == .pending, item.sourceMeetingID == meetingID,
                      let origins = originsByItem[item.id], !origins.isEmpty else { return false }
                return origins.allSatisfy {
                    $0.source == .meetingMinutes && $0.meetingID == meetingID
                        && !activeSourceKeys.contains($0.sourceKey)
                }
            }
            let ids = obsolete.map(\.id)
            if !ids.isEmpty {
                try tombstoneOrigins(workItemIDs: ids)
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
                try database.execute("DELETE FROM work_items WHERE id IN (\(placeholders))", bindings: ids.map(SQLiteValue.text))
            }
        }
    }

    public func addOrigin(_ origin: WorkItemOrigin) throws {
        try insert(origin)
    }

    /// 幂等合并会议生成的工作项，绝不覆盖已有工作项的用户编辑字段。
    @discardableResult
    public func mergeGeneratedWorkItems(_ candidates: [WorkItemImportCandidate]) throws -> [WorkItem] {
        guard !candidates.isEmpty else { return [] }
        return try database.transaction {
            var existing = try list()
            var allOrigins = try loadAllWorkItemOrigins()
            var merged: [WorkItem] = []
            for candidate in candidates {
                if try isTombstoned(candidate.origin.sourceKey) { continue }

                if isExternal(candidate) {
                    if let origin = allOrigins.first(where: { $0.sourceKey == candidate.origin.sourceKey }),
                       let item = existing.first(where: { $0.id == origin.workItemID }) {
                        try refreshExternalOrigin(candidate.origin, existing: origin)
                        if let index = allOrigins.firstIndex(where: { $0.id == origin.id }) {
                            allOrigins[index] = replacingOriginFields(origin, with: candidate.origin)
                        }
                        try applyCompletedExternalStatus(candidate.origin.external, workItemID: item.id)
                        merged.append(try get(id: item.id) ?? item)
                        continue
                    }

                    let identity = candidate.origin.external?.businessIdentity
                    let profile = candidate.origin.external?.profile
                    let identityMatch = allOrigins.first { origin in
                        guard let profile, !profile.isEmpty, let identity, !identity.isEmpty,
                              let external = origin.external else { return false }
                        return external.profile == profile && external.businessIdentity == identity
                    }
                    if let identityMatch,
                       let item = existing.first(where: { $0.id == identityMatch.workItemID }) {
                        var origin = candidate.origin
                        origin.workItemID = item.id
                        try insert(origin)
                        allOrigins.append(origin)
                        try applyCompletedExternalStatus(candidate.origin.external, workItemID: item.id)
                        merged.append(try get(id: item.id) ?? item)
                        continue
                    }

                    var item = candidate.item
                    if candidate.origin.external.map({ Self.isCompletedExternalStatus($0.sourceStatus) }) == true,
                       item.inboxState == .pending {
                        item.inboxState = .ignored
                        item.importedAt = nil
                    }
                    try insert(item)
                    existing.append(item)
                    var origin = candidate.origin
                    origin.workItemID = item.id
                    try insert(origin)
                    allOrigins.append(origin)
                    merged.append(item)
                    continue
                }

                if let origin = allOrigins.first(where: { $0.sourceKey == candidate.origin.sourceKey }),
                   let item = existing.first(where: { $0.id == origin.workItemID }) {
                    merged.append(item)
                    continue
                }

                let match = existing.filter { item in
                    guard item.sourceMeetingID != nil,
                          item.sourceMeetingID == candidate.item.sourceMeetingID,
                          item.plannedEndDate == candidate.item.plannedEndDate
                    else { return false }
                    let titleMatches = comparable(item.title) == comparable(candidate.item.title)
                        || allOrigins.filter({ $0.workItemID == item.id }).contains {
                            comparable($0.rawTitle) == comparable(candidate.origin.rawTitle)
                        }
                    guard titleMatches else { return false }
                    let existingOwners = Set(item.ownerPersonIDs)
                    let candidateOwners = Set(candidate.item.ownerPersonIDs)
                    return existingOwners == candidateOwners
                }

                let item: WorkItem
                if let matched = match.count == 1 ? match.first : nil {
                    item = matched
                } else {
                    item = candidate.item
                    try insert(item)
                    existing.append(item)
                }
                let insertedOrigin = WorkItemOrigin(
                        id: candidate.origin.id,
                        workItemID: item.id,
                        source: candidate.origin.source,
                        sourceKey: candidate.origin.sourceKey,
                        meetingID: candidate.origin.meetingID,
                        meetingTitle: candidate.origin.meetingTitle,
                        jobID: candidate.origin.jobID,
                        todoID: candidate.origin.todoID,
                        rawTitle: candidate.origin.rawTitle,
                        rawOwnerNames: candidate.origin.rawOwnerNames,
                        rawDeadline: candidate.origin.rawDeadline,
                        evidence: candidate.origin.evidence,
                        createdAt: candidate.origin.createdAt,
                        external: candidate.origin.external
                    )
                try insert(insertedOrigin)
                allOrigins.append(insertedOrigin)
                merged.append(item)
            }
            return merged
        }
    }

    /// Synchronizes authoritative fields from meeting minutes while preserving execution metadata.
    @discardableResult
    public func synchronizeMinutesWorkItem(
        _ candidate: WorkItemImportCandidate,
        previousSourceKey: String,
        statusChanged: Bool,
        beforeCommit: () throws -> Void = {}
    ) throws -> WorkItem {
        try database.transaction {
            let stableKey = candidate.origin.sourceKey
            if try isTombstoned(stableKey)
                || (!previousSourceKey.isEmpty && previousSourceKey != stableKey && isTombstoned(previousSourceKey)) {
                // Legacy actions gain a stable key on edit. Carry deletion forward
                // so restoring minutes cannot recreate the task under that key.
                try database.execute(
                    "INSERT OR IGNORE INTO work_item_source_tombstones(source_key, deleted_at) VALUES (?, ?)",
                    bindings: [.text(stableKey), .real(Date().timeIntervalSince1970)]
                )
                try beforeCommit()
                return candidate.item
            }
            let stableID = try uniqueOriginWorkItemID(sourceKey: stableKey)
            let previousID = (!previousSourceKey.isEmpty && previousSourceKey != stableKey)
                ? try uniqueOriginWorkItemID(sourceKey: previousSourceKey) : nil
            if let stableID, let previousID, stableID != previousID {
                throw WorkItemRepositoryError.ambiguousOrigin(sourceKey: "\(stableKey), \(previousSourceKey)")
            }
            let matchedID = stableID ?? previousID

            guard var item = try matchedID.flatMap({ try get(id: $0) }) else {
                let item = candidate.item
                if !isPending(item.status),
                   (item.ownerPersonIDs.count != 1 || item.plannedEndDate == nil) {
                    throw WorkItemRepositoryError.missingConfirmationFields
                }
                try validate(item)
                try insert(item)
                var origin = candidate.origin
                origin.workItemID = item.id
                try insert(origin)
                try beforeCommit()
                return item
            }

            item.title = candidate.item.title
            item.detail = candidate.item.detail
            item.deliverable = candidate.item.deliverable
            item.acceptanceCriteria = candidate.item.acceptanceCriteria
            item.ownerPersonIDs = candidate.item.ownerPersonIDs
            item.ownerNameHints = candidate.item.ownerNameHints
            item.sourceDeadlineText = candidate.item.sourceDeadlineText
            item.plannedStartDate = item.plannedStartDate ?? candidate.item.plannedStartDate
            item.plannedEndDate = candidate.item.plannedEndDate
            if statusChanged {
                item.status = candidate.item.status
                item.completedAt = candidate.item.completedAt
            }
            item.updatedAt = candidate.item.updatedAt
            if !isPending(item.status),
               (item.ownerPersonIDs.count != 1 || item.plannedEndDate == nil) {
                throw WorkItemRepositoryError.missingConfirmationFields
            }
            try validate(item)
            try update(item)

            if try uniqueOriginWorkItemID(sourceKey: stableKey) == nil {
                var origin = candidate.origin
                origin.workItemID = item.id
                try insert(origin)
            }
            try beforeCommit()
            return item
        }
    }

    private func uniqueOriginWorkItemID(sourceKey: String) throws -> WorkItem.ID? {
        let ids = try database.query(
            "SELECT DISTINCT work_item_id FROM work_item_origins WHERE source_key = ?",
            bindings: [.text(sourceKey)]
        ).compactMap { $0["work_item_id"]?.stringValue }
        guard ids.count <= 1 else { throw WorkItemRepositoryError.ambiguousOrigin(sourceKey: sourceKey) }
        return ids.first
    }

    private func isPending(_ status: WorkItemStatus) -> Bool {
        status == .pendingConfirmation
    }

    private func insert(_ item: WorkItem) throws {
        try database.execute(
            """
            INSERT INTO work_items (
                id, title, detail, deliverable, acceptance_criteria,
                owner_person_ids, owner_name_hints, source_deadline_text,
                planned_start_date, planned_end_date, status, priority, tags_json,
                completion_note, completed_at, source_meeting_id, source_meeting_title,
                source, created_at, updated_at, inbox_state, imported_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            bindings: bindings(for: item, includeID: true)
        )
    }

    private func insert(_ origin: WorkItemOrigin) throws {
        let evidence = try encoder.encode(origin.evidence)
        let ownerNames = try encoder.encode(origin.rawOwnerNames)
        let external = try origin.external.map(encoder.encode)
        try database.execute(
            """
            INSERT OR IGNORE INTO work_item_origins (
                id, work_item_id, source, source_key, meeting_id, meeting_title,
                job_id, todo_id, raw_title, raw_owner_names, raw_deadline,
                evidence_json, created_at, external_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            bindings: [
                .text(origin.id),
                .text(origin.workItemID),
                .text(origin.source.rawValue),
                .text(origin.sourceKey),
                origin.meetingID.map(SQLiteValue.text) ?? .null,
                origin.meetingTitle.map(SQLiteValue.text) ?? .null,
                origin.jobID.map(SQLiteValue.text) ?? .null,
                origin.todoID.map(SQLiteValue.text) ?? .null,
                .text(origin.rawTitle),
                .text(String(decoding: ownerNames, as: UTF8.self)),
                origin.rawDeadline.map(SQLiteValue.text) ?? .null,
                .text(String(decoding: evidence, as: UTF8.self)),
                .real(origin.createdAt.timeIntervalSince1970),
                external.map { .text(String(decoding: $0, as: UTF8.self)) } ?? .null
            ]
        )
    }

    private func findOrigin(sourceKey: String) throws -> WorkItemOrigin? {
        try database.query(
            "SELECT * FROM work_item_origins WHERE source_key = ?",
            bindings: [.text(sourceKey)]
        ).first.map(decodeOrigin)
    }

    public func loadAllWorkItemOrigins() throws -> [WorkItemOrigin] {
        try database.query("SELECT * FROM work_item_origins").map(decodeOrigin)
    }

    private func isExternal(_ candidate: WorkItemImportCandidate) -> Bool {
        candidate.origin.external != nil
    }

    private func refreshExternalOrigin(_ incoming: WorkItemOrigin, existing: WorkItemOrigin) throws {
        let externalData = try incoming.external.map(encoder.encode)
        let owners = try encoder.encode(incoming.rawOwnerNames)
        let evidence = try encoder.encode(incoming.evidence)
        try database.execute(
            """
            UPDATE work_item_origins SET source = ?, meeting_id = ?, meeting_title = ?, job_id = ?,
                todo_id = ?, raw_title = ?, raw_owner_names = ?, raw_deadline = ?, evidence_json = ?,
                external_json = ?
            WHERE id = ?
            """,
            bindings: [
                .text(incoming.source.rawValue),
                incoming.meetingID.map(SQLiteValue.text) ?? .null,
                incoming.meetingTitle.map(SQLiteValue.text) ?? .null,
                incoming.jobID.map(SQLiteValue.text) ?? .null,
                incoming.todoID.map(SQLiteValue.text) ?? .null,
                .text(incoming.rawTitle),
                .text(String(decoding: owners, as: UTF8.self)),
                incoming.rawDeadline.map(SQLiteValue.text) ?? .null,
                .text(String(decoding: evidence, as: UTF8.self)),
                externalData.map { .text(String(decoding: $0, as: UTF8.self)) } ?? .null,
                .text(existing.id)
            ]
        )
    }

    private func replacingOriginFields(_ existing: WorkItemOrigin, with incoming: WorkItemOrigin) -> WorkItemOrigin {
        var result = existing
        result.source = incoming.source
        result.meetingID = incoming.meetingID
        result.meetingTitle = incoming.meetingTitle
        result.jobID = incoming.jobID
        result.todoID = incoming.todoID
        result.rawTitle = incoming.rawTitle
        result.rawOwnerNames = incoming.rawOwnerNames
        result.rawDeadline = incoming.rawDeadline
        result.evidence = incoming.evidence
        result.external = incoming.external
        return result
    }

    private func applyCompletedExternalStatus(_ external: WorkItemExternalOrigin?, workItemID: WorkItem.ID) throws {
        guard external.map({ Self.isCompletedExternalStatus($0.sourceStatus) }) == true,
              var item = try get(id: workItemID), item.inboxState == .pending else { return }
        item.inboxState = .ignored
        item.importedAt = nil
        try update(item)
    }

    private static func isCompletedExternalStatus(_ status: String) -> Bool {
        ["completed", "complete", "done", "finished", "success", "approved", "已完成"]
            .contains(status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private func tombstoneOrigins(workItemIDs: [WorkItem.ID]) throws {
        let placeholders = Array(repeating: "?", count: workItemIDs.count).joined(separator: ", ")
        let rows = try database.query(
            "SELECT source_key FROM work_item_origins WHERE work_item_id IN (\(placeholders))",
            bindings: workItemIDs.map(SQLiteValue.text)
        )
        let now = SQLiteValue.real(Date().timeIntervalSince1970)
        for key in rows.compactMap({ $0["source_key"]?.stringValue }) {
            try database.execute(
                "INSERT OR IGNORE INTO work_item_source_tombstones(source_key, deleted_at) VALUES (?, ?)",
                bindings: [.text(key), now]
            )
        }
    }

    private func isTombstoned(_ sourceKey: String) throws -> Bool {
        try !database.query(
            "SELECT source_key FROM work_item_source_tombstones WHERE source_key = ? LIMIT 1",
            bindings: [.text(sourceKey)]
        ).isEmpty
    }

    private func validate(_ item: WorkItem) throws {
        guard !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkItemRepositoryError.invalidTitle
        }
        if let start = item.plannedStartDate, let end = item.plannedEndDate,
           WorkItemDate.normalized(end) < WorkItemDate.normalized(start) {
            throw WorkItemRepositoryError.invalidDateRange
        }
    }

    private func bindings(
        for item: WorkItem,
        includeID: Bool = false,
        includeCreatedAt: Bool = true
    ) -> [SQLiteValue] {
        let owners = (try? encoder.encode(item.ownerPersonIDs)) ?? Data("[]".utf8)
        let hints = (try? encoder.encode(item.ownerNameHints)) ?? Data("[]".utf8)
        let tags = (try? encoder.encode(item.tags)) ?? Data("[]".utf8)
        var values: [SQLiteValue] = []
        if includeID { values.append(.text(item.id)) }
        values.append(contentsOf: [
            .text(item.title),
            .text(item.detail),
            .text(item.deliverable),
            .text(item.acceptanceCriteria),
            .text(String(decoding: owners, as: UTF8.self)),
            .text(String(decoding: hints, as: UTF8.self)),
            item.sourceDeadlineText.map(SQLiteValue.text) ?? .null,
            item.plannedStartDate.map { .text(WorkItemDate.key($0)) } ?? .null,
            item.plannedEndDate.map { .text(WorkItemDate.key($0)) } ?? .null,
            .text(item.status.rawValue),
            .text(item.priority.rawValue),
            .text(String(decoding: tags, as: UTF8.self)),
            .text(item.completionNote),
            item.completedAt.map { .real($0.timeIntervalSince1970) } ?? .null,
            item.sourceMeetingID.map(SQLiteValue.text) ?? .null,
            item.sourceMeetingTitle.map(SQLiteValue.text) ?? .null,
            .text(item.source.rawValue)
        ])
        if includeCreatedAt {
            values.append(.real(item.createdAt.timeIntervalSince1970))
        }
        values.append(.real(item.updatedAt.timeIntervalSince1970))
        values.append(.text(item.inboxState.rawValue))
        values.append(item.importedAt.map { .real($0.timeIntervalSince1970) } ?? .null)
        return values
    }

    private func decode(_ row: [String: SQLiteValue]) throws -> WorkItem {
        guard let statusValue = row["status"]?.stringValue,
              let status = WorkItemStatus(rawValue: statusValue),
              let priorityValue = row["priority"]?.stringValue,
              let priority = WorkItemPriority(rawValue: priorityValue),
              let sourceValue = row["source"]?.stringValue,
              let source = WorkItemSource(rawValue: sourceValue),
              let createdAt = row["created_at"]?.doubleValue,
              let updatedAt = row["updated_at"]?.doubleValue else {
            throw WorkItemRepositoryError.invalidRecord
        }
        return WorkItem(
            id: row["id"]?.stringValue ?? "",
            title: row["title"]?.stringValue ?? "",
            detail: row["detail"]?.stringValue ?? "",
            deliverable: row["deliverable"]?.stringValue ?? "",
            acceptanceCriteria: row["acceptance_criteria"]?.stringValue ?? "",
            ownerPersonIDs: decodeArray(row["owner_person_ids"]?.stringValue),
            ownerNameHints: decodeArray(row["owner_name_hints"]?.stringValue),
            sourceDeadlineText: row["source_deadline_text"]?.stringValue,
            plannedStartDate: row["planned_start_date"]?.stringValue.flatMap { WorkItemDate.date(from: $0) },
            plannedEndDate: row["planned_end_date"]?.stringValue.flatMap { WorkItemDate.date(from: $0) },
            status: status,
            priority: priority,
            tags: decodeArray(row["tags_json"]?.stringValue),
            completionNote: row["completion_note"]?.stringValue ?? "",
            completedAt: row["completed_at"]?.doubleValue.map(Date.init(timeIntervalSince1970:)),
            sourceMeetingID: row["source_meeting_id"]?.stringValue,
            sourceMeetingTitle: row["source_meeting_title"]?.stringValue,
            source: source,
            createdAt: Date(timeIntervalSince1970: createdAt),
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            inboxState: row["inbox_state"]?.stringValue.flatMap(WorkItemInboxState.init(rawValue:))
                ?? (status == .pendingConfirmation ? .pending : .imported),
            importedAt: row["imported_at"]?.doubleValue.map(Date.init(timeIntervalSince1970:))
        )
    }

    private func decodeOrigin(_ row: [String: SQLiteValue]) throws -> WorkItemOrigin {
        guard let sourceValue = row["source"]?.stringValue,
              let source = WorkItemSource(rawValue: sourceValue),
              let createdAt = row["created_at"]?.doubleValue else {
            throw WorkItemRepositoryError.invalidRecord
        }
        let evidenceJSON = row["evidence_json"]?.stringValue ?? "[]"
        let evidence = try decoder.decode([MeetingTodoEvidence].self, from: Data(evidenceJSON.utf8))
        let external = row["external_json"]?.stringValue.flatMap { value in
            try? decoder.decode(WorkItemExternalOrigin.self, from: Data(value.utf8))
        }
        return WorkItemOrigin(
            id: row["id"]?.stringValue ?? "",
            workItemID: row["work_item_id"]?.stringValue ?? "",
            source: source,
            sourceKey: row["source_key"]?.stringValue ?? "",
            meetingID: row["meeting_id"]?.stringValue,
            meetingTitle: row["meeting_title"]?.stringValue,
            jobID: row["job_id"]?.stringValue,
            todoID: row["todo_id"]?.stringValue,
            rawTitle: row["raw_title"]?.stringValue ?? "",
            rawOwnerNames: decodeArray(row["raw_owner_names"]?.stringValue),
            rawDeadline: row["raw_deadline"]?.stringValue,
            evidence: evidence,
            createdAt: Date(timeIntervalSince1970: createdAt),
            external: external
        )
    }

    private func decodeArray<T: Decodable>(_ value: String?) -> [T] {
        guard let value, let data = value.data(using: .utf8),
              let decoded = try? decoder.decode([T].self, from: data) else { return [] }
        return decoded
    }

    private func comparable(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            .lowercased()
    }
}
