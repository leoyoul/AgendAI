import Foundation

public enum AudioImportJobRepositoryError: Error, Equatable, LocalizedError, Sendable {
    case invalidPartsJSON(meetingID: String)
    case unknownStage(meetingID: String, value: String)
    case missingTimestamp(meetingID: String, column: String)

    public var errorDescription: String? {
        switch self {
        case .invalidPartsJSON(let id): "会议 \(id) 的导入分段数据损坏"
        case .unknownStage(let id, let value): "会议 \(id) 的导入阶段无法识别：\(value)"
        case .missingTimestamp(let id, let column): "会议 \(id) 的导入记录缺少时间字段：\(column)"
        }
    }
}

public struct AudioImportJobLoadResult: Sendable {
    public var jobs: [AudioImportJob]
    public var errorsByMeeting: [String: String]
    public init(jobs: [AudioImportJob], errorsByMeeting: [String: String]) {
        self.jobs = jobs; self.errorsByMeeting = errorsByMeeting
    }
}

public struct AudioImportJobRepository: Sendable {
    private let database: Database
    public init(database: Database) { self.database = database }

    public func save(_ job: AudioImportJob) throws {
        let data = try JSONEncoder().encode(job.parts)
        guard let json = String(data: data, encoding: .utf8) else { throw DatabaseError.executeFailed("无法编码导入分段") }
        try database.execute("""
            INSERT INTO meeting_audio_imports(meeting_id, parts_json, stage, warning_message, error_message, failed_stage, next_chunk_index, chunk_duration_ms, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(meeting_id) DO UPDATE SET parts_json=excluded.parts_json, stage=excluded.stage,
              warning_message=excluded.warning_message, error_message=excluded.error_message,
              failed_stage=excluded.failed_stage, next_chunk_index=excluded.next_chunk_index,
              chunk_duration_ms=excluded.chunk_duration_ms, updated_at=excluded.updated_at
            """, bindings: [.text(job.meetingID), .text(json), .text(job.stage.rawValue),
                job.warningMessage.map(SQLiteValue.text) ?? .null, job.errorMessage.map(SQLiteValue.text) ?? .null,
                job.failedStage.map { .text($0.rawValue) } ?? .null, .integer(Int64(job.nextChunkIndex)), .integer(Int64(job.chunkDurationMs)),
                .real(job.createdAt.timeIntervalSince1970), .real(job.updatedAt.timeIntervalSince1970)])
    }

    public func job(meetingID: String) throws -> AudioImportJob? {
        guard let row = try database.query("SELECT * FROM meeting_audio_imports WHERE meeting_id = ?", bindings: [.text(meetingID)]).first else { return nil }
        guard let json = row["parts_json"]?.stringValue, let data = json.data(using: .utf8),
              let parts = try? JSONDecoder().decode([AudioImportPart].self, from: data) else {
            throw AudioImportJobRepositoryError.invalidPartsJSON(meetingID: meetingID)
        }
        guard let rawStage = row["stage"]?.stringValue, let stage = AudioImportStage(rawValue: rawStage) else {
            throw AudioImportJobRepositoryError.unknownStage(meetingID: meetingID, value: row["stage"]?.stringValue ?? "NULL")
        }
        let failedStage: AudioImportStage?
        if let raw = row["failed_stage"]?.stringValue {
            guard let decoded = AudioImportStage(rawValue: raw) else {
                throw AudioImportJobRepositoryError.unknownStage(meetingID: meetingID, value: raw)
            }
            failedStage = decoded
        } else { failedStage = nil }
        guard let created = Self.timestamp(row["created_at"]) else {
            throw AudioImportJobRepositoryError.missingTimestamp(meetingID: meetingID, column: "created_at")
        }
        guard let updated = Self.timestamp(row["updated_at"]) else {
            throw AudioImportJobRepositoryError.missingTimestamp(meetingID: meetingID, column: "updated_at")
        }
        return AudioImportJob(meetingID: meetingID, parts: parts, stage: stage,
            failedStage: failedStage, nextChunkIndex: row["next_chunk_index"]?.intValue ?? 0,
            chunkDurationMs: row["chunk_duration_ms"]?.intValue ?? 10_000,
            warningMessage: row["warning_message"]?.stringValue, errorMessage: row["error_message"]?.stringValue,
            createdAt: Date(timeIntervalSince1970: created), updatedAt: Date(timeIntervalSince1970: updated))
    }

    public func update(_ job: AudioImportJob) throws { try save(job) }
    public func loadAll() throws -> AudioImportJobLoadResult {
        let rows = try database.query("SELECT meeting_id FROM meeting_audio_imports ORDER BY created_at")
        var jobs: [AudioImportJob] = []
        var errors: [String: String] = [:]
        for row in rows {
            guard let id = row["meeting_id"]?.stringValue else { continue }
            do {
                if let job = try job(meetingID: id) { jobs.append(job) }
            } catch {
                errors[id] = error.localizedDescription
            }
        }
        return AudioImportJobLoadResult(jobs: jobs, errorsByMeeting: errors)
    }
    public func delete(meetingID: String) throws {
        try database.execute("DELETE FROM meeting_audio_imports WHERE meeting_id = ?", bindings: [.text(meetingID)])
    }
    public func clearSourceBookmarks(meetingID: String) throws {
        guard var job = try job(meetingID: meetingID) else { return }
        for index in job.parts.indices { job.parts[index].sourceBookmark = nil }
        job.updatedAt = Date()
        try save(job)
    }

    private static func timestamp(_ value: SQLiteValue?) -> Double? {
        switch value {
        case .real(let number): number.isFinite ? number : nil
        case .integer(let number): Double(number)
        default: nil
        }
    }
}
