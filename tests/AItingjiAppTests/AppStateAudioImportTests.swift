import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

private struct AudioImportTestKeys: ModelSourceAPIKeyStore {
    func apiKey(for reference: String) throws -> String? { nil }
    func setAPIKey(_ apiKey: String, for reference: String) throws {}
    func removeAPIKey(for reference: String) throws {}
}

private struct CopyAudioMerger: AudioImportMerger {
    let fixtureURL: URL
    func merge(_ urls: [URL], to canonicalURL: URL,
               progress: (@Sendable (AudioImportMergeProgress) -> Void)?) throws -> AudioImportMergeResult {
        try FileManager.default.createDirectory(at: canonicalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixtureURL, to: canonicalURL)
        let duration = try WAVAudioSegmentReader.durationMs(from: canonicalURL)
        progress?(AudioImportMergeProgress(currentPartIndex: urls.count - 1, completedDurationMs: duration, totalDurationMs: duration))
        return AudioImportMergeResult(canonicalURL: canonicalURL, clipDurationsMs: urls.map { _ in duration / max(1, urls.count) }, totalDurationMs: duration)
    }
}

private struct MockASRFailure: Error {}
private struct MockASRCancellation: Error {}

private struct DelayedAudioMerger: AudioImportMerger {
    let fixtureURL: URL
    func merge(_ urls: [URL], to canonicalURL: URL,
               progress: (@Sendable (AudioImportMergeProgress) -> Void)?) throws -> AudioImportMergeResult {
        progress?(AudioImportMergeProgress(currentPartIndex: 0, completedDurationMs: 1, totalDurationMs: 1))
        Thread.sleep(forTimeInterval: 0.3)
        if Task.isCancelled { throw CancellationError() }
        try FileManager.default.copyItem(at: fixtureURL, to: canonicalURL)
        return AudioImportMergeResult(canonicalURL: canonicalURL, clipDurationsMs: [1], totalDurationMs: 1)
    }
}

private struct ClosingStoreAudioMerger: AudioImportMerger {
    let fixtureURL: URL
    let store: AppPersistenceStore
    func merge(_ urls: [URL], to canonicalURL: URL,
               progress: (@Sendable (AudioImportMergeProgress) -> Void)?) throws -> AudioImportMergeResult {
        try FileManager.default.createDirectory(at: canonicalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixtureURL, to: canonicalURL)
        store.close()
        let duration = try WAVAudioSegmentReader.durationMs(from: canonicalURL)
        return AudioImportMergeResult(canonicalURL: canonicalURL, clipDurationsMs: [duration], totalDurationMs: duration)
    }
}

private final class SavedProgressCallback: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (@Sendable (AudioImportMergeProgress) -> Void)?
    func save(_ callback: @escaping @Sendable (AudioImportMergeProgress) -> Void) { lock.lock(); stored = callback; lock.unlock() }
    func emit(_ progress: AudioImportMergeProgress) { lock.lock(); let callback = stored; lock.unlock(); callback?(progress) }
}

private actor ASRAttemptCounter {
    private var attempts = 0
    func shouldFail() -> Bool { attempts += 1; return attempts == 1 }
}

private struct SavingCallbackMerger: AudioImportMerger {
    let fixtureURL: URL
    let savedCallback: SavedProgressCallback
    func merge(_ urls: [URL], to canonicalURL: URL,
               progress: (@Sendable (AudioImportMergeProgress) -> Void)?) throws -> AudioImportMergeResult {
        try FileManager.default.createDirectory(at: canonicalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixtureURL, to: canonicalURL)
        if let progress { savedCallback.save(progress); progress(AudioImportMergeProgress(currentPartIndex: 0, completedDurationMs: 2_000, totalDurationMs: 2_000)) }
        return AudioImportMergeResult(canonicalURL: canonicalURL, clipDurationsMs: [2_000], totalDurationMs: 2_000)
    }
}
private actor CallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@MainActor
@Suite("AppState audio import")
struct AppStateAudioImportTests {
    @Test("missing models block import without creating a job or changing the draft")
    func missingModelsHaveNoSideEffects() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory)
        let meeting = Meeting(id: "audio-import-missing", title: "草稿", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        let app = AppState(storeFactory: { store }, pendingTranscriptionRootURL: fixture.directory.appendingPathComponent("pending"), resumePendingTranscriptions: false)
        #expect(!app.canImportAudio(meetingID: meeting.id))
        #expect(!app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL], meetingStartDate: nil))
        #expect(try store.loadAudioImportJobs().jobs.isEmpty)
        #expect(app.meetings.first(where: { $0.id == meeting.id })?.status == .draft)
    }

    @Test("import commits transcript, skips unavailable speakers, and completes minutes")
    func importRunsAllStages() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory)
        try store.upsertModelSource(ModelSource(id: "asr", type: .asr, name: "mock ASR", baseURL: "mock://asr", selectedModel: "mock", isDefault: true, enabled: true))
        try store.upsertModelSource(ModelSource(id: "agent", type: .agent, name: "mock Agent", baseURL: "mock://meeting-minutes", selectedModel: "mock", isDefault: true, enabled: true))
        let meeting = Meeting(id: "audio-import-success", title: "新会议", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        var deps = RecordingDependencies()
        deps.audioRootURL = fixture.directory.appendingPathComponent("audio")
        deps.audioImportMerger = CopyAudioMerger(fixtureURL: fixture.audioURL)
        deps.makeAudioBookmark = { Data($0.path.utf8) }
        deps.resolveAudioBookmark = { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }
        deps.transcribe = { chunk, _ in ASRSegment(startMs: chunk.startMs, endMs: chunk.endMs, text: "完成交付计划") }
        let app = AppState(storeFactory: { store }, pendingTranscriptionRootURL: fixture.directory.appendingPathComponent("pending"), resumePendingTranscriptions: false,
            meetingMinutesGenerator: MeetingMinutesGenerator(storageDirectory: fixture.directory.appendingPathComponent("minutes")),
            recordingDependencies: deps)
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL], meetingStartDate: Date(timeIntervalSince1970: 100)))
        await app.waitForAudioImport(meetingID: meeting.id)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .completed)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.warningMessage != nil)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.parts.first?.sourceBookmark == nil)
        #expect(app.meetings.first(where: { $0.id == meeting.id })?.status == .done)
        #expect(app.meetings.first(where: { $0.id == meeting.id })?.audioFilePath != nil)
        #expect(app.segmentsByMeeting[meeting.id]?.contains(where: { $0.finalText == "完成交付计划" }) == true)
        #expect(app.meetingMinutesArtifacts[meeting.id]?.document.meetingID == meeting.id)
        #expect(app.meetings.first(where: { $0.id == meeting.id })?.title == app.meetingMinutesArtifacts[meeting.id]?.document.meetingName)
        #expect(app.meetings.first(where: { $0.id == meeting.id })?.title != "新会议")
        #expect(app.workItems.contains(where: { $0.sourceMeetingID == meeting.id }))
    }

    @Test("partial ASR failure advances checkpoints and preserves a warning")
    func partialASRFailureContinues() async throws {
        let fixture = try makeFixture(durationMs: 30_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory)
        try addModels(to: store)
        let meeting = Meeting(id: "audio-import-partial", title: "分段", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        var deps = dependencies(fixture)
        deps.transcribe = { chunk, _ in
            if chunk.startMs == 10_000 { throw MockASRFailure() }
            return ASRSegment(startMs: chunk.startMs, endMs: chunk.endMs, text: "窗口\(chunk.startMs)")
        }
        let app = makeApp(store: store, fixture: fixture, dependencies: deps)
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL]))
        await app.waitForAudioImport(meetingID: meeting.id)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .completed)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.nextChunkIndex == 3)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.warningMessage?.contains("第 2 段") == true)
        #expect(app.segmentsByMeeting[meeting.id]?.count == 2)
    }

    @Test("ASR absolute timestamps remain aligned across three imported windows")
    func absoluteASRTimestampsRemainAligned() async throws {
        let fixture = try makeFixture(durationMs: 30_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory)
        try addModels(to: store)
        let meeting = Meeting(id: "audio-import-absolute-time", title: "三窗时间轴", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        var deps = dependencies(fixture)
        deps.transcribe = { chunk, _ in
            try await MockASRClient(text: "窗口 \(chunk.sequence)").transcribe(chunk: chunk)
        }
        let app = makeApp(store: store, fixture: fixture, dependencies: deps)
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL]))
        await app.waitForAudioImport(meetingID: meeting.id)

        let segments = try #require(app.segmentsByMeeting[meeting.id]?.sorted { $0.startMs < $1.startMs })
        #expect(segments.map { ($0.startMs, $0.endMs) }.map { "\($0.0)-\($0.1)" } == ["0-10000", "10000-20000", "20000-30000"])
    }

    @Test("retrying failed transcription clears already committed import segments")
    func retryingTranscriptionDoesNotDuplicateSegments() async throws {
        let fixture = try makeFixture(durationMs: 30_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory)
        try addModels(to: store)
        let meetingID = "audio-import-retry-transcribing"
        let canonical = fixture.directory.appendingPathComponent("audio/Meetings/\(meetingID)/imported.wav")
        try FileManager.default.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.audioURL, to: canonical)
        let meeting = Meeting(id: meetingID, title: "转写重试", status: .failed, captureSource: .imported,
            createdAt: Date(timeIntervalSince1970: 10), startedAt: Date(timeIntervalSince1970: 100),
            endedAt: Date(timeIntervalSince1970: 130), audioFilePath: canonical.path)
        try store.upsertMeeting(meeting)
        for index in 0..<2 {
            let start = index * 10_000
            try store.upsertSegment(TranscriptSegment(id: "audio_import_\(meetingID)_\(index)", meetingID: meetingID,
                startMs: start, endMs: start + 10_000, speakerLabel: "未知发言人 1", rawText: "旧窗口\(index)",
                processedText: "旧窗口\(index)", finalText: "旧窗口\(index)"))
        }
        try store.saveAudioImportJob(AudioImportJob(meetingID: meetingID, parts: [], stage: .failed,
            failedStage: .transcribing, nextChunkIndex: 2, errorMessage: "模拟整阶段失败"))
        var deps = dependencies(fixture)
        deps.transcribe = { chunk, _ in
            try await MockASRClient(text: "新窗口 \(chunk.sequence)").transcribe(chunk: chunk)
        }
        let app = makeApp(store: store, fixture: fixture, dependencies: deps)
        #expect(app.segmentsByMeeting[meetingID]?.count == 2)
        #expect(app.retryAudioImport(meetingID: meetingID))
        await app.waitForAudioImport(meetingID: meetingID)

        let segments = app.segmentsByMeeting[meetingID, default: []]
        #expect(segments.count == 3)
        #expect(Set(segments.map(\.id)).count == 3)
        #expect(segments.allSatisfy { $0.finalText.hasPrefix("新窗口") })
    }

    @Test("all failed ASR windows fail the import without minutes")
    func allASRFailuresStopBeforeMinutes() async throws {
        let fixture = try makeFixture(durationMs: 2_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory)
        try addModels(to: store)
        let meeting = Meeting(id: "audio-import-all-failed", title: "失败", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        var deps = dependencies(fixture); deps.transcribe = { _, _ in throw MockASRFailure() }
        let minutesProbe = MinutesCallCounter()
        let app = makeApp(store: store, fixture: fixture, dependencies: deps, minutesCounter: minutesProbe)
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL]))
        await app.waitForAudioImport(meetingID: meeting.id)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .failed)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.failedStage == .transcribing)
        #expect(app.meetings.first(where: { $0.id == meeting.id })?.status == .failed)
        #expect(await minutesProbe.count == 0)
    }

    @Test("ordered source URLs are preserved in checkpoint metadata")
    func orderedSourcesArePreserved() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let second = fixture.directory.appendingPathComponent("second.wav")
        try FileManager.default.copyItem(at: fixture.audioURL, to: second)
        let store = try makeStore(fixture.directory); try addModels(to: store)
        let meeting = Meeting(id: "audio-import-order", title: "顺序", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        let otherMeeting = Meeting(id: "audio-import-other", title: "另一个会议", status: .draft, createdAt: Date(timeIntervalSince1970: 11))
        try store.upsertMeeting(meeting)
        try store.upsertMeeting(otherMeeting)
        let app = makeApp(store: store, fixture: fixture, dependencies: dependencies(fixture))
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [second, fixture.audioURL]))
        #expect(app.isMeetingAudioImporting(meeting.id))
        #expect(app.selectMeeting(meeting.id))
        app.retranscribeSelectedMeetingFromRecording()
        #expect(app.statusMessage == "音频导入进行中，不能重新转写。")
        #expect(app.selectMeeting(otherMeeting.id))
        await app.waitForAudioImport(meetingID: meeting.id)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.parts.map(\.displayName) == ["second.wav", "input.wav"])
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .completed)
    }

    @Test("restart resumes at third chunk and skips the committed silent window")
    func resumesFromThirdChunk() async throws {
        let fixture = try makeFixture(durationMs: 30_000, silence: 160_000..<320_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory); try addModels(to: store)
        let meeting = Meeting(id: "audio-import-resume", title: "恢复", status: .processing,
            captureSource: .imported, createdAt: Date(timeIntervalSince1970: 10),
            startedAt: Date(timeIntervalSince1970: 100), endedAt: Date(timeIntervalSince1970: 130),
            audioFilePath: fixture.audioURL.path)
        try store.upsertMeeting(meeting)
        try store.upsertSegment(TranscriptSegment(id: "audio_import_\(meeting.id)_0", meetingID: meeting.id,
            startMs: 0, endMs: 10_000, speakerLabel: "未知发言人 1", rawText: "第一窗", processedText: "第一窗", finalText: "第一窗"))
        try store.saveAudioImportJob(AudioImportJob(meetingID: meeting.id, parts: [], stage: .transcribing, nextChunkIndex: 2))
        let counter = CallCounter()
        var deps = dependencies(fixture)
        deps.transcribe = { chunk, _ in await counter.increment(); return ASRSegment(startMs: chunk.startMs, endMs: chunk.endMs, text: "第三窗") }
        let app = makeApp(store: store, fixture: fixture, dependencies: deps, resume: true)
        await app.waitForAudioImport(meetingID: meeting.id)
        #expect(await counter.count == 1)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .completed)
        #expect(app.segmentsByMeeting[meeting.id]?.map(\.finalText).contains("第三窗") == true)
    }

    @Test("speaker and minutes checkpoints resume without calling ASR again")
    func downstreamStagesResumeWithoutASR() async throws {
        let fixture = try makeFixture(durationMs: 2_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory); try addModels(to: store)
        let asrCounter = CallCounter(), speakerCounter = CallCounter()
        for (meetingID, stage) in [("speaker-resume", AudioImportStage.speakerProcessing), ("minutes-resume", .generatingMinutes)] {
            let meeting = Meeting(id: meetingID, title: "恢复", status: .processing, captureSource: .imported,
                createdAt: Date(timeIntervalSince1970: 10), startedAt: Date(timeIntervalSince1970: 100),
                endedAt: Date(timeIntervalSince1970: 102), audioFilePath: fixture.audioURL.path)
            try store.upsertMeeting(meeting)
            try store.upsertSegment(TranscriptSegment(id: "segment-\(meetingID)", meetingID: meetingID,
                startMs: 0, endMs: 1_000, speakerLabel: "未知发言人 1", rawText: "已有文字", processedText: "已有文字", finalText: "已有文字"))
            try store.saveAudioImportJob(AudioImportJob(meetingID: meetingID, parts: [], stage: stage))
        }
        var deps = dependencies(fixture)
        deps.transcribe = { _, _ in await asrCounter.increment(); return ASRSegment(startMs: 0, endMs: 1, text: "不应调用") }
        deps.processAudioImportSpeakers = { _ in await speakerCounter.increment(); return true }
        let app = makeApp(store: store, fixture: fixture, dependencies: deps, resume: true)
        await app.waitForAudioImport(meetingID: "speaker-resume")
        await app.waitForAudioImport(meetingID: "minutes-resume")
        #expect(await asrCounter.count == 0)
        #expect(await speakerCounter.count == 1)
        #expect(app.audioImportJobsByMeeting["speaker-resume"]?.stage == .completed)
        #expect(app.audioImportJobsByMeeting["minutes-resume"]?.stage == .completed)
    }

    @Test("startup does not launch postprocess recovery alongside an audio import")
    func startupDoesNotDoubleLaunchMinutesRecovery() async throws {
        let fixture = try makeFixture(durationMs: 2_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory)
        try addModels(to: store)
        try store.upsertModelSource(ModelSource(id: "agent", type: .agent, name: "test Agent", baseURL: "http://127.0.0.1:1/v1", selectedModel: "test", isDefault: true, enabled: true))
        let meetingID = "audio-import-pending-marker"
        let meeting = Meeting(id: meetingID, title: "有恢复标记", status: .processing, captureSource: .imported,
            createdAt: Date(timeIntervalSince1970: 10), startedAt: Date(timeIntervalSince1970: 100),
            endedAt: Date(timeIntervalSince1970: 102), audioFilePath: fixture.audioURL.path)
        try store.upsertMeeting(meeting)
        try store.upsertSegment(TranscriptSegment(id: "existing-\(meetingID)", meetingID: meetingID,
            startMs: 0, endMs: 1_000, speakerLabel: "未知发言人 1", rawText: "已有内容", processedText: "已有内容", finalText: "已有内容"))
        try store.saveAudioImportJob(AudioImportJob(meetingID: meetingID, parts: [], stage: .generatingMinutes))
        try store.setAppSetting(AppSettingKey.pendingPostprocessMeetingIDs, value: "[\"\(meetingID)\"]")
        let minutesCounter = MinutesCallCounter()
        let app = makeApp(store: store, fixture: fixture, dependencies: dependencies(fixture), minutesCounter: minutesCounter, resume: true)
        await app.waitForAudioImport(meetingID: meetingID)
        try await Task.sleep(for: .milliseconds(100))

        #expect(await minutesCounter.count == 1)
        #expect(app.audioImportJobsByMeeting[meetingID]?.stage == .completed)
        #expect(app.meetings.first(where: { $0.id == meetingID })?.status == .done)
    }

    @Test("failed initial transaction leaves meeting draft and creates no job")
    func initialTransactionFailureIsAtomic() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory); try addModels(to: store)
        let meeting = Meeting(id: "audio-import-tx-fail", title: "原草稿", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        var deps = dependencies(fixture)
        deps.makeAudioBookmark = { url in store.close(); return Data(url.path.utf8) }
        let app = makeApp(store: store, fixture: fixture, dependencies: deps)
        #expect(!app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL]))
        #expect(app.meetings.first(where: { $0.id == meeting.id })?.status == .draft)
        #expect(app.audioImportJobsByMeeting[meeting.id] == nil)
    }

    @Test("cancel marks the job failed and preserves an existing canonical audio")
    func cancellationPreservesCanonical() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory); try addModels(to: store)
        let meeting = Meeting(id: "audio-import-cancel", title: "取消", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        var deps = dependencies(fixture); deps.audioImportMerger = DelayedAudioMerger(fixtureURL: fixture.audioURL)
        let app = makeApp(store: store, fixture: fixture, dependencies: deps)
        let canonical = fixture.directory.appendingPathComponent("audio/Meetings/\(meeting.id)/imported.wav")
        try FileManager.default.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("previous".utf8).write(to: canonical)
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL]))
        try await Task.sleep(for: .milliseconds(50))
        app.cancelAudioImport(meetingID: meeting.id)
        await app.waitForAudioImport(meetingID: meeting.id)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .failed)
        #expect(try Data(contentsOf: canonical) == Data("previous".utf8))
    }

    @Test("progress callback from an earlier run is ignored after retry")
    func staleRunProgressIsIgnored() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try makeStore(fixture.directory); try addModels(to: store)
        let meeting = Meeting(id: "audio-import-stale-run", title: "新会议", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        let callback = SavedProgressCallback(), attempts = ASRAttemptCounter()
        var deps = dependencies(fixture); deps.audioImportMerger = SavingCallbackMerger(fixtureURL: fixture.audioURL, savedCallback: callback)
        deps.transcribe = { chunk, _ in
            if await attempts.shouldFail() { throw MockASRFailure() }
            return ASRSegment(startMs: chunk.startMs, endMs: chunk.endMs, text: "重试成功")
        }
        let app = makeApp(store: store, fixture: fixture, dependencies: deps)
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL]))
        await app.waitForAudioImport(meetingID: meeting.id)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .failed)
        let previousProgress = try #require(app.audioImportProgressByMeeting[meeting.id])
        #expect(app.retryAudioImport(meetingID: meeting.id))
        callback.emit(AudioImportMergeProgress(currentPartIndex: 99, completedDurationMs: 999_999, totalDurationMs: 999_999))
        await app.waitForAudioImport(meetingID: meeting.id)
        await Task.yield()
        #expect(app.audioImportProgressByMeeting[meeting.id] == previousProgress)
        #expect(app.audioImportJobsByMeeting[meeting.id]?.stage == .completed)
    }

    @Test("audio checkpoint transaction failure keeps preparing job and source bookmarks")
    func audioCommitFailureKeepsPreparingCheckpoint() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let databasePath = fixture.directory.appendingPathComponent("store.sqlite").path
        let store = try AppPersistenceStore(path: databasePath, apiKeyStore: AudioImportTestKeys())
        try addModels(to: store)
        let meeting = Meeting(id: "audio-import-audio-tx", title: "音频提交失败", status: .draft, createdAt: Date(timeIntervalSince1970: 10))
        try store.upsertMeeting(meeting)
        var deps = dependencies(fixture); deps.audioImportMerger = ClosingStoreAudioMerger(fixtureURL: fixture.audioURL, store: store)
        let app = makeApp(store: store, fixture: fixture, dependencies: deps)
        #expect(app.startAudioImport(meetingID: meeting.id, orderedURLs: [fixture.audioURL]))
        await app.waitForAudioImport(meetingID: meeting.id)
        let reopened = try AppPersistenceStore(path: databasePath, apiKeyStore: AudioImportTestKeys())
        let loaded = try #require(reopened.loadAudioImportJobs().jobs.first)
        #expect(loaded.stage == .preparing)
        #expect(loaded.parts.first?.sourceBookmark != nil)
        #expect(try reopened.loadSnapshot().meetings.first(where: { $0.id == meeting.id })?.audioFilePath == nil)
    }

    private func makeStore(_ directory: URL) throws -> AppPersistenceStore {
        try AppPersistenceStore(path: directory.appendingPathComponent("store.sqlite").path, apiKeyStore: AudioImportTestKeys())
    }

    private func addModels(to store: AppPersistenceStore) throws {
        try store.upsertModelSource(ModelSource(id: "asr", type: .asr, name: "mock ASR", baseURL: "mock://asr", selectedModel: "mock", isDefault: true, enabled: true))
        try store.upsertModelSource(ModelSource(id: "agent", type: .agent, name: "mock Agent", baseURL: "mock://meeting-minutes", selectedModel: "mock", isDefault: true, enabled: true))
    }

    private func dependencies(_ fixture: (directory: URL, audioURL: URL)) -> RecordingDependencies {
        var deps = RecordingDependencies()
        deps.audioRootURL = fixture.directory.appendingPathComponent("audio")
        deps.audioImportMerger = CopyAudioMerger(fixtureURL: fixture.audioURL)
        deps.makeAudioBookmark = { Data($0.path.utf8) }
        deps.resolveAudioBookmark = { (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), false) }
        deps.transcribe = { chunk, _ in ASRSegment(startMs: chunk.startMs, endMs: chunk.endMs, text: "完成交付计划") }
        return deps
    }

    private func makeApp(store: AppPersistenceStore, fixture: (directory: URL, audioURL: URL), dependencies: RecordingDependencies,
                         minutesCounter: MinutesCallCounter? = nil, resume: Bool = false) -> AppState {
        AppState(storeFactory: { store }, pendingTranscriptionRootURL: fixture.directory.appendingPathComponent("pending"), resumePendingTranscriptions: resume,
            meetingMinutesGenerator: MeetingMinutesGenerator(storageDirectory: fixture.directory.appendingPathComponent("minutes"), modelResponseGenerator: { _, _, _ in
                await minutesCounter?.increment()
                return "{\"title\":\"测试纪要\",\"summary\":\"摘要\",\"topics\":[],\"actions\":[]}"
            }), recordingDependencies: dependencies)
    }

    private func makeFixture(durationMs: Int = 2_000, silence: Range<Int>? = nil) throws -> (directory: URL, audioURL: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let audioURL = directory.appendingPathComponent("input.wav")
        let writer = try MeetingAudioWriter(url: audioURL)
        let frames = durationMs * 16
        let samples = (0..<frames).map { index in
            silence?.contains(index) == true ? 0 : Float(sin(Double(index) * 2 * .pi * 220 / 16_000)) * 0.35
        }
        try writer.append(AudioChunk(sequence: 0, startMs: 0, endMs: durationMs, samples: samples, format: AudioFormatDescription(sampleRate: 16_000, channels: 1)))
        try writer.finish()
        return (directory, audioURL)
    }
}

private actor MinutesCallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
