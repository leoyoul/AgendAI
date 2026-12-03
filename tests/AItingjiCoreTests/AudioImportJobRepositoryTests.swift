import AItingjiCore
import Foundation
import Testing

private func audioImportDatabase(_ name: String) throws -> Database {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-\(name)-\(UUID().uuidString).sqlite").path
    let db = try Database(path: path)
    try db.migrate()
    try MeetingRepository(database: db).create(Meeting(id: "meeting", title: "导入测试", createdAt: Date(timeIntervalSince1970: 1)))
    return db
}

@Test
func audioImportJobRepositoryRoundTripsAndMutatesJob() throws {
    let db = try audioImportDatabase("roundtrip")
    let repo = AudioImportJobRepository(database: db)
    let job = AudioImportJob(meetingID: "meeting", parts: [AudioImportPart(sequence: 0, displayName: "a.wav", durationMs: 2300, sourceBookmark: Data([1, 2]))], createdAt: Date(timeIntervalSince1970: 10), updatedAt: Date(timeIntervalSince1970: 11))
    try repo.save(job)
    #expect(try repo.job(meetingID: "meeting") == job)
    var updated = job; updated.stage = .transcribing; updated.warningMessage = "提示"; updated.updatedAt = Date(timeIntervalSince1970: 20)
    try repo.update(updated)
    #expect(try repo.job(meetingID: "meeting")?.stage == .transcribing)
    try repo.clearSourceBookmarks(meetingID: "meeting")
    #expect(try repo.job(meetingID: "meeting")?.parts.first?.sourceBookmark == nil)
    try repo.delete(meetingID: "meeting")
    #expect(try repo.job(meetingID: "meeting") == nil)
}

@Test
func audioImportJobTableIsCreatedWhenMigratingExistingDatabase() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-old-\(UUID().uuidString).sqlite").path
    let db = try Database(path: path)
    try db.execute("CREATE TABLE legacy_marker (value TEXT)")
    try db.execute("INSERT INTO legacy_marker VALUES ('preserve')")
    try db.migrate()
    #expect(try db.query("SELECT value FROM legacy_marker").first?["value"]?.stringValue == "preserve")
    #expect(try db.query("SELECT name FROM sqlite_master WHERE type='table' AND name='meeting_audio_imports'").count == 1)
}

@Test
func deletingMeetingCascadesToAudioImportJob() throws {
    let db = try audioImportDatabase("cascade")
    let repo = AudioImportJobRepository(database: db)
    try repo.save(AudioImportJob(meetingID: "meeting", parts: []))
    try MeetingRepository(database: db).delete(id: "meeting")
    #expect(try repo.job(meetingID: "meeting") == nil)
}

@Test
func audioImportJobRepositoryThrowsForCorruptPartsAndUnknownStage() throws {
    let db = try audioImportDatabase("invalid-data")
    let repo = AudioImportJobRepository(database: db)
    try repo.save(AudioImportJob(meetingID: "meeting", parts: []))
    try db.execute("UPDATE meeting_audio_imports SET parts_json = '{broken' WHERE meeting_id = 'meeting'")
    #expect(throws: AudioImportJobRepositoryError.invalidPartsJSON(meetingID: "meeting")) {
        try repo.job(meetingID: "meeting")
    }
    try db.execute("UPDATE meeting_audio_imports SET parts_json = '[]', stage = 'future_stage' WHERE meeting_id = 'meeting'")
    #expect(throws: AudioImportJobRepositoryError.unknownStage(meetingID: "meeting", value: "future_stage")) {
        try repo.job(meetingID: "meeting")
    }
}

@Test
func audioImportJobRepositoryThrowsForMissingTimestamps() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-missing-date-\(UUID().uuidString).sqlite").path
    let db = try Database(path: path)
    try db.execute("CREATE TABLE meeting_audio_imports (meeting_id TEXT, parts_json TEXT, stage TEXT, warning_message TEXT, error_message TEXT, created_at REAL, updated_at REAL)")
    try db.execute("INSERT INTO meeting_audio_imports VALUES ('meeting', '[]', 'preparing', NULL, NULL, NULL, 11)")
    let repo = AudioImportJobRepository(database: db)
    #expect(throws: AudioImportJobRepositoryError.missingTimestamp(meetingID: "meeting", column: "created_at")) {
        try repo.job(meetingID: "meeting")
    }
    try db.execute("UPDATE meeting_audio_imports SET created_at = 10, updated_at = NULL WHERE meeting_id = 'meeting'")
    #expect(throws: AudioImportJobRepositoryError.missingTimestamp(meetingID: "meeting", column: "updated_at")) {
        try repo.job(meetingID: "meeting")
    }
}

@Test
func audioImportJobMigrationAddsCheckpointDefaultsAndLoadAllIsolatesCorruption() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-legacy-columns-\(UUID().uuidString).sqlite").path
    let db = try Database(path: path)
    try db.execute("CREATE TABLE meeting_audio_imports (meeting_id TEXT PRIMARY KEY, parts_json TEXT NOT NULL, stage TEXT NOT NULL, warning_message TEXT, error_message TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL)")
    try db.execute("INSERT INTO meeting_audio_imports VALUES ('legacy', '[]', 'preparing', NULL, NULL, 10, 11)")
    try db.migrate()
    let repo = AudioImportJobRepository(database: db)
    let legacy = try #require(try repo.job(meetingID: "legacy"))
    #expect(legacy.failedStage == nil)
    #expect(legacy.nextChunkIndex == 0)
    #expect(legacy.chunkDurationMs == 10_000)
    try db.execute("INSERT INTO meeting_audio_imports (meeting_id, parts_json, stage, created_at, updated_at) VALUES ('bad', '{', 'preparing', 10, 11)")
    let loaded = try repo.loadAll()
    #expect(loaded.jobs.map(\.meetingID) == ["legacy"])
    #expect(loaded.errorsByMeeting["bad"]?.contains("数据损坏") == true)
}
