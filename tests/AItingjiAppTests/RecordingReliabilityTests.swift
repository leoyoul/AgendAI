import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@MainActor
@Suite("Recording reliability")
struct RecordingReliabilityTests {
    @Test("restart terminates paused meeting without compressing the pause gap", arguments: [false, true])
    func pausedRecoveryKeepsLastIntervalEnd(alreadyEnded: Bool) throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        let start = Date(timeIntervalSince1970: 1_000)
        let wav = fixture.directory.appendingPathComponent("previous.wav")
        let writer = try MeetingAudioWriter(url: wav)
        try writer.append(Self.chunk)
        try writer.finish()
        try fixture.store.upsertMeeting(Meeting(
            id: "paused", title: "暂停恢复", status: .paused, createdAt: start,
            startedAt: start, endedAt: alreadyEnded ? start.addingTimeInterval(601) : nil,
            recordingIntervals: [
                MeetingRecordingInterval(startedAt: start, endedAt: start.addingTimeInterval(1)),
                MeetingRecordingInterval(startedAt: start.addingTimeInterval(600), endedAt: start.addingTimeInterval(601))
            ], audioFilePath: wav.path
        ))
        let state = fixture.state()
        let meeting = try #require(state.meetings.first(where: { $0.id == "paused" }))
        #expect(meeting.status == .failed)
        #expect(meeting.endedAt == start.addingTimeInterval(601))
        #expect(try fixture.store.loadSnapshot().meetings.first(where: { $0.id == "paused" })?.status == .failed)
        #expect(try WAVAudioSegmentReader.durationMs(from: wav) == 1_000)
    }

    @Test("recording recovery preserves meetings with an existing end", arguments: [false, true])
    func recordingRecoveryRespectsExistingEnd(alreadyEnded: Bool) throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        let original = Meeting(
            id: "recording-recovery", title: "录音恢复兼容", status: .recording,
            createdAt: Date(timeIntervalSince1970: 1_000),
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: alreadyEnded ? Date(timeIntervalSince1970: 1_010) : nil
        )
        try fixture.store.upsertMeeting(original)
        let state = fixture.state()
        let recovered = try #require(state.meetings.first(where: { $0.id == original.id }))
        let persisted = try #require(fixture.store.loadSnapshot().meetings.first(where: { $0.id == original.id }))
        if alreadyEnded {
            #expect(recovered == original)
            #expect(persisted == original)
        } else {
            #expect(recovered.status == .failed)
            #expect(recovered.endedAt == Date(timeIntervalSince1970: 1_900))
            #expect(persisted == recovered)
        }
    }

    @Test("cancelled warmup cannot start capture or overwrite the next meeting", arguments: [false, true])
    func cancelledWarmupCannotStartLate(fails: Bool) async throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        let warmup = RecordingGate()
        let old = ControlledRecordingCapture()
        let next = ControlledRecordingCapture()
        var calls = 0
        let state = fixture.state(dependencies: RecordingDependencies(
            makeCapture: { _ in calls += 1; return calls == 1 ? old : next },
            warmUp: {
                if calls == 1 {
                    await warmup.wait()
                    if fails { throw RecordingStartupError.asrWarmup("old warmup failure") }
                }
            }
        ))
        state.startRecordingPreview()
        await waitUntil { calls == 1 }
        // Let the startup task actually enter its non-cooperative warmup.
        await waitUntil { await warmup.isWaiting }
        state.stopRecordingPreview()
        #expect(state.recordingStartupState == .idle)
        #expect(state.activeRecordingMeetingID == nil)
        state.selectedMeetingID = "second"
        state.startRecordingPreview()
        await waitUntil { state.recordingStartupState == .recording }
        let nextStatus = state.statusMessage
        await warmup.release()
        await waitUntil { !old.isRunning }
        for _ in 0..<10 { await Task.yield() }
        #expect(!old.isRunning)
        #expect(!old.hasCallbacks)
        #expect(state.statusMessage == nextStatus)
        #expect(state.activeRecordingMeetingID == "second")
        #expect(state.meetings.first(where: { $0.id == "first" })?.status == .draft)
        state.stopRecordingPreview()
        await waitUntil { !state.isCaptureTransitioning }
        await state.waitForPostprocessing(meetingID: "second")
    }

    @Test("late start results and all old callbacks cannot contaminate a new capture", arguments: [false, true])
    func cancelledStartAndOldCallbacksStayIsolated(fails: Bool) async throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        let startup = RecordingGate()
        let old = ControlledRecordingCapture(startGate: startup, fails: fails)
        let next = ControlledRecordingCapture()
        var calls = 0
        let state = fixture.state(dependencies: RecordingDependencies(
            makeCapture: { _ in calls += 1; return calls == 1 ? old : next }, warmUp: {}
        ))
        state.startRecordingPreview()
        await waitUntil { old.hasCallbacks }
        state.stopRecordingPreview()
        #expect(state.recordingStartupState == .idle)
        state.selectedMeetingID = "second"
        state.startRecordingPreview()
        await waitUntil { next.isRunning }
        await startup.release()
        await waitUntil { old.hasCompletedStart && !old.isRunning }
        #expect(old.hasCompletedStart)
        let status = state.statusMessage
        old.emit(Self.chunk, includeError: true)
        for _ in 0..<30 { await Task.yield() }
        #expect(state.activeRecordingMeetingID == "second")
        #expect(state.recordingStartupState == .recording)
        #expect(state.statusMessage == status)
        #expect(state.inputLevel == 0)
        #expect(state.recordingElapsedMs == 0)
        // Queue both identities before yielding: an old shared buffer would mix both chunks.
        old.emit(Self.chunk, includeError: true)
        next.emit(Self.chunk)
        await waitUntil { state.recordingElapsedMs == 1_000 }
        #expect(state.recordingElapsedMs == 1_000)
        #expect(state.statusMessage == status)
        state.stopRecordingPreview()
        await waitUntil { !state.isCaptureTransitioning }
        let path = try #require(state.meetings.first(where: { $0.id == "second" })?.audioFilePath)
        #expect(try WAVAudioSegmentReader.durationMs(from: URL(fileURLWithPath: path)) == 1_000)
        await state.waitForPostprocessing(meetingID: "second")
    }

    @Test("cancel resume preserves paused audio even when capture starts late")
    func cancelledResumePreservesAudio() async throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        let startup = RecordingGate()
        let first = ControlledRecordingCapture()
        let late = ControlledRecordingCapture(startGate: startup)
        let third = ControlledRecordingCapture()
        var calls = 0
        let state = fixture.state(dependencies: RecordingDependencies(
            makeCapture: { _ in calls += 1; return calls == 1 ? first : calls == 2 ? late : third }, warmUp: {}
        ))
        state.startRecordingPreview()
        await waitUntil { state.recordingStartupState == .recording }
        first.emit(Self.chunk)
        state.pauseRecordingPreview()
        await waitUntil { !state.isCaptureTransitioning }
        let before = try #require(state.meetings.first(where: { $0.id == "first" }))
        let path = try #require(before.audioFilePath)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        state.resumeRecordingPreview()
        await waitUntil { late.hasCallbacks }
        state.stopRecordingPreview()
        #expect(state.recordingStartupState == .paused)
        #expect(state.activeRecordingMeetingID == "first")
        await startup.release()
        await waitUntil { late.hasCompletedStart && !late.isRunning }
        #expect(late.hasCompletedStart)
        late.emit(Self.chunk, includeError: true)
        for _ in 0..<30 { await Task.yield() }
        #expect(state.recordingStartupState == .paused)
        #expect(state.meetings.first(where: { $0.id == "first" })?.recordingIntervals == before.recordingIntervals)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
        state.resumeRecordingPreview()
        await waitUntil { third.isRunning }
        #expect(state.recordingStartupState == .recording)
        state.stopRecordingPreview()
        await waitUntil { !state.isCaptureTransitioning }
        await state.waitForPostprocessing(meetingID: "first")
    }

    @Test("pause does not trigger ASR and permits immediate resume or stop before post-meeting ASR completes", arguments: [true, false])
    func pauseDoesNotWaitForASR(resume: Bool) async throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        let asr = RecordingGate()
        let capture = ControlledRecordingCapture()
        let state = fixture.state(dependencies: RecordingDependencies(
            makeCapture: { _ in capture },
            transcribeFile: { _, durationMs, _ in
                await asr.wait()
                return [ASRSegment(startMs: 0, endMs: durationMs, text: "保留转写")]
            }
        ))
        state.startRecordingPreview()
        await waitUntil { state.recordingStartupState == .recording }
        capture.emit(Self.chunk)
        state.pauseRecordingPreview()
        await waitUntil { !state.isCaptureTransitioning }
        #expect(!state.isCaptureTransitioning, "pause must flush audio immediately without waiting for ASR")
        #expect(await !asr.isWaiting, "ASR must not start during recording or pause")
        if resume {
            state.resumeRecordingPreview()
            await waitUntil { state.recordingStartupState == .recording }
            #expect(state.recordingStartupState == .recording)
        } else {
            state.stopRecordingPreview()
            #expect(state.recordingStartupState == .idle)
            #expect(state.meetings.first(where: { $0.id == "first" })?.endedAt != nil)
            await waitUntil { !state.isCaptureTransitioning }
            #expect(!state.isCaptureTransitioning, "capture stop must finish before post-meeting ASR does")
            #expect(state.activeRecordingMeetingID == nil)
            let path = try #require(state.meetings.first(where: { $0.id == "first" })?.audioFilePath)
            #expect(try WAVAudioSegmentReader.durationMs(from: URL(fileURLWithPath: path)) == 1_000)
            await waitUntil { await asr.isWaiting }
        }
        if state.recordingStartupState == .recording || state.recordingStartupState == .paused {
            state.stopRecordingPreview()
            await waitUntil { !state.isCaptureTransitioning }
            await waitUntil { await asr.isWaiting }
        }
        await asr.release()
        await state.waitForPostprocessing(meetingID: "first")
        #expect(state.segmentsByMeeting["first"]?.first?.rawText == "保留转写")
    }

    @Test("stopped meeting finalizes behind a second recording without changing its capture or audio")
    func backgroundFinalizationKeepsSecondRecordingIsolated() async throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        let asr = RecordingGate()
        let firstCapture = ControlledRecordingCapture()
        let secondCapture = ControlledRecordingCapture()
        var captureCount = 0
        let state = fixture.state(dependencies: RecordingDependencies(
            makeCapture: { _ in captureCount += 1; return captureCount == 1 ? firstCapture : secondCapture },
            transcribeFile: { url, durationMs, _ in
                if url.path.contains("/first/") {
                    await asr.wait()
                    return [ASRSegment(startMs: 0, endMs: durationMs, text: "第一场原始转写")]
                }
                return [ASRSegment(startMs: 0, endMs: durationMs, text: "第二场原始转写")]
            }
        ))
        state.startRecordingPreview()
        await waitUntil { state.recordingStartupState == .recording }
        firstCapture.emit(Self.chunk)
        await waitUntil { state.recordingElapsedMs == 1_000 }
        state.stopRecordingPreview()
        await waitUntil { !state.isCaptureTransitioning }
        await waitUntil { await asr.isWaiting }
        #expect(!state.isCaptureTransitioning)
        #expect(state.activeRecordingMeetingID == nil)
        state.selectedMeetingID = "second"
        state.startRecordingPreview()
        await waitUntil { state.recordingStartupState == .recording }
        #expect(state.activeRecordingMeetingID == "second")
        secondCapture.emit(Self.chunk)
        await waitUntil { state.recordingElapsedMs == 1_000 }
        let secondBefore = try #require(state.meetings.first(where: { $0.id == "second" }))
        let secondURL = URL(fileURLWithPath: try #require(secondBefore.audioFilePath))
        let secondBytes = try Data(contentsOf: secondURL)
        await asr.release()
        await state.waitForPostprocessing(meetingID: "first")

        #expect(state.segmentsByMeeting["first"]?.map(\.rawText) == ["第一场原始转写"])
        #expect(state.meetings.first(where: { $0.id == "first" })?.status == .done)
        #expect(state.meetingMinutesArtifacts["first"]?.document.meetingID == "first")
        #expect(state.segmentsByMeeting["second", default: []].isEmpty)
        #expect(state.meetingMinutesArtifacts["second"] == nil)
        #expect(state.activeRecordingMeetingID == "second")
        #expect(state.recordingStartupState == .recording)
        #expect(state.selectedMeetingID == "second")
        #expect(state.recordingElapsedMs == 1_000)
        #expect(secondCapture.isRunning)
        #expect(state.meetings.first(where: { $0.id == "second" }) == secondBefore)
        #expect(try Data(contentsOf: secondURL) == secondBytes)

        state.stopRecordingPreview()
        await waitUntil { !state.isCaptureTransitioning }
        await state.waitForPostprocessing(meetingID: "second")
        #expect(try WAVAudioSegmentReader.durationMs(from: secondURL) == 1_000)
    }

    @Test("minutes stay independent from the retired task pool", arguments: [true, false])
    func minutesDoNotRequireTaskPool(manual: Bool) async throws {
        let fixture = try RecordingFixture()
        defer { fixture.remove() }
        try fixture.store.upsertSegment(TranscriptSegment(
            id: "transcript", meetingID: "first", startMs: 0, endMs: 1_000,
            speakerLabel: "speaker_1", rawText: "会议讨论后续工作"
        ))
        let state = fixture.state()
        let database = try Database(path: fixture.databaseURL.path)
        defer { database.close() }
        try database.execute("CREATE TRIGGER fail_task_sync BEFORE INSERT ON work_items BEGIN SELECT RAISE(ABORT, 'fixture sync disk failure'); END;")
        if manual {
            state.generateSelectedMeetingMinutes()
            await waitUntil { !state.generatingMeetingMinutesIDs.contains("first") }
        } else {
            state.finalizeStoppedMeeting(meetingID: "first")
            await state.waitForPostprocessing(meetingID: "first")
        }
        #expect(state.meetingMinutesArtifacts["first"] != nil)
        #expect(state.meetings.first(where: { $0.id == "first" })?.status == .done)
        #expect(!state.statusMessage.contains("任务同步失败"))
        #expect(state.workItemSyncErrorsByMeeting["first"] == nil)
        #expect(try fixture.store.loadWorkItems().filter { $0.sourceMeetingID == "first" }.isEmpty)

    }

    private static var chunk: AudioChunk {
        AudioChunk(sequence: 1, startMs: 0, endMs: 1_000,
            samples: (0..<16_000).map { Float(sin(Double($0) * 0.17) * 0.2) },
            format: AudioFormatDescription(sampleRate: 16_000, channels: 1))
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<150 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor RecordingGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    var isWaiting: Bool { continuation != nil }
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class ControlledRecordingCapture: AudioCaptureSession, @unchecked Sendable {
    let source: CaptureSource = .microphone
    private let lock = NSLock()
    private var callbacks: AudioCaptureCallbacks?
    private var running = false
    private var completedStart = false
    private let startGate: RecordingGate?
    private let fails: Bool
    var isRunning: Bool { lock.withLock { running } }
    var hasCompletedStart: Bool { lock.withLock { completedStart } }
    var hasCallbacks: Bool { lock.withLock { callbacks != nil } }
    init(startGate: RecordingGate? = nil, fails: Bool = false) {
        self.startGate = startGate
        self.fails = fails
    }
    func start(callbacks: AudioCaptureCallbacks) async throws {
        lock.withLock { self.callbacks = callbacks }
        await startGate?.wait()
        lock.withLock { completedStart = true }
        if fails { throw AudioCaptureError.startFailed("old startup failure") }
        lock.withLock { running = true }
    }
    func stop() async { lock.withLock { running = false } }
    func emit(_ chunk: AudioChunk, includeError: Bool = false) {
        let callbacks = lock.withLock { self.callbacks }
        callbacks?.onChunk(chunk)
        callbacks?.onTrackChunk(.microphone, chunk)
        if includeError {
            callbacks?.onLevel(0.9)
            callbacks?.onError(.startFailed("old capture error"))
        }
    }
}

@MainActor
private final class RecordingFixture {
    let directory: URL
    let databaseURL: URL
    let store: AppPersistenceStore
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("recording-reliability-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("test.sqlite")
        store = try AppPersistenceStore(path: databaseURL.path)
        for (id, time) in [("first", 200.0), ("second", 100.0)] {
            try store.upsertMeeting(Meeting(id: id, title: "会议\(id)", createdAt: Date(timeIntervalSince1970: time)))
        }
        for type in [ModelSourceType.asr, .agent] {
            try store.upsertModelSource(ModelSource(id: "mock-\(type)", type: type, name: "mock", baseURL: "mock://recording", selectedModel: "mock", isDefault: true, enabled: true))
        }
    }
    func state(dependencies: RecordingDependencies = RecordingDependencies()) -> AppState {
        var dependencies = dependencies
        dependencies.permissions = { CapturePermissionSnapshot(microphone: .authorized, screenRecording: .authorized) }
        dependencies.audioRootURL = directory
        return AppState(storeFactory: { self.store },
            pendingTranscriptionRootURL: directory.appendingPathComponent("PendingASR"), resumePendingTranscriptions: false,
            meetingMinutesGenerator: MeetingMinutesGenerator(storageDirectory: directory.appendingPathComponent("Minutes")),
            recordingDependencies: dependencies)
    }
    func remove() {
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }
}
