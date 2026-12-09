@testable import AItingjiCore
import Foundation
import Network
import Testing
@testable import AItingjiApp

@MainActor
struct MeetingAIQueueTests {
    @Test func sixSlicesUseBothNodesAndPreserveTimeOffsets() async throws {
        let local = try QueueHTTPServer()
        let remote = try QueueHTTPServer()
        let fixture = try Fixture(serverURL: try await local.address(), supplementaryURL: try await remote.address(), sliceCount: 6)
        defer { local.stop(); remote.stop(); fixture.remove() }
        submit(["A"], in: fixture.app)
        try await eventually { local.pendingCount == 1 && remote.pendingCount == 1 }
        local.automaticReply = true
        remote.automaticReply = true
        remote.respondToAll()
        local.respondToAll()
        try await eventually { !fixture.app.meetingAIQueue.isActive }
        #expect(local.started.count + remote.started.count == 6)
        #expect(local.asrPeak == 1 && remote.asrPeak == 1)
        let segments = try #require(fixture.app.segmentsByMeeting["A"])
        #expect(segments.map(\.startMs) == (0..<6).map { $0 * 300_000 })
        #expect(segments.map(\.endMs) == (1...5).map { $0 * 300_000 } + [1_501_000])
    }

    @Test func twoMeetingsRunAndThirdQueuesAlongsideRecordingAndFourLLMJobs() async throws {
        let local = try QueueHTTPServer()
        let remote = try QueueHTTPServer()
        let fixture = try Fixture(serverURL: try await local.address(), supplementaryURL: try await remote.address())
        defer { local.stop(); remote.stop(); fixture.remove() }
        let app = fixture.app
        submit(["A", "B", "C"], in: app)
        for id in ["D", "E", "F", "G"] {
            app.selectMeeting(id)
            if id == "D" || id == "E" { app.startSelectedTranscriptCorrection() }
            else { app.generateSelectedMeetingMinutes() }
        }
        try await eventually { local.pendingCount == 5 && remote.pendingCount == 1 }
        #expect(app.meetingAIQueue.status(for: "A", stage: .transcription) == .running)
        #expect(app.meetingAIQueue.status(for: "B", stage: .transcription) == .running)
        #expect(app.meetingAIQueue.status(for: "C", stage: .transcription) == .queued(1))
        app.selectMeeting("R")
        app.startRecordingPreview()
        try await eventually { app.recordingStartupState == .recording }
        #expect(local.llmPeak == 4 && local.asrPeak == 1 && remote.asrPeak == 1)
        #expect(app.activeRecordingMeetingID == "R")
        app.stopRecordingPreview()
        local.automaticReply = true
        remote.automaticReply = true
        local.respondToAll()
        remote.respondToAll()
        try await eventually { !app.meetingAIQueue.isActive && !app.hasActiveRecordingWork }
        for id in ["A", "B", "C"] {
            #expect(app.meetingAIQueue.status(for: id, stage: .transcription) == .completed)
        }
    }

    @Test(arguments: ["offline", "500", "disconnect"])
    func supplementaryFailureCompletesLocallyAndCoolsDown(failure: String) async throws {
        let local = try QueueHTTPServer()
        let remote = try QueueHTTPServer()
        let remoteURL = try await remote.address()
        let fixture = try Fixture(serverURL: try await local.address(), supplementaryURL: remoteURL, sliceCount: 6)
        defer { local.stop(); remote.stop(); fixture.remove() }
        if failure == "offline" { remote.stop() }
        submit(["A"], in: fixture.app)
        try await eventually { local.pendingCount == 1 && (failure == "offline" || remote.pendingCount == 1) }
        if failure == "500" {
            remote.errorStatus = "500 Internal Server Error"
            remote.respondToAll()
        } else if failure == "disconnect" {
            remote.dropConnections()
        }
        local.automaticReply = true
        local.respondToAll()
        try await eventually { !fixture.app.meetingAIQueue.isActive }
        #expect(remote.started.count == (failure == "offline" ? 0 : 1))
        #expect(local.started.count == 6)
        #expect(fixture.app.meetingAIQueue.status(for: "A", stage: .transcription) == .completed)
    }

    @Test func slowTailIsTakenOverByLocalAndRemoteConnectionCloses() async throws {
        let local = try QueueHTTPServer()
        let remote = try QueueHTTPServer()
        let fixture = try Fixture(serverURL: try await local.address(), supplementaryURL: try await remote.address(),
                                  sliceCount: 2, hedgeDelay: .milliseconds(350))
        defer { local.stop(); remote.stop(); fixture.remove() }
        remote.observeDisconnects = true
        submit(["A"], in: fixture.app)
        try await eventually { local.pendingCount == 1 && remote.pendingCount == 1 }
        local.automaticReply = true
        local.respondToAll()
        try await eventually { !fixture.app.meetingAIQueue.isActive && remote.disconnected == 1 }
        #expect(local.started.count == 2 && remote.started.count == 1)
        #expect(fixture.app.segmentsByMeeting["A"]?.count == 2)
    }

    @Test func cancellationClosesBothRequestsAndPreservesTranscriptAndWAV() async throws {
        let local = try QueueHTTPServer()
        let remote = try QueueHTTPServer()
        let fixture = try Fixture(serverURL: try await local.address(), supplementaryURL: try await remote.address(), sliceCount: 2)
        defer { local.stop(); remote.stop(); fixture.remove() }
        local.observeDisconnects = true
        remote.observeDisconnects = true
        let url = fixture.root.appendingPathComponent("A.wav")
        let original = try Data(contentsOf: url)
        submit(["A"], in: fixture.app)
        try await eventually { local.pendingCount == 1 && remote.pendingCount == 1 }
        fixture.app.stopSelectedRecordingRetranscription()
        try await eventually { !fixture.app.meetingAIQueue.isActive && local.disconnected == 1 && remote.disconnected == 1 }
        #expect(fixture.app.segmentsByMeeting["A"]?.first?.rawText == "旧转写 A")
        #expect(try Data(contentsOf: url) == original)
    }

    private func submit(_ meetings: [String], in app: AppState) {
        for meeting in meetings {
            app.selectMeeting(meeting)
            app.retranscribeSelectedMeetingFromRecording()
        }
    }

    @Test func recordingTranscriptionAndFourMixedLLMJobsProceedTogether() async throws {
        let server = try QueueHTTPServer()
        let fixture = try Fixture(serverURL: try await server.address())
        defer { server.stop(); fixture.remove() }
        let app = fixture.app
        for id in ["A", "B", "C"] {
            app.selectMeeting(id)
            app.retranscribeSelectedMeetingFromRecording()
            app.retranscribeSelectedMeetingFromRecording()
        }
        #expect(app.meetingAIQueue.status(for: "A", stage: .transcription) == .running)
        #expect(app.meetingAIQueue.status(for: "B", stage: .transcription) == .queued(1))
        #expect(app.meetingAIQueue.status(for: "C", stage: .transcription) == .queued(2))
        app.selectMeeting("B")
        app.stopSelectedRecordingRetranscription()
        #expect(app.meetingAIQueue.status(for: "C", stage: .transcription) == .queued(1))

        for id in ["D", "E", "F", "G", "H"] {
            app.selectMeeting(id)
            if ["D", "E", "H"].contains(id) {
                app.startSelectedTranscriptCorrection()
                app.generateSelectedMeetingMinutes()
                #expect(!app.canGenerateSelectedMeetingMinutes)
                #expect(app.meetingAIQueue.stage(for: id) == .organization)
            } else {
                app.generateSelectedMeetingMinutes()
                app.startSelectedTranscriptCorrection()
                #expect(app.meetingAIQueue.stage(for: id) == .minutes)
            }
        }
        #expect(app.meetingAIQueue.status(for: "H", stage: .organization) == .queued(1))
        try await eventually { server.pendingCount == 5 }
        #expect(server.asrPeak == 1)
        #expect(server.llmPeak == 4)
        #expect(server.crossStagePeak == 5)
        #expect(server.started.filter { $0 == "organization" }.count == 2)
        #expect(server.started.filter { $0 == "minutes" }.count == 2)

        app.selectMeeting("R")
        app.startRecordingPreview()
        try await eventually { app.recordingStartupState == .recording }
        #expect(app.activeRecordingMeetingID == "R")
        #expect(server.pendingCount == 5)
        app.retranscribeSelectedMeetingFromRecording()
        app.startSelectedTranscriptCorrection()
        app.generateSelectedMeetingMinutes()
        #expect(app.meetingAIQueue.stage(for: "R") == nil)
        app.stopRecordingPreview()
        try await eventually { !app.hasActiveRecordingWork }
        #expect(app.meetingAIQueue.stage(for: "R") == nil)

        server.respondToAll()
        try await eventually { server.pendingCount == 2 }
        #expect(app.meetingAIQueue.status(for: "A", stage: .transcription) == .completed)
        #expect(app.meetingAIQueue.status(for: "C", stage: .transcription) == .running)
        #expect(app.meetingAIQueue.status(for: "H", stage: .organization) == .running)
        server.respondToAll()
        try await eventually { !app.meetingAIQueue.isActive }
        #expect(server.asrPeak == 1)
        #expect(server.llmPeak == 4)
        #expect(server.started.count == 7)
        #expect(app.meetingAIQueue.status(for: "B", stage: .transcription) == .idle)
        #expect(app.meetingAIQueue.status(for: "C", stage: .transcription) == .completed)
        #expect(app.meetingAIQueue.status(for: "H", stage: .organization) == .completed)
        #expect(app.meetingMinutesArtifacts["F"] != nil)
        #expect(app.meetingMinutesArtifacts["G"] != nil)
        #expect(app.segmentsByMeeting["B"]?.first?.rawText == "旧转写 B")
        print("Mock HTTP peak ASR=\(server.asrPeak), LLM=\(server.llmPeak), total=\(server.crossStagePeak); arrivals=\(server.started)")
    }

    @Test func confirmationKeepsMeetingIdentityAndCancelOrFailurePreservesExistingData() async throws {
        let server = try QueueHTTPServer()
        let fixture = try Fixture(serverURL: try await server.address(), battery: true)
        defer { server.stop(); fixture.remove() }
        let app = fixture.app
        app.selectMeeting("D")
        app.generateSelectedMeetingMinutes()
        app.selectMeeting("E")
        app.startSelectedTranscriptCorrection()
        app.selectMeeting("F")
        app.resolveBatteryConfirmation(continueRunning: true)
        #expect(app.meetingAIQueue.stage(for: "D") == .minutes)
        #expect(app.meetingAIQueue.stage(for: "F") == nil)
        app.resolveBatteryConfirmation(continueRunning: true)
        #expect(app.meetingAIQueue.stage(for: "E") == .organization)
        server.automaticReply = true
        server.respondToAll()
        try await eventually { !app.meetingAIQueue.isActive }
        let originalMinutes = try #require(app.meetingMinutesArtifacts["D"])
        app.selectMeeting("E")
        let savedOrganization = app.selectedOrganizedMarkdown
        let originalOrganization = try #require(savedOrganization)
        server.automaticReply = false

        app.selectMeeting("A")
        app.retranscribeSelectedMeetingFromRecording()
        app.resolveBatteryConfirmation(continueRunning: true)
        app.selectMeeting("C")
        app.retranscribeSelectedMeetingFromRecording()
        app.resolveBatteryConfirmation(continueRunning: true)
        try await eventually { server.pendingCount == 1 }
        app.selectMeeting("A")
        app.stopSelectedRecordingRetranscription()
        #expect(app.meetingAIQueue.status(for: "A", stage: .transcription) == .cancelling)
        try await eventually { server.pendingCount == 2 }
        server.respondToAll()
        try await eventually { !app.meetingAIQueue.isActive }
        #expect(app.segmentsByMeeting["A"]?.first?.rawText == "旧转写 A")
        #expect(app.meetingAIQueue.status(for: "C", stage: .transcription) == .completed)

        app.selectMeeting("D")
        app.generateSelectedMeetingMinutes()
        app.resolveBatteryConfirmation(continueRunning: true)
        try await eventually { server.pendingCount == 1 }
        app.cancelSelectedMeetingMinutes()
        await app.waitForMeetingMinutesGeneration(meetingID: "D")
        server.respondToAll()
        #expect(app.meetingMinutesArtifacts["D"] == originalMinutes)

        server.automaticReply = true
        server.failRequests = true
        app.selectMeeting("D")
        app.generateSelectedMeetingMinutes()
        app.resolveBatteryConfirmation(continueRunning: true)
        app.selectMeeting("E")
        app.startSelectedTranscriptCorrection()
        app.resolveBatteryConfirmation(continueRunning: true)
        try await eventually { !app.meetingAIQueue.isActive }
        #expect(app.meetingMinutesArtifacts["D"] == originalMinutes)
        #expect(app.selectedOrganizedMarkdown == originalOrganization)
        #expect(app.meetingAIQueue.status(for: "E", stage: .organization) != .completed)
        let minutes = MeetingMinutesGenerator(storageDirectory: fixture.root.appendingPathComponent("minutes"))
        #expect(try minutes.load(meetingID: "D")?.document == originalMinutes.document)
        #expect(app.segmentsByMeeting["A"]?.first?.rawText == "旧转写 A")
    }
}

@MainActor
private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw QueueTestFailure.timedOut
}

private enum QueueTestFailure: Error { case timedOut }

@MainActor
private struct Fixture {
    let root: URL
    let app: AppState

    init(serverURL: String, battery: Bool = false, supplementaryURL: String? = nil,
         sliceCount: Int = 1, hedgeDelay: Duration = .seconds(12)) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try AppPersistenceStore(path: root.appendingPathComponent("temp.sqlite").path)
        for (type, model) in [(ModelSourceType.asr, "asr-test"), (.agent, "qwen-test")] {
            try store.upsertModelSource(ModelSource(id: model, type: type, name: model, baseURL: serverURL,
                                                    selectedModel: model, isDefault: true))
        }
        if supplementaryURL != nil {
            var supplementary = SupplementaryASR.configuredSource()
            supplementary.enabled = true
            supplementary.baseURL = "https://asr.example.test/v1"
            supplementary.apiKey = UUID().uuidString
            try store.upsertModelSource(supplementary)
        }
        for id in ["A", "B", "C", "D", "E", "F", "G", "H", "R"] {
            let wav = root.appendingPathComponent("\(id).wav")
            if id == "A" && sliceCount > 1 {
                let frames = ((sliceCount - 1) * 300 + 1) * 800
                try WAVEncoder.wrapPCM16Mono(Data(repeating: 0x0c, count: frames * 2), sampleRate: 800).write(to: wav)
            } else {
                try WAVEncoder.wrapPCM16Mono(Data(repeating: 0x0c, count: 32_000), sampleRate: 16_000).write(to: wav)
            }
            try store.upsertMeeting(Meeting(id: id, title: id, status: id == "R" ? .draft : .done,
                                            createdAt: .now, audioFilePath: id == "R" ? nil : wav.path))
            if id != "R" {
                try store.upsertSegment(TranscriptSegment(id: "segment-\(id)", meetingID: id,
                    startMs: 0, endMs: 1_000, speakerLabel: "发言人", rawText: "旧转写 \(id)"))
            }
        }
        let resolver: (@Sendable (ModelSource) async throws -> ModelSource)?
        if let supplementaryURL {
            resolver = { source in
                var resolved = source
                resolved.baseURL = supplementaryURL
                return resolved
            }
        } else {
            resolver = nil
        }
        app = AppState(
            storeFactory: { store }, pendingTranscriptionRootURL: root.appendingPathComponent("pending"),
            resumePendingTranscriptions: false,
            meetingMinutesGenerator: MeetingMinutesGenerator(storageDirectory: root.appendingPathComponent("minutes")),
            debugLogStore: AppDebugLogStore(fileURL: root.appendingPathComponent("events.jsonl")),
            recordingDependencies: RecordingDependencies(
                makeCapture: { _ in QueueTestCapture() },
                permissions: { CapturePermissionSnapshot(microphone: .authorized, screenRecording: .authorized) },
                resolveSupplementaryASR: resolver, asrHedgeDelay: hedgeDelay,
                audioRootURL: root.appendingPathComponent("audio")
            ),
            batteryStateOverride: { battery }
        )
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@MainActor
private final class QueueHTTPServer {
    private struct Request {
        let connection: NWConnection
        let kind: String
        let ids: [String]
    }

    private let listener: NWListener
    private var ready = false
    private var pending: [Request] = []
    private(set) var started: [String] = []
    private(set) var asrPeak = 0
    private(set) var llmPeak = 0
    private(set) var crossStagePeak = 0
    var pendingCount: Int { pending.count }
    var automaticReply = false
    var failRequests = false
    var errorStatus: String?
    var observeDisconnects = false
    private(set) var disconnected = 0

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { Task { @MainActor in self?.ready = true } }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: .global())
            Self.receive(connection, buffer: Data()) { kind, ids in
                Task { @MainActor in
                    self.accept(Request(connection: connection, kind: kind, ids: ids))
                }
            }
        }
        listener.start(queue: .global())
    }

    func address() async throws -> String {
        try await eventually { ready && listener.port != nil }
        return "http://127.0.0.1:\(try #require(listener.port).rawValue)/v1"
    }

    func stop() {
        for request in pending { request.connection.cancel() }
        listener.cancel()
    }

    func respondToAll() {
        let requests = pending
        pending.removeAll()
        for request in requests { respond(request) }
    }

    func dropConnections() {
        let requests = pending
        pending.removeAll()
        for request in requests { request.connection.cancel() }
    }

    private func accept(_ request: Request) {
        pending.append(request)
        if observeDisconnects {
            request.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, complete, error in
                guard complete || error != nil else { return }
                Task { @MainActor in self?.disconnected += 1 }
            }
        }
        started.append(request.kind)
        let asr = pending.count { $0.kind == "asr" }
        asrPeak = max(asrPeak, asr)
        llmPeak = max(llmPeak, pendingCount - asr)
        crossStagePeak = max(crossStagePeak, pendingCount)
        if automaticReply { respondToAll() }
    }

    private func respond(_ request: Request) {
        let content: String
        switch request.kind {
        case "asr":
            content = #"{"text":"新的转写内容"}"#
        case "organization":
            let segments = request.ids.map { ["id": $0, "changes": []] as [String: Any] }
            content = String(decoding: try! JSONSerialization.data(withJSONObject: [
                "segments": segments, "topic": "测试议题", "paragraphStarts": []
            ]), as: UTF8.self)
        default:
            content = #"{"meeting_title":"并发生成测试","subtitle":"并发测试","summary":"记录会议进度。","conclusions":[],"actions":[],"risks":[],"milestones":[],"archive_items":[]}"#
        }
        let body = request.kind == "asr" ? Data(content.utf8) : (try! JSONSerialization.data(
            withJSONObject: ["choices": [["message": ["content": content]]]]
        ))
        let status = errorStatus ?? (failRequests ? "503 Service Unavailable" : "200 OK")
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        request.connection.send(content: response, completion: .contentProcessed { _ in request.connection.cancel() })
    }

    private nonisolated static func receive(
        _ connection: NWConnection, buffer: Data, gotRequest: @escaping @Sendable (String, [String]) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let boundary = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headers = String(decoding: accumulated[..<boundary.lowerBound], as: UTF8.self)
                let length = headers.components(separatedBy: "\r\n").lazy
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                if accumulated.count - boundary.upperBound >= length {
                    let body = String(decoding: accumulated[boundary.upperBound...], as: UTF8.self)
                    let kind = headers.hasPrefix("POST /v1/audio/transcriptions") ? "asr"
                        : (body.contains("paragraphStarts") ? "organization" : "minutes")
                    let request = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
                    let messages = request?["messages"] as? [[String: Any]]
                    let parts = messages?.last?["content"] as? [[String: Any]]
                    let user = parts?.first?["text"] as? String ?? ""
                    let input = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any]
                    let segments = input?["segments"] as? [[String: Any]]
                    gotRequest(kind, segments?.compactMap { $0["id"] as? String } ?? [])
                    return
                }
            }
            if complete || error != nil { connection.cancel(); return }
            receive(connection, buffer: accumulated, gotRequest: gotRequest)
        }
    }
}

private final class QueueTestCapture: AudioCaptureSession, @unchecked Sendable {
    let source: CaptureSource = .microphone
    private let lock = NSLock()
    private var running = false
    var isRunning: Bool { lock.withLock { running } }
    func start(callbacks: AudioCaptureCallbacks) async throws {
        lock.withLock { running = true }
        let chunk = AudioChunk(sequence: 1, startMs: 0, endMs: 1_000,
            samples: Array(repeating: 0.1, count: 16_000),
            format: AudioFormatDescription(sampleRate: 16_000, channels: 1))
        callbacks.onChunk(chunk)
        callbacks.onTrackChunk(.microphone, chunk)
    }
    func stop() async { lock.withLock { running = false } }
}
