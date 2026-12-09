import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@MainActor
@Test func powerConfirmationCancelsAndBypassesOnAC() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try AppPersistenceStore(path: folder.appendingPathComponent("test.sqlite").path)
    var battery = true
    let state = AppState(storeFactory: { store }, pendingTranscriptionRootURL: folder.appendingPathComponent("pending"),
                         resumePendingTranscriptions: false, batteryStateOverride: { battery })
    var calls = 0
    state.confirmLocalAI("测试任务") { calls += 1 }
    #expect(state.showsBatteryConfirmation)
    #expect(calls == 0)
    state.resolveBatteryConfirmation(continueRunning: false)
    #expect(calls == 0)
    state.confirmLocalAI("测试任务") { calls += 1 }
    state.resolveBatteryConfirmation(continueRunning: true)
    #expect(calls == 1)
    battery = false
    state.confirmLocalAI("测试任务") { calls += 1 }
    #expect(!state.showsBatteryConfirmation)
    #expect(calls == 2)
    battery = true
    state.setWarnBeforeLocalAIOnBattery(false)
    state.confirmLocalAI("测试任务") { calls += 1 }
    #expect(calls == 3)
    #expect(try store.loadSnapshot().appSettings["warn_before_local_ai_on_battery"] == "false")
}

@MainActor
@Test func batchTranscriptionWaitsForBatteryConfirmationAndRunsOneMeetingAtATime() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try AppPersistenceStore(path: folder.appendingPathComponent("test.sqlite").path)
    try store.upsertModelSource(ModelSource(id: "asr", type: .asr, name: "测试 ASR", baseURL: "mock://asr",
                                            selectedModel: "test", isDefault: true, enabled: true))
    for (offset, id) in ["first", "second"].enumerated() {
        let audio = folder.appendingPathComponent(id + ".wav")
        let chunk = AudioChunk(sequence: 1, startMs: 0, endMs: 1_000,
            samples: Array(repeating: 0.2, count: 16_000), format: .init(sampleRate: 16_000, channels: 1))
        try WAVEncoder.encode(chunk: chunk).write(to: audio)
        try store.upsertMeeting(Meeting(id: id, title: id, status: .done,
            createdAt: Date(timeIntervalSince1970: Double(offset)), audioFilePath: audio.path))
    }
    let probe = BatchTranscriptionProbe()
    let dependencies = RecordingDependencies(transcribeFile: { url, duration, _ in
        await probe.record(url.deletingPathExtension().lastPathComponent)
        return [ASRSegment(startMs: 0, endMs: duration, text: "测试转写")]
    })
    let state = AppState(storeFactory: { store }, pendingTranscriptionRootURL: folder.appendingPathComponent("pending"),
                         resumePendingTranscriptions: false, recordingDependencies: dependencies, batteryStateOverride: { true })
    state.startLocalAIBatch(stage: .transcription, selectedIDs: ["first", "second"])
    #expect(state.showsBatteryConfirmation)
    #expect(await probe.calls.isEmpty)
    state.resolveBatteryConfirmation(continueRunning: true)
    for _ in 0..<100 where state.isLocalAIBatchRunning { try await Task.sleep(for: .milliseconds(20)) }
    #expect(await probe.calls == ["second", "first"])
    #expect(await probe.maximumConcurrentCalls == 1)
    #expect(state.pendingLocalAIMeetings(for: .transcription).isEmpty)
    #expect(state.pendingLocalAIMeetings(for: .organization).count == 2)
}

private actor BatchTranscriptionProbe {
    private(set) var calls: [String] = []
    private var running = 0
    private(set) var maximumConcurrentCalls = 0

    func record(_ meeting: String) async {
        calls.append(meeting)
        running += 1
        maximumConcurrentCalls = max(maximumConcurrentCalls, running)
        try? await Task.sleep(for: .milliseconds(20))
        running -= 1
    }
}
