import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@Suite("AppState recording finalization")
@MainActor
struct AppStateRecordingFinalizationTests {
    @Test("startup removes stale meeting-minutes recovery markers from failed meetings")
    func startupPrunesFailedMeetingRecoveryMarker() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-stale-minutes-marker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "failed-meeting-with-stale-marker"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "失败会议",
            status: .failed,
            createdAt: Date(),
            endedAt: Date()
        ))
        try store.setAppSetting(
            AppSettingKey.pendingPostprocessMeetingIDs,
            value: "[\"\(meetingID)\"]"
        )

        _ = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false
        )

        #expect(try store.loadSnapshot().appSettings[AppSettingKey.pendingPostprocessMeetingIDs] == "[]")
    }

    @Test("completion without a meeting minutes model finishes without confirmation")
    func completionWithoutMinutesModelFinishesDirectly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-no-postprocess-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-no-postprocess"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "无会议纪要模型",
            status: .processing,
            createdAt: Date(),
            endedAt: Date()
        ))
        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false
        )

        appState.finalizeStoppedMeeting(meetingID: meetingID)

        let completed = try #require(appState.meetings.first(where: { $0.id == meetingID }))
        #expect(completed.status == .done)
        #expect(completed.handoffStatus == .ignored)
    }

    @Test("mock ASR completion finishes without confirmation")
    func mockASRCompletionFinishesDirectly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-mock-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-mock-asr"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "模拟转写",
            status: .draft,
            createdAt: Date()
        ))
        try store.upsertModelSource(ModelSource(
            id: "asr-mock",
            type: .asr,
            name: "Mock ASR",
            baseURL: "mock://asr",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))
        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false
        )

        appState.transcribeMockAudioWithDefaultASR()
        for _ in 0..<100 where appState.meetings.first(where: { $0.id == meetingID })?.status != .done {
            try await Task.sleep(for: .milliseconds(10))
        }

        let completed = try #require(appState.meetings.first(where: { $0.id == meetingID }))
        #expect(completed.status == .done)
        #expect(completed.handoffStatus == .ignored)
    }

    @Test("mock ASR success updates the meeting that started it after selection changes")
    func mockASRSuccessKeepsOriginalMeetingIdentity() async throws {
        let fixture = try ASRSelectionFixture(name: "success", baseURL: "mock://asr")
        defer { fixture.remove() }
        let appState = fixture.makeAppState()
        appState.selectedMeetingID = fixture.firstMeetingID

        appState.transcribeMockAudioWithDefaultASR()
        appState.selectedMeetingID = fixture.secondMeetingID

        for _ in 0..<200 where appState.meetings.first(where: { $0.id == fixture.firstMeetingID })?.status != .done {
            try await Task.sleep(for: .milliseconds(20))
        }

        let first = try #require(appState.meetings.first(where: { $0.id == fixture.firstMeetingID }))
        let second = try #require(appState.meetings.first(where: { $0.id == fixture.secondMeetingID }))
        #expect(first.status == .done)
        #expect(first.handoffStatus == .ignored)
        #expect(appState.segmentsByMeeting[fixture.firstMeetingID]?.count == 1)
        #expect(second.status == .draft)
        #expect(second.handoffStatus == .ignored)
        #expect(appState.segmentsByMeeting[fixture.secondMeetingID, default: []].isEmpty)
        #expect(appState.selectedMeetingID == fixture.secondMeetingID)
    }

    @Test("mock ASR failure updates the meeting that started it after selection changes")
    func mockASRFailureKeepsOriginalMeetingIdentity() async throws {
        let fixture = try ASRSelectionFixture(name: "failure", baseURL: "http://127.0.0.1:1/v1")
        defer { fixture.remove() }
        let appState = fixture.makeAppState()
        appState.selectedMeetingID = fixture.firstMeetingID

        appState.transcribeMockAudioWithDefaultASR()
        appState.selectedMeetingID = fixture.secondMeetingID

        for _ in 0..<200 where appState.meetings.first(where: { $0.id == fixture.firstMeetingID })?.status != .failed {
            try await Task.sleep(for: .milliseconds(20))
        }

        let first = try #require(appState.meetings.first(where: { $0.id == fixture.firstMeetingID }))
        let second = try #require(appState.meetings.first(where: { $0.id == fixture.secondMeetingID }))
        #expect(first.status == .failed)
        #expect(second.status == .draft)
        #expect(second.handoffStatus == .ignored)
        #expect(appState.segmentsByMeeting[fixture.secondMeetingID, default: []].isEmpty)
        #expect(appState.selectedMeetingID == fixture.secondMeetingID)
    }

    @Test("stopping keeps existing transcript unchanged without automatic minutes and supports manual generation")
    func automaticMinutesUseRealtimeTranscriptWithoutRewritingIt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-finalization-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-realtime-only"
        let segmentID = "segment-live"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "新会议 1",
            status: .processing,
            captureSource: .microphone,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610)
        ))
        try store.upsertSegment(TranscriptSegment(
            id: segmentID,
            meetingID: meetingID,
            startMs: 0,
            endMs: 10_000,
            speakerLabel: "未分配发言人",
            autoSpeakerLabel: "未分配发言人",
            rawText: "我们讨论产品路线和交付风险",
            processedText: "我们讨论产品路线和交付风险",
            finalText: "我们讨论产品路线和交付风险"
        ))
        try store.upsertDiarizationRun(DiarizationRun(
            id: "legacy-run",
            meetingID: meetingID,
            scope: .full,
            status: .failed,
            audioFilePath: "/legacy/recording.wav"
        ))
        try store.upsertModelSource(ModelSource(
            id: "minutes-mock",
            type: .agent,
            name: "Mock meeting minutes",
            baseURL: "mock://meeting-minutes",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))
        try store.upsertModelSource(ModelSource(
            id: "legacy-voiceprint",
            type: .voiceprint,
            name: "Legacy voiceprint",
            baseURL: "sidecar://diarization",
            selectedModel: "legacy",
            isDefault: true,
            enabled: true
        ))
        try store.setAppSetting(
            AppSettingKey.pendingPostprocessMeetingIDs,
            value: "[\"\(meetingID)\"]"
        )

        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false,
            meetingMinutesGenerator: MeetingMinutesGenerator(
                storageDirectory: directory.appendingPathComponent("MeetingMinutes")
            ),
            batteryStateOverride: { false }
        )

        appState.selectedMeetingID = meetingID
        appState.finalizeStoppedMeeting(meetingID: meetingID)

        #expect(appState.segmentsByMeeting[meetingID]?.map(\.id) == [segmentID])
        #expect(appState.segmentsByMeeting[meetingID]?.first?.finalText == "我们讨论产品路线和交付风险")
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.handoffStatus == .ignored)
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.title == "新会议 1")
        #expect(appState.meetingMinutesArtifacts[meetingID] == nil)
        #expect(appState.diarizationRunsByMeeting[meetingID]?.map(\.id) == ["legacy-run"])
        #expect(appState.modelSources.contains(where: { $0.id == "legacy-voiceprint" }))
        #expect(!appState.modelSources.contains(where: { $0.id == VoiceprintModelMigration.bundledSidecarID }))
        #expect(!appState.isMeetingPostprocessing(meetingID))

        appState.generateSelectedMeetingMinutes()
        await appState.waitForMeetingMinutesGeneration(meetingID: meetingID)

        #expect(appState.segmentsByMeeting[meetingID]?.map(\.id) == [segmentID])
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.title == "项目进展与后续安排")
        #expect(appState.meetingMinutesArtifacts[meetingID]?.markdown.contains("## 五、后续行动项") == true)
    }

    @Test("interrupted processing with existing transcript finishes cleanly on restart without auto-generating minutes")
    func interruptedMinutesGenerationResumes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-interrupted-postprocess"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "新会议 1",
            status: .processing,
            captureSource: .microphone,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610)
        ))
        try store.upsertSegment(TranscriptSegment(
            id: "segment-live",
            meetingID: meetingID,
            startMs: 0,
            endMs: 10_000,
            speakerLabel: "未分配发言人",
            rawText: "嗯我们讨论恢复后处理"
        ))
        try store.upsertModelSource(ModelSource(
            id: "minutes-mock",
            type: .agent,
            name: "Mock meeting minutes",
            baseURL: "mock://meeting-minutes",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))
        try store.setAppSetting(
            AppSettingKey.pendingPostprocessMeetingIDs,
            value: "[\"\(meetingID)\"]"
        )

        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: true,
            meetingMinutesGenerator: MeetingMinutesGenerator(
                storageDirectory: directory.appendingPathComponent("MeetingMinutes")
            )
        )

        for _ in 0..<100 {
            if appState.meetings.first(where: { $0.id == meetingID })?.status == .done {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.handoffStatus == .ignored)
        #expect(!appState.isMeetingPostprocessing(meetingID))
        #expect(appState.meetingMinutesArtifacts[meetingID] == nil)
    }

    @Test("processing status without a postprocess marker is not auto-polished")
    func interruptedRetranscriptionIsNotTreatedAsPostprocess() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-retranscription-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-interrupted-retranscription"
        let originalText = "嗯这是尚未完成的重转写片段"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "旧会议",
            status: .processing,
            captureSource: .microphone,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610)
        ))
        try store.upsertSegment(TranscriptSegment(
            id: "partial-segment",
            meetingID: meetingID,
            startMs: 0,
            endMs: 10_000,
            speakerLabel: "未分配发言人",
            rawText: originalText
        ))
        try store.upsertModelSource(ModelSource(
            id: "postprocess-mock",
            type: .postprocess,
            name: "Mock postprocess",
            baseURL: "mock://postprocess",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))

        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: true
        )
        for _ in 0..<100 where appState.meetings.first(where: { $0.id == meetingID })?.status == .processing {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .failed)
        #expect(appState.segmentsByMeeting[meetingID]?.first?.rawText == originalText)
        #expect(appState.segmentsByMeeting[meetingID]?.first?.finalText.isEmpty == true)
        #expect(!appState.recentlyCompletedMeetingIDs.contains(meetingID))
    }

    @Test("historical pending ASR stays blocked after app restart")
    func historicalPendingASRIsNotResumedOnRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-pending-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-exhausted-pending-asr"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "历史待转写会议",
            status: .failed,
            captureSource: .microphone,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610)
        ))
        try store.upsertModelSource(ModelSource(
            id: "asr-mock",
            type: .asr,
            name: "Mock ASR",
            baseURL: "mock://asr",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))

        let pendingRoot = directory.appendingPathComponent("PendingASR")
        let queue = try PendingTranscriptionQueue(rootDirectoryURL: pendingRoot)
        let record = try await queue.enqueue(
            meetingID: meetingID,
            chunk: AudioChunk(
                sequence: 1,
                startMs: 0,
                endMs: 100,
                samples: Array(repeating: 0.1, count: 1_600),
                format: AudioFormatDescription(sampleRate: 16_000, channels: 1)
            )
        )
        for _ in 0..<PendingTranscriptionQueue.defaultMaximumAttempts {
            _ = try #require(try await queue.next(meetingID: meetingID))
            _ = try await queue.markFailed(id: record.id)
        }
        _ = try await queue.enqueue(
            meetingID: meetingID,
            chunk: AudioChunk(
                sequence: 2,
                startMs: 100,
                endMs: 200,
                samples: Array(repeating: 0.1, count: 1_600),
                format: AudioFormatDescription(sampleRate: 16_000, channels: 1)
            )
        )

        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: pendingRoot,
            resumePendingTranscriptions: true
        )
        try await Task.sleep(for: .milliseconds(200))

        let recoveredQueue = try PendingTranscriptionQueue(rootDirectoryURL: pendingRoot)
        let recoveredRecords = await recoveredQueue.pendingRecords(meetingID: meetingID)
        #expect(recoveredRecords.map(\.attemptCount) == [PendingTranscriptionQueue.defaultMaximumAttempts, 0])
        #expect(appState.segmentsByMeeting[meetingID, default: []].isEmpty)
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .failed)
    }

    @Test("ASR timeout and cancellation are not retried automatically")
    func asrTimeoutIsNotRetriedAutomatically() {
        #expect(!AppState.shouldAutomaticallyRetryASR(after: URLError(.timedOut)))
        #expect(!AppState.shouldAutomaticallyRetryASR(after: URLError(.cancelled)))
        #expect(AppState.shouldAutomaticallyRetryASR(after: URLError(.cannotConnectToHost)))
    }

    @Test("stopped recording saves audio and each model stage runs only after a manual request")
    func stoppedRecordingThenManuallyTranscribesAndGeneratesMinutes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-post-meeting-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let recordingURL = try writeTestWAV(at: directory.appendingPathComponent("recording.wav"), durationSeconds: 3)
        let micURL = try writeTestWAV(at: directory.appendingPathComponent("microphone.wav"), durationSeconds: 3)
        let computerURL = try writeTestWAV(at: directory.appendingPathComponent("computer.wav"), durationSeconds: 3)

        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-post-meeting-asr"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "新会议 1",
            status: .processing,
            captureSource: .mixed,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610),
            audioFilePath: recordingURL.path,
            microphoneAudioFilePath: micURL.path,
            computerAudioFilePath: computerURL.path
        ))
        try store.upsertModelSource(ModelSource(
            id: "asr-mock",
            type: .asr,
            name: "Mock ASR",
            baseURL: "mock://asr",
            selectedModel: "Qwen3-ASR-1.7B-8bit",
            isDefault: true,
            enabled: true
        ))
        try store.upsertModelSource(ModelSource(
            id: "minutes-mock",
            type: .agent,
            name: "Mock meeting minutes",
            baseURL: "mock://meeting-minutes",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))

        let callRecorder = LockedFileURLRecorder()
        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false,
            meetingMinutesGenerator: MeetingMinutesGenerator(
                storageDirectory: directory.appendingPathComponent("MeetingMinutes")
            ),
            recordingDependencies: RecordingDependencies(
                transcribeFile: { fileURL, _, _ in
                    callRecorder.record(fileURL)
                    return [
                        ASRSegment(startMs: 0, endMs: 1_500, text: "我们先同步项目进度。"),
                        ASRSegment(startMs: 1_500, endMs: 3_000, text: "下周三前完成接口联调。")
                    ]
                }
            ),
            batteryStateOverride: { false }
        )

        appState.selectedMeetingID = meetingID
        appState.finalizeStoppedMeeting(meetingID: meetingID)

        #expect(callRecorder.recordedURLs().isEmpty)
        #expect(appState.segmentsByMeeting[meetingID, default: []].isEmpty)
        #expect(appState.meetingMinutesArtifacts[meetingID] == nil)
        appState.retranscribeSelectedMeetingFromRecording()
        await appState.waitForRecordingRetranscription()
        #expect(callRecorder.recordedURLs() == [recordingURL])
        let segments = appState.segmentsByMeeting[meetingID, default: []]
        #expect(segments.map(\.finalText) == ["我们先同步项目进度。", "下周三前完成接口联调。"])
        #expect(segments.map(\.startMs) == [0, 1_500])
        #expect(segments.map(\.endMs) == [1_500, 3_000])
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.title == "新会议 1")
        #expect(appState.meetingMinutesArtifacts[meetingID] == nil)
        appState.generateSelectedMeetingMinutes()
        await appState.waitForMeetingMinutesGeneration(meetingID: meetingID)

        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.meetings.first(where: { $0.id == meetingID })?.title == "项目进展与后续安排")
        #expect(appState.meetingMinutesArtifacts[meetingID] != nil)
    }

    @Test("stopped recording without ASR preserves audio and allows manual one-shot retranscription")
    func stoppedRecordingWithoutASRPreservesAudioAndAllowsManualRetry() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-missing-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let recordingURL = try writeTestWAV(at: directory.appendingPathComponent("recording.wav"), durationSeconds: 2)
        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-without-asr"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "未配置转写模型会议",
            status: .processing,
            captureSource: .microphone,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610),
            audioFilePath: recordingURL.path
        ))

        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false,
            recordingDependencies: RecordingDependencies(
                transcribeFile: { _, durationMs, _ in
                    [ASRSegment(startMs: 0, endMs: durationMs, text: "补配模型后一次性转写成功")]
                }
            ),
            batteryStateOverride: { false }
        )
        appState.selectedMeetingID = meetingID

        appState.finalizeStoppedMeeting(meetingID: meetingID)

        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.segmentsByMeeting[meetingID, default: []].isEmpty)
        #expect(FileManager.default.fileExists(atPath: recordingURL.path))

        appState.addModelSource(type: .asr)
        var asrSource = try #require(appState.modelSources.first(where: { $0.type == .asr }))
        asrSource.baseURL = "mock://asr"
        asrSource.selectedModel = "Qwen3-ASR-1.7B-8bit"
        asrSource.enabled = true
        asrSource.isDefault = true
        appState.updateModelSource(asrSource)
        appState.retranscribeSelectedMeetingFromRecording()
        await appState.waitForRecordingRetranscription()

        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.segmentsByMeeting[meetingID]?.map(\.finalText) == ["补配模型后一次性转写成功"])
    }

    @Test("manual retranscription replaces transcript without overwriting existing minutes and preserves segments on failure")
    func manualRetranscriptionDoesNotOverwriteMinutesAndPreservesSegmentsOnFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-manual-retranscribe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let recordingURL = try writeTestWAV(at: directory.appendingPathComponent("recording.wav"), durationSeconds: 2)
        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-manual-retranscribe"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "已有纪要的会议",
            status: .done,
            captureSource: .microphone,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610),
            audioFilePath: recordingURL.path
        ))
        try store.upsertSegment(TranscriptSegment(
            id: "old-segment",
            meetingID: meetingID,
            startMs: 0,
            endMs: 2_000,
            speakerLabel: "未分配发言人",
            rawText: "旧转写内容",
            processedText: "旧转写内容",
            finalText: "旧转写内容"
        ))
        try store.upsertModelSource(ModelSource(
            id: "asr-mock",
            type: .asr,
            name: "Mock ASR",
            baseURL: "mock://asr",
            selectedModel: "Qwen3-ASR-1.7B-8bit",
            isDefault: true,
            enabled: true
        ))
        try store.upsertModelSource(ModelSource(
            id: "minutes-mock",
            type: .agent,
            name: "Mock meeting minutes",
            baseURL: "mock://meeting-minutes",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))

        let shouldFail = LockedFlag(false)
        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false,
            meetingMinutesGenerator: MeetingMinutesGenerator(
                storageDirectory: directory.appendingPathComponent("MeetingMinutes")
            ),
            recordingDependencies: RecordingDependencies(
                transcribeFile: { _, durationMs, _ in
                    if shouldFail.get() {
                        throw ASRClientError.invalidResponseStatus(500, "server error")
                    }
                    return [ASRSegment(startMs: 0, endMs: durationMs, text: "新的一次性转写内容")]
                }
            ),
            batteryStateOverride: { false }
        )
        appState.selectedMeetingID = meetingID

        appState.generateSelectedMeetingMinutes()
        await appState.waitForMeetingMinutesGeneration(meetingID: meetingID)
        let originalMinutes = try #require(appState.meetingMinutesArtifacts[meetingID])

        appState.retranscribeSelectedMeetingFromRecording()
        await appState.waitForRecordingRetranscription()

        #expect(appState.segmentsByMeeting[meetingID]?.map(\.finalText) == ["新的一次性转写内容"])
        #expect(appState.meetingMinutesArtifacts[meetingID] == originalMinutes)

        shouldFail.set(true)
        appState.retranscribeSelectedMeetingFromRecording()
        await appState.waitForRecordingRetranscription()

        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .failed)
        #expect(appState.segmentsByMeeting[meetingID]?.map(\.finalText) == ["新的一次性转写内容"])
    }

    @Test("legacy post-meeting transcription waits for user after app restart")
    func interruptedPostMeetingTranscriptionWaitsAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-app-resume-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let recordingURL = try writeTestWAV(at: directory.appendingPathComponent("recording.wav"), durationSeconds: 2)
        let store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        let meetingID = "meeting-interrupted-asr"
        try store.upsertMeeting(Meeting(
            id: meetingID,
            title: "新会议 1",
            status: .processing,
            captureSource: .microphone,
            createdAt: Date(timeIntervalSince1970: 1_784_100_000),
            startedAt: Date(timeIntervalSince1970: 1_784_100_010),
            endedAt: Date(timeIntervalSince1970: 1_784_100_610),
            audioFilePath: recordingURL.path
        ))
        try store.upsertModelSource(ModelSource(
            id: "asr-mock",
            type: .asr,
            name: "Mock ASR",
            baseURL: "mock://asr",
            selectedModel: "Qwen3-ASR-1.7B-8bit",
            isDefault: true,
            enabled: true
        ))
        try store.upsertModelSource(ModelSource(
            id: "minutes-mock",
            type: .agent,
            name: "Mock meeting minutes",
            baseURL: "mock://meeting-minutes",
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))
        try store.setAppSetting(
            AppSettingKey.pendingPostprocessMeetingIDs,
            value: "[\"\(meetingID)\"]"
        )

        let appState = AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: true,
            meetingMinutesGenerator: MeetingMinutesGenerator(
                storageDirectory: directory.appendingPathComponent("MeetingMinutes")
            ),
            recordingDependencies: RecordingDependencies(
                transcribeFile: { _, durationMs, _ in
                    [ASRSegment(startMs: 0, endMs: durationMs, text: "重启后恢复的一次性转写内容")]
                }
            )
        )

        for _ in 0..<150 {
            if appState.meetings.first(where: { $0.id == meetingID })?.status == .done {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(appState.meetings.first(where: { $0.id == meetingID })?.status == .done)
        #expect(appState.segmentsByMeeting[meetingID, default: []].isEmpty)
        #expect(appState.pendingLocalAIMeetings(for: .transcription).contains { $0.id == meetingID })
        #expect(appState.meetingMinutesArtifacts[meetingID] == nil)
    }
}

private func writeTestWAV(at url: URL, durationSeconds: Int) throws -> URL {
    let sampleCount = max(1, durationSeconds * 16_000)
    let samples = (0..<sampleCount).map { index in
        Float(sin(Double(index) * 0.05) * 0.2)
    }
    let wavData = WAVEncoder.encode(chunk: AudioChunk(
        sequence: 1,
        startMs: 0,
        endMs: durationSeconds * 1_000,
        samples: samples,
        format: AudioFormatDescription(sampleRate: 16_000, channels: 1)
    ))
    try wavData.write(to: url)
    return url
}

private final class LockedFileURLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func record(_ url: URL) {
        lock.withLock { urls.append(url) }
    }

    func recordedURLs() -> [URL] {
        lock.withLock { urls }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) {
        self.value = value
    }

    func get() -> Bool {
        lock.withLock { value }
    }

    func set(_ newValue: Bool) {
        lock.withLock { value = newValue }
    }
}

private final class ASRSelectionFixture {
    let firstMeetingID = "meeting-asr-a"
    let secondMeetingID = "meeting-asr-b"
    let directory: URL
    let store: AppPersistenceStore

    init(name: String, baseURL: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-tingji-asr-selection-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try AppPersistenceStore(
            path: directory.appendingPathComponent("test.sqlite").path,
            apiKeyStore: TestModelSourceAPIKeyStore()
        )
        try store.upsertMeeting(Meeting(
            id: secondMeetingID,
            title: "会议 B",
            status: .draft,
            createdAt: Date(timeIntervalSince1970: 100)
        ))
        try store.upsertMeeting(Meeting(
            id: firstMeetingID,
            title: "会议 A",
            status: .draft,
            createdAt: Date(timeIntervalSince1970: 200)
        ))
        try store.upsertModelSource(ModelSource(
            id: "asr-selection-\(name)",
            type: .asr,
            name: "ASR selection \(name)",
            baseURL: baseURL,
            selectedModel: "mock",
            isDefault: true,
            enabled: true
        ))
    }

    @MainActor
    func makeAppState() -> AppState {
        AppState(
            storeFactory: { store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"),
            resumePendingTranscriptions: false
        )
    }

    func remove() {
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class TestModelSourceAPIKeyStore: @unchecked Sendable, ModelSourceAPIKeyStore {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func apiKey(for reference: String) throws -> String? {
        lock.withLock { values[reference] }
    }

    func setAPIKey(_ apiKey: String, for reference: String) throws {
        lock.withLock { values[reference] = apiKey }
    }

    func removeAPIKey(for reference: String) throws {
        lock.withLock { _ = values.removeValue(forKey: reference) }
    }
}
