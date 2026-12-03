import AItingjiCore
import AppKit
import CryptoKit
import Foundation
import Observation
import UniformTypeIdentifiers

private struct FinalDiarizationSetupError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

private enum AppStatePersistenceError: LocalizedError {
    case unavailable

    var errorDescription: String? { "本地数据库不可用" }
}

private struct AudioImportPipelineFailure: LocalizedError {
    var stage: AudioImportStage
    var message: String
    var errorDescription: String? { message }
}

private struct StandardMinutesGenerationFailure: LocalizedError, Sendable {
    let attempts: Int
    let reason: String

    var errorDescription: String? {
        "连续 \(attempts) 次未生成标准会议纪要：\(reason)"
    }
}

struct WorkbenchMeetingParticipantSnapshot: Equatable, Sendable {
    let meetingID: Meeting.ID
    let personIDs: [VoiceprintPerson.ID]
    let names: [String]
    let unmatchedNames: [String]

    var hasUnmatchedParticipants: Bool { !unmatchedNames.isEmpty }
}

enum RecordingStartupError: LocalizedError {
    case asrWarmup(String)

    var errorDescription: String? {
        switch self {
        case .asrWarmup(let detail):
            return RecordingStartupFailureMessage.asrWarmup(detail)
        }
    }
}

@MainActor
@Observable
final class AppState {
    static let meetingPageSize = 30
    private static let standardMinutesGenerationAttempts = 3
    private var store: AppPersistenceStore?
    @ObservationIgnored private var handoffChangeObserver: HandoffChangeObserver?
    private let modelTester = ModelSourceTester(loader: URLSessionDataLoader())
    private let meetingMinutesGenerator: MeetingMinutesGenerator
    private let zentaoMCPClient: ZentaoMCPClient
    private let zentaoMCPConfigurationResolver: ClaudeCodeMCPConfigurationResolver
    private let debugLogStore: AppDebugLogStore
    private let permissionService = PermissionService()
    @ObservationIgnored private let recordingDependencies: RecordingDependencies
    private(set) var audioImportJobsByMeeting: [Meeting.ID: AudioImportJob] = [:]
    private(set) var audioImportProgressByMeeting: [Meeting.ID: AudioImportMergeProgress] = [:]
    private(set) var audioImportErrorsByMeeting: [Meeting.ID: String] = [:]
    @ObservationIgnored private var audioImportTasks: [Meeting.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var audioImportRunIDs: [Meeting.ID: UUID] = [:]
    @ObservationIgnored private var audioImportWorkerTasks: [Meeting.ID: Task<AudioImportMergeResult, Error>] = [:]
    private var activeCapture: AudioCaptureSession?
    private(set) var activeRecordingMeetingID: Meeting.ID?
    private var liveChunkAccumulator = AudioChunkAccumulator(targetDurationMs: 10_000)
    private var liveRecordingOffsetMs = 0
    @ObservationIgnored private var captureCallbackBuffer = CaptureCallbackBuffer()
    @ObservationIgnored private var recordingStartupTask: Task<Void, Never>?
    private var activeCaptureID: UUID?
    private var isResumingCapture = false
    @ObservationIgnored private var pendingTranscriptionQueue: PendingTranscriptionQueue?
    private var pendingTranscriptionWorkers: [Meeting.ID: Task<Void, Never>] = [:]
    private var pendingTranscriptionWriteCounts: [Meeting.ID: Int] = [:]
    private var unresolvedTranscriptionCounts: [Meeting.ID: Int] = [:]
    private var isStoppingCapture = false
    private var isCaptureTransitionInFlight = false
    private var postprocessingTasks: [Meeting.ID: Task<Void, Never>] = [:]
    private var recordingFinalizationTasks: [Meeting.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var meetingMinutesGenerationTasks: [Meeting.ID: Task<Void, Never>] = [:]
    private var pendingPostprocessRecoveryMeetingIDs: Set<Meeting.ID> = []
    private(set) var postprocessingMeetingIDs: Set<Meeting.ID> = []
    private(set) var recentlyCompletedMeetingIDs: Set<Meeting.ID> = []
    private var recordingRetranscriptionTask: Task<Void, Never>?
    private(set) var recordingRetranscriptionMeetingID: Meeting.ID?
    var isPostprocessingSelectedMeeting: Bool {
        selectedMeetingID.map(isMeetingMinutesActive) ?? false
    }
    var isRecordingRetranscriptionSelectedMeeting: Bool {
        recordingRetranscriptionMeetingID == selectedMeetingID
    }
    var isPersistenceAvailable: Bool {
        store != nil
    }
    var isCaptureTransitioning: Bool {
        isCaptureTransitionInFlight || isStoppingCapture
    }
    private var meetingAudioWriters: MeetingAudioTrackWriters?
    private var pausedCaptureSource: CaptureSource?
    var meetings: [Meeting]
    var visibleMeetings: [Meeting]
    var visibleMeetingLimit = AppState.meetingPageSize
    var selectedMeetingID: Meeting.ID?
    var selectedCaptureSource: CaptureSource = .microphone
    var microphoneDevices: [MicrophoneDeviceDescriptor] = []
    var selectedMicrophoneDeviceID = ""
    var segmentsByMeeting: [Meeting.ID: [TranscriptSegment]]
    var notesByMeeting: [Meeting.ID: [MeetingNote]]
    var noteImagesByMeeting: [Meeting.ID: [MeetingNoteImage]]
    var modelSources: [ModelSource]
    var people: [VoiceprintPerson]
    var workbenchCalendarPeople: [VoiceprintPerson] {
        people.filter { $0.isActive && $0.isCalendarVisible }
    }
    var terminologyEntries: [TerminologyEntry]
    var voiceprintSamples: [VoiceprintSample]
    var diarizationRunsByMeeting: [Meeting.ID: [DiarizationRun]]
    var diarizationMappingsByMeeting: [Meeting.ID: [DiarizationSpeakerMapping]]
    var diarizationSpeakerPreset: DiarizationSpeakerPreset
    var postprocessPrompt: String
    var meetingMinutesPrompt: String
    var knowledgeBaseConfiguration: DifyKnowledgeBaseConfiguration
    var currentUserPersonID: VoiceprintPerson.ID?
    var zentaoConfiguration = ZentaoConfiguration()
    var dingTalk = DingTalkIntegration()
    var workItems: [WorkItem] {
        didSet { refreshWorkItemOrigins() }
    }
    private(set) var workItemSyncErrorsByMeeting: [Meeting.ID: String] = [:]
    private(set) var workItemOriginsByID: [WorkItem.ID: [WorkItemOrigin]] = [:]
    var workItemFilter = WorkItemFilter()
    var workbenchLaneMode: WorkbenchLaneMode = .people
    var permissionSnapshot = CapturePermissionSnapshot()
    var exportPreview = ""
    var transcriptExportVersion: TranscriptExportVersion = .corrected
    private(set) var meetingMinutesArtifacts: [Meeting.ID: MeetingMinutesArtifact] = [:]
    private(set) var generatingMeetingMinutesIDs: Set<Meeting.ID> = []
    private(set) var debugLogEntries: [AppDebugLogEntry] = []
    private var debugPersistedMeetingsByID: [Meeting.ID: Meeting] = [:]
    private(set) var followUpsByMeeting: [Meeting.ID: [ZentaoFollowUpTodo]] = [:]
    private(set) var followUpMatchingMeetingIDs: Set<Meeting.ID> = []
    private(set) var followUpErrorsByMeeting: [Meeting.ID: String] = [:]
    private(set) var followUpDiagnosticsByMeeting: [Meeting.ID: ClaudeCodeDiagnostic] = [:]
    private(set) var followUpConfigurationSourcesByMeeting: [Meeting.ID: ClaudeCodeMCPConfigurationSource] = [:]
    private(set) var zentaoMCPTestRunning = false
    private(set) var zentaoMCPTestMessage = ""
    private(set) var zentaoMCPTestDiagnostic: ClaudeCodeDiagnostic?
    var statusMessage = "正在加载本地数据。"
    var libraryStatusMessage = ""
    var recordingStartupState: RecordingStartupState = .idle
    var recordingStartupError: String?
    var canSwitchFailedStartToMicrophone = false
    var inputLevel: Double = 0
    private(set) var recordingElapsedMs = 0

    var hasActiveMeetingWork: Bool {
        hasActiveRecording || isCaptureTransitioning || hasActiveAudioImport
            || !postprocessingMeetingIDs.isEmpty || !generatingMeetingMinutesIDs.isEmpty
            || recordingRetranscriptionTask != nil
    }

    func uninstallApplication(includingData: Bool) throws {
        guard !hasActiveMeetingWork else {
            throw AppDataRemovalError.message("请先完成录音、导入和会议整理，再卸载。")
        }
        let application = Bundle.main.bundleURL
        guard application.pathExtension == "app" else {
            throw AppDataRemovalError.message("当前运行的不是应用包，请在访达中卸载。")
        }
        let data = ApplicationDataDirectory.rootURL
        var trashedApplication: NSURL?
        try FileManager.default.trashItem(at: application, resultingItemURL: &trashedApplication)
        if includingData {
            store?.close()
            do {
                if FileManager.default.fileExists(atPath: data.path) {
                    try FileManager.default.trashItem(at: data, resultingItemURL: nil)
                }
            } catch {
                var failures = ["会议资料未移除：\(error.localizedDescription)。"]
                if let trashedApplication {
                    do { try FileManager.default.moveItem(at: trashedApplication as URL, to: application) }
                    catch { failures.append("应用恢复失败：\(error.localizedDescription)，应用仍在废纸篓。") }
                }
                do { store = try AppPersistenceStore() }
                catch {
                    store = nil
                    failures.append("资料连接恢复失败：\(error.localizedDescription)，请重新打开应用。")
                }
                throw AppDataRemovalError.message(failures.joined(separator: "\n"))
            }
        }
        NSApplication.shared.terminate(nil)
    }

    var recordingShortcutMessage = "正在注册录音快捷键…"
    @ObservationIgnored var retryRecordingShortcut: (() -> Void)?
    var requestedMeetingID: Meeting.ID?
    var activeRecordingID: Meeting.ID? { activeRecordingMeetingID }
    var activeRecordingTitle: String? {
        activeRecordingMeetingID.flatMap { id in meetings.first(where: { $0.id == id })?.title }
    }

    func toggleGlobalRecording() {
        guard !isCaptureTransitioning else { return }
        if hasActiveRecording {
            stopRecordingPreview()
            return
        }
        if selectedMeeting?.status != .draft || selectedMeeting?.isArchived == true {
            guard createMeeting() != nil else { return }
        }
        requestedMeetingID = selectedMeetingID
        startRecordingPreview()
    }

    func stopRecordingForApplicationExit() async {
        while isCaptureTransitioning { try? await Task.sleep(for: .milliseconds(30)) }
        if hasActiveRecording { stopRecordingPreview() }
        while isCaptureTransitioning || hasActiveRecording { try? await Task.sleep(for: .milliseconds(30)) }
    }

    var shouldShowSelectedMeetingRecordingTimer: Bool {
        activeRecordingMeetingID == selectedMeetingID
            && (recordingStartupState == .starting
                || recordingStartupState == .recording
                || recordingStartupState == .paused)
    }

    var hasActiveRecording: Bool {
        activeRecordingMeetingID != nil
    }

    func isMeetingRecording(_ meetingID: Meeting.ID) -> Bool {
        activeRecordingMeetingID == meetingID
            && (recordingStartupState == .starting
                || recordingStartupState == .recording
                || recordingStartupState == .paused)
    }

    func isMeetingPostprocessing(_ meetingID: Meeting.ID) -> Bool {
        postprocessingMeetingIDs.contains(meetingID)
    }

    func isMeetingMinutesActive(_ meetingID: Meeting.ID) -> Bool {
        postprocessingMeetingIDs.contains(meetingID)
            || generatingMeetingMinutesIDs.contains(meetingID)
    }

    func isMeetingAudioImporting(_ meetingID: Meeting.ID) -> Bool {
        isAudioImportActive(meetingID)
    }

    var hasActiveAudioImport: Bool {
        !audioImportTasks.isEmpty
            || audioImportJobsByMeeting.values.contains { $0.stage != .failed && $0.stage != .completed }
    }

    func isMeetingProtectedFromMutation(_ meetingID: Meeting.ID) -> Bool {
        activeRecordingMeetingID == meetingID
            || isMeetingMinutesActive(meetingID)
            || isAudioImportActive(meetingID)
    }

    func isMeetingContentLocked(_ meetingID: Meeting.ID) -> Bool {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else {
            return true
        }
        return meeting.isArchived
            || isMeetingMinutesActive(meetingID)
            || isAudioImportActive(meetingID)
    }

    private func isAudioImportActive(_ meetingID: Meeting.ID) -> Bool {
        audioImportTasks[meetingID] != nil
            || audioImportJobsByMeeting[meetingID].map { $0.stage != .failed && $0.stage != .completed } == true
    }

    func canImportAudio(meetingID: Meeting.ID) -> Bool {
        audioImportAvailabilityMessage(meetingID: meetingID) == nil
    }

    func audioImportAvailabilityMessage(meetingID: Meeting.ID) -> String? {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return "找不到当前会议。" }
        let retryingPreparation = audioImportJobsByMeeting[meetingID].map { $0.stage == .failed && $0.failedStage == .preparing } == true
        guard (meeting.status == .draft || (retryingPreparation && meeting.status == .failed)), !meeting.isArchived else { return "音频导入只能用于尚未开始且未归档的会议。" }
        guard meeting.audioFilePath == nil, segmentsByMeeting[meetingID, default: []].isEmpty else { return "当前会议已有音频或转写内容。" }
        guard !hasActiveRecordingWork else { return "请先停止当前录音，再导入音频。" }
        guard !hasActiveAudioImport else { return "另一场会议正在导入音频。" }
        guard store?.availability == .available else { return "本地数据库不可用，暂时不能导入。" }
        guard let asr = defaultModelSource(type: .asr), modelSourceCanBeCalled(asr) else { return "请先配置可用的 ASR 模型。" }
        guard let agent = defaultModelSource(type: .agent), modelSourceCanBeCalled(agent) else { return "请先配置可用的纪要模型。" }
        return nil
    }

    @discardableResult
    func startAudioImport(meetingID: Meeting.ID, orderedURLs: [URL], meetingStartDate: Date? = nil) -> Bool {
        guard canImportAudio(meetingID: meetingID), !orderedURLs.isEmpty else {
            statusMessage = "当前会议或模型配置不满足音频导入条件。"
            return false
        }
        do {
            let now = recordingDependencies.audioImportClock()
            let parts = try orderedURLs.enumerated().map { index, url in
                let bookmark = try recordingDependencies.makeAudioBookmark?(url)
                    ?? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                return AudioImportPart(sequence: index, displayName: url.lastPathComponent, durationMs: 0, sourceBookmark: bookmark)
            }
            guard let store, let index = meetings.firstIndex(where: { $0.id == meetingID }) else { return false }
            let original = meetings[index]
            var processing = original; processing.status = .processing
            if let meetingStartDate { processing.startedAt = meetingStartDate }
            let job = AudioImportJob(meetingID: meetingID, parts: parts, stage: .preparing, createdAt: now, updatedAt: now)
            try store.withTransaction {
                try store.upsertMeeting(processing)
                try store.saveAudioImportJob(job)
            }
            meetings[index] = processing
            audioImportJobsByMeeting[meetingID] = job
            launchAudioImport(meetingID: meetingID)
            return true
        } catch {
            statusMessage = "音频导入未能启动：\(error.localizedDescription)"
            return false
        }
    }

    func retryAudioImport(meetingID: Meeting.ID, orderedURLs: [URL]? = nil, meetingStartDate: Date? = nil) -> Bool {
        guard var job = audioImportJobsByMeeting[meetingID], job.stage == .failed,
              let store, store.availability == .available,
              let meeting = meetings.first(where: { $0.id == meetingID }), !meeting.isArchived,
              !hasActiveRecordingWork, audioImportTasks[meetingID] == nil,
              !audioImportJobsByMeeting.contains(where: { $0.key != meetingID && $0.value.stage != .failed && $0.value.stage != .completed }),
              defaultModelSource(type: .asr).map(modelSourceCanBeCalled) == true,
              defaultModelSource(type: .agent).map(modelSourceCanBeCalled) == true else { return false }
        do {
            if let orderedURLs {
                job.parts = try orderedURLs.enumerated().map { index, url in
                    let bookmark = try recordingDependencies.makeAudioBookmark?(url)
                        ?? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                    return AudioImportPart(sequence: index, displayName: url.lastPathComponent, durationMs: 0, sourceBookmark: bookmark)
                }
            }
            job.stage = job.failedStage.flatMap { $0 == .failed ? nil : $0 } ?? .preparing
            job.failedStage = nil; job.errorMessage = nil
            let shouldRestartTranscription = job.stage == .transcribing
            if shouldRestartTranscription { job.nextChunkIndex = 0; job.warningMessage = nil }
            job.updatedAt = recordingDependencies.audioImportClock()
            var processingMeeting = meeting; processingMeeting.status = .processing
            if let meetingStartDate { processingMeeting.startedAt = meetingStartDate }
            try store.withTransaction {
                if shouldRestartTranscription { try store.deleteAudioImportSegments(meetingID: meetingID) }
                try store.upsertMeeting(processingMeeting)
                try store.saveAudioImportJob(job)
            }
            if let index = meetings.firstIndex(where: { $0.id == meetingID }) { meetings[index] = processingMeeting }
            if shouldRestartTranscription {
                let prefix = "audio_import_\(meetingID)_"
                segmentsByMeeting[meetingID, default: []].removeAll { $0.id.hasPrefix(prefix) }
            }
            audioImportJobsByMeeting[meetingID] = job
            launchAudioImport(meetingID: meetingID)
            return true
        } catch { statusMessage = "无法重试音频导入：\(error.localizedDescription)"; return false }
    }

    func cancelAudioImport(meetingID: Meeting.ID) {
        guard audioImportTasks[meetingID] != nil else { return }
        audioImportTasks[meetingID]?.cancel()
        if var job = audioImportJobsByMeeting[meetingID] {
            job.failedStage = job.stage; job.stage = .failed; job.errorMessage = "用户已取消导入"; job.updatedAt = recordingDependencies.audioImportClock()
            persistAudioImport(job, meetingStatus: .failed)
        }
    }

    func waitForAudioImport(meetingID: Meeting.ID) async {
        if audioImportTasks[meetingID] == nil,
           audioImportJobsByMeeting[meetingID].map({ $0.stage != .failed && $0.stage != .completed }) == true {
            for _ in 0..<100 where audioImportTasks[meetingID] == nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await audioImportTasks[meetingID]?.value
    }

    private func modelSourceCanBeCalled(_ source: ModelSource) -> Bool {
        source.enabled && !source.baseURL.isEmpty && (source.baseURL.hasPrefix("mock://") || !source.baseURL.contains("example.com"))
    }

    private func launchAudioImport(meetingID: Meeting.ID) {
        guard audioImportTasks[meetingID] == nil else { return }
        let runID = UUID(); audioImportRunIDs[meetingID] = runID
        audioImportTasks[meetingID] = Task { [weak self] in
            guard let self else { return }
            await self.runAudioImport(meetingID: meetingID, runID: runID)
            if self.audioImportRunIDs[meetingID] == runID { self.audioImportTasks[meetingID] = nil }
        }
    }

    private func resumeAudioImportsIfNeeded() async {
        for job in audioImportJobsByMeeting.values where job.stage != .completed && job.stage != .failed {
            guard let meeting = meetings.first(where: { $0.id == job.meetingID }), !meeting.isArchived else { continue }
            launchAudioImport(meetingID: job.meetingID)
        }
    }

    private func runAudioImport(meetingID: Meeting.ID, runID: UUID) async {
        guard let store else { return }
        do {
            guard var job = audioImportJobsByMeeting[meetingID], let meetingIndex = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
            if job.stage == .preparing {
                let (urls, refreshedParts) = try resolveAudioParts(job.parts)
                if refreshedParts != job.parts {
                    job.parts = refreshedParts; job.updatedAt = recordingDependencies.audioImportClock()
                    try store.saveAudioImportJob(job); audioImportJobsByMeeting[meetingID] = job
                }
                let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
                defer { accessed.forEach { $0.stopAccessingSecurityScopedResource() } }
                let destination = meetingAudioDirectoryURL(meetingID: meetingID).appendingPathComponent("imported.wav")
                let merger = recordingDependencies.audioImportMerger
                let progressHandler: @Sendable (AudioImportMergeProgress) -> Void = { [weak self] value in
                    Task { @MainActor [weak self] in
                        guard let self, self.audioImportRunIDs[meetingID] == runID else { return }
                        guard self.audioImportJobsByMeeting[meetingID]?.stage != .failed else { return }
                        self.audioImportProgressByMeeting[meetingID] = value
                    }
                }
                let worker = Task.detached(priority: .userInitiated) {
                    try merger.merge(urls, to: destination, progress: progressHandler)
                }
                audioImportWorkerTasks[meetingID] = worker
                let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                audioImportWorkerTasks[meetingID] = nil
                try Task.checkCancellation()
                var updatedMeeting = meetings[meetingIndex]; updatedMeeting.audioFilePath = result.canonicalURL.path
                updatedMeeting.captureSource = .imported; updatedMeeting.startedAt = updatedMeeting.startedAt ?? recordingDependencies.audioImportClock()
                updatedMeeting.endedAt = updatedMeeting.startedAt?.addingTimeInterval(Double(result.totalDurationMs) / 1_000)
                job.parts = zip(job.parts, result.clipDurationsMs).map { part, duration in
                    AudioImportPart(sequence: part.sequence, displayName: part.displayName, durationMs: duration)
                }
                job.stage = .transcribing; job.updatedAt = recordingDependencies.audioImportClock()
                try store.withTransaction { try store.upsertMeeting(updatedMeeting); try store.saveAudioImportJob(job) }
                meetings[meetingIndex] = updatedMeeting; audioImportJobsByMeeting[meetingID] = job
            }
            if job.stage == .transcribing { try await transcribeImportedAudio(meetingID: meetingID, job: &job, runID: runID) }
            guard isCurrentAudioImport(meetingID, runID), !meetings.first(where: { $0.id == meetingID })!.isArchived else { throw CancellationError() }
            if job.stage == .speakerProcessing {
                var speakerFailed = false
                if let process = recordingDependencies.processAudioImportSpeakers {
                    do {
                        let succeeded = try await process(meetingID)
                        if !succeeded {
                            speakerFailed = true
                            job.warningMessage = [job.warningMessage, "说话人处理未完成，已跳过"].compactMap{$0}.joined(separator: "；")
                        }
                    }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        speakerFailed = true
                        job.warningMessage = [job.warningMessage, "说话人处理失败：\(error.localizedDescription)"].compactMap{$0}.joined(separator: "；")
                    }
                } else {
                    if defaultModelSource(type: .voiceprint) == nil {
                        speakerFailed = true
                        job.warningMessage = [job.warningMessage, "未配置声纹模型，已跳过说话人处理"].compactMap{$0}.joined(separator: "；")
                    } else {
                        await runFinalSpeakerProcessing(meetingID: meetingID)
                        if meetings.first(where: { $0.id == meetingID })?.diarizationStatus == .failed {
                            speakerFailed = true
                            job.warningMessage = [job.warningMessage, "说话人处理失败，已继续生成纪要"].compactMap{$0}.joined(separator: "；")
                        }
                    }
                }
                guard !Task.isCancelled, !meetings.first(where: { $0.id == meetingID })!.isArchived else { throw CancellationError() }
                var meeting = meetings[meetingIndex]; if speakerFailed { meeting.diarizationStatus = .failed }
                job.stage = .generatingMinutes; job.updatedAt = recordingDependencies.audioImportClock()
                try commitAudioStage(meeting: meeting, job: job)
            }
            if job.stage == .generatingMinutes {
                let existingArtifact = meetingMinutesArtifacts[meetingID]
                let hasValidMinutes = existingArtifact.map { $0.document.meetingID == meetingID && !$0.markdown.isEmpty } ?? false
                let succeeded: Bool
                if hasValidMinutes { succeeded = true }
                else { succeeded = await runPostprocess(meetingID: meetingID) }
                try Task.checkCancellation()
                guard isCurrentAudioImport(meetingID, runID) else { return }
                if succeeded {
                    job.stage = .completed; job.failedStage = nil; job.updatedAt = recordingDependencies.audioImportClock()
                    try commitAudioStage(meeting: meetings[meetingIndex], job: job)
                } else { throw AudioImportPipelineFailure(stage: .generatingMinutes, message: "会议纪要生成失败") }
            }
        } catch is CancellationError {
            // 用户取消时 cancelAudioImport 已经持久化 failed；重启恢复不会再次启动。
            audioImportWorkerTasks[meetingID] = nil
        } catch {
            audioImportWorkerTasks[meetingID] = nil
            guard isCurrentAudioImport(meetingID, runID) else { return }
            if var job = audioImportJobsByMeeting[meetingID] {
                job.failedStage = job.stage; job.stage = .failed; job.errorMessage = error.localizedDescription; job.updatedAt = recordingDependencies.audioImportClock()
                persistAudioImport(job, meetingStatus: .failed)
            }
        }
    }

    private func transcribeImportedAudio(meetingID: Meeting.ID, job: inout AudioImportJob, runID: UUID) async throws {
        guard let path = meetings.first(where: { $0.id == meetingID })?.audioFilePath,
              let source = defaultModelSource(type: .asr), modelSourceCanBeCalled(source) else { throw AudioImportPipelineFailure(stage: .transcribing, message: "ASR 模型不可用") }
        let url = URL(fileURLWithPath: path), duration = try WAVAudioSegmentReader.durationMs(from: url)
        let chunksCount = (duration + job.chunkDurationMs - 1) / job.chunkDurationMs
        while job.nextChunkIndex < chunksCount {
            try Task.checkCancellation()
            guard isCurrentAudioImport(meetingID, runID) else { throw CancellationError() }
            let index = job.nextChunkIndex, start = index * job.chunkDurationMs, end = min(duration, start + job.chunkDurationMs)
            let chunk = try WAVAudioSegmentReader.readChunkStreaming(from: url, startMs: start, endMs: end, sequence: index + 1)
            var candidate: TranscriptSegment?
            do {
                if SpeechQualityGate.analyze(chunk).shouldTranscribe {
                    let asr = try await transcribeRecordingChunk(chunk, using: source)
                    try Task.checkCancellation()
                    let text = asr.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { candidate = TranscriptSegment(id: "audio_import_\(meetingID)_\(index)", meetingID: meetingID, startMs: asr.startMs, endMs: asr.endMs, speakerLabel: "未知发言人 1", rawText: text, processedText: text, finalText: text) }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { job.warningMessage = [job.warningMessage, "第 \(index + 1) 段转写失败：\(error.localizedDescription)"].compactMap{$0}.joined(separator: "；") }
            job.nextChunkIndex += 1; job.updatedAt = recordingDependencies.audioImportClock()
            guard let store else { throw AppStatePersistenceError.unavailable }
            try store.withTransaction {
                if let candidate { try store.upsertSegment(candidate) }
                try store.saveAudioImportJob(job)
            }
            if let candidate { segmentsByMeeting[meetingID, default: []].append(candidate) }
            audioImportJobsByMeeting[meetingID] = job
        }
        guard !segmentsByMeeting[meetingID, default: []].filter({ !$0.finalText.isEmpty }).isEmpty else {
            throw AudioImportPipelineFailure(stage: .transcribing, message: "没有有效转写内容")
        }
        job.stage = .speakerProcessing; job.updatedAt = recordingDependencies.audioImportClock()
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        try commitAudioStage(meeting: meeting, job: job)
    }

    private func commitAudioStage(meeting: Meeting, job: AudioImportJob) throws {
        guard let store, let index = meetings.firstIndex(where: { $0.id == meeting.id }) else { throw AppStatePersistenceError.unavailable }
        try store.withTransaction { try store.upsertMeeting(meeting); try store.saveAudioImportJob(job) }
        meetings[index] = meeting; audioImportJobsByMeeting[meeting.id] = job
    }

    private func persistAudioImport(_ job: AudioImportJob, meetingStatus: MeetingStatus) {
        guard let store, let index = meetings.firstIndex(where: { $0.id == job.meetingID }) else { return }
        var meeting = meetings[index]; meeting.status = meetingStatus
        do { try store.withTransaction { try store.upsertMeeting(meeting); try store.saveAudioImportJob(job) }; meetings[index] = meeting; audioImportJobsByMeeting[job.meetingID] = job }
        catch { statusMessage = "导入检查点保存失败：\(error.localizedDescription)" }
    }

    private func isCurrentAudioImport(_ meetingID: Meeting.ID, _ runID: UUID) -> Bool { audioImportRunIDs[meetingID] == runID }

    private func resolveAudioParts(_ parts: [AudioImportPart]) throws -> ([URL], [AudioImportPart]) {
        var refreshed = parts.sorted { $0.sequence < $1.sequence }
        let urls = try refreshed.indices.map { index -> URL in
            let part = refreshed[index]
            guard let bookmark = part.sourceBookmark else { throw AudioImportPipelineFailure(stage: .preparing, message: "缺少音频源书签：\(part.displayName)") }
            let url: URL
            let stale: Bool
            if let resolver = recordingDependencies.resolveAudioBookmark {
                (url, stale) = try resolver(bookmark)
            } else {
                var isStale = false
                url = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
                stale = isStale
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw AudioImportPipelineFailure(stage: .preparing, message: "音频源不存在：\(part.displayName)")
            }
            if stale {
                let freshBookmark = try recordingDependencies.makeAudioBookmark?(url)
                    ?? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                refreshed[index].sourceBookmark = freshBookmark
            }
            return url
        }
        return (urls, refreshed)
    }

    var isSelectedMeetingContentLocked: Bool {
        selectedMeetingID.map(isMeetingContentLocked) ?? true
    }

    func acknowledgeMeetingCompletion(_ meetingID: Meeting.ID) {
        recentlyCompletedMeetingIDs.remove(meetingID)
    }

    var calendarActiveMeetingID: Meeting.ID? {
        recordingStartupState == .recording ? activeRecordingMeetingID : nil
    }

    var selectedMicrophoneDevice: MicrophoneDeviceDescriptor? {
        microphoneDevices.first { $0.id == selectedMicrophoneDeviceID }
    }

    var selectedMeeting: Meeting? {
        meetings.first { $0.id == selectedMeetingID }
    }

    @discardableResult
    func selectMeeting(_ meetingID: Meeting.ID) -> Bool {
        guard meetings.contains(where: { $0.id == meetingID }) else {
            return false
        }
        selectedMeetingID = meetingID
        refreshExportPreview()
        refreshSelectedMeetingMinutes()
        return true
    }

    var archivedMeetings: [Meeting] {
        meetings
            .filter(\.isArchived)
            .sorted { $0.createdAt > $1.createdAt }
    }

    var unarchivedMeetingCount: Int {
        meetings.lazy.filter { !$0.isArchived }.count
    }

    var selectedSegments: [TranscriptSegment] {
        guard let selectedMeetingID else {
            return []
        }
        return segmentsByMeeting[selectedMeetingID, default: []].sorted { $0.startMs < $1.startMs }
    }

    var selectedMeetingNotes: [MeetingNoteContent] {
        guard let selectedMeetingID else { return [] }
        return meetingNoteContents(meetingID: selectedMeetingID)
    }

    func meetingNoteContents(meetingID: Meeting.ID) -> [MeetingNoteContent] {
        let imagesByNote = Dictionary(grouping: noteImagesByMeeting[meetingID, default: []], by: \.noteID)
        return notesByMeeting[meetingID, default: []]
            .sorted { $0.createdAt < $1.createdAt }
            .map { MeetingNoteContent(note: $0, images: imagesByNote[$0.id, default: []]) }
    }

    var selectedMeetingMinutesArtifact: MeetingMinutesArtifact? {
        guard let selectedMeetingID else { return nil }
        return meetingMinutesArtifacts[selectedMeetingID]
    }

    var selectedMeetingMinutesGenerationError: String? {
        selectedMeeting?.minutesGenerationError
    }

    var selectedMeetingHasIncludedImages: Bool {
        selectedMeetingNotes.contains { content in
            content.note.includeInMinutes && !content.images.isEmpty
        }
    }

    var selectedMeetingMinutesVisionWarning: String? {
        return nil
    }

    var debugMeetingStates: [MeetingDebugState] {
        meetings
            .sorted { $0.createdAt > $1.createdAt }
            .map { meeting in
                let persisted = debugPersistedMeetingsByID[meeting.id]
                return MeetingDebugState(
                    id: meeting.id,
                    title: meeting.title,
                    memoryStatus: meeting.status,
                    persistedStatus: persisted?.status,
                    memoryArchived: meeting.isArchived,
                    persistedArchived: persisted?.isArchived,
                    automaticMinutesActive: postprocessingMeetingIDs.contains(meeting.id),
                    manualMinutesActive: generatingMeetingMinutesIDs.contains(meeting.id),
                    recoveryPending: pendingPostprocessRecoveryMeetingIDs.contains(meeting.id),
                    analysisActive: false,
                    hasMinutesArtifact: meetingMinutesArtifacts[meeting.id] != nil,
                    minutesGenerationError: meeting.minutesGenerationError
                )
            }
    }


    var filteredWorkItems: [WorkItem] {
        let query = workItemFilter.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return workItems
            .filter { item in
                let matchesQuery = query.isEmpty
                    || item.title.localizedCaseInsensitiveContains(query)
                    || item.detail.localizedCaseInsensitiveContains(query)
                    || item.tags.contains { $0.localizedCaseInsensitiveContains(query) }
                let matchesStatus = workItemFilter.statuses.isEmpty
                    || workItemFilter.statuses.contains(item.status)
                let matchesOwner = workItemFilter.ownerPersonIDs.isEmpty
                    || !Set(item.ownerPersonIDs).isDisjoint(with: workItemFilter.ownerPersonIDs)
                let matchesPriority = workItemFilter.priorities.isEmpty
                    || workItemFilter.priorities.contains(item.priority)
                let matchesStart = workItemFilter.startDate.map { filterStart in
                    item.plannedEndDate.map { $0 >= WorkItemDate.normalized(filterStart) } ?? false
                } ?? true
                let matchesEnd = workItemFilter.endDate.map { filterEnd in
                    item.plannedStartDate.map { $0 <= WorkItemDate.normalized(filterEnd) } ?? false
                } ?? true
                return matchesQuery && matchesStatus && matchesOwner && matchesPriority
                    && matchesStart && matchesEnd
            }
            .sorted { lhs, rhs in
                switch (lhs.plannedStartDate, rhs.plannedStartDate) {
                case let (left?, right?) where left != right:
                    return left < right
                case (nil, nil):
                    break
                case (nil, _?):
                    return false
                case (_?, nil):
                    return true
                default:
                    break
                }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    /// 工作台日历只显示已经完成确认且具备完整排期信息的任务。
    var calendarReadyWorkItems: [WorkItem] {
        filteredWorkItems.filter { item in
            item.isCalendarReady
                && item.ownerPersonIDs.count == 1
                && item.ownerPersonIDs.allSatisfy { ownerID in
                    people.contains { $0.id == ownerID && $0.isActive }
                }
        }
    }

    /// 待办任务池只处理尚未完成确认的任务；已确认任务回到工作台日历跟踪。
    var pendingConfirmationWorkItems: [WorkItem] {
        let items = workItems.filter { $0.inboxState == .pending }
        return items.sorted { lhs, rhs in
            let lhsHasSource = lhs.sourceMeetingID != nil
            let rhsHasSource = rhs.sourceMeetingID != nil
            if lhsHasSource != rhsHasSource { return lhsHasSource }

            let lhsHasHints = !lhs.ownerNameHints.isEmpty || lhs.sourceDeadlineText != nil
            let rhsHasHints = !rhs.ownerNameHints.isEmpty || rhs.sourceDeadlineText != nil
            if lhsHasHints != rhsHasHints { return lhsHasHints }

            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.updatedAt < rhs.updatedAt
        }
    }

    /// 工作台用于显示会议卡片的参会人快照。优先采用正式纪要，其次采用已识别转写人员。
    var workbenchMeetingParticipants: [Meeting.ID: WorkbenchMeetingParticipantSnapshot] {
        Dictionary(uniqueKeysWithValues: meetings.map { meeting in
            (meeting.id, workbenchMeetingParticipants(for: meeting))
        })
    }

    func workbenchMeetingParticipants(for meeting: Meeting) -> WorkbenchMeetingParticipantSnapshot {
        let formalNames: [String] = {
            guard let document = meetingMinutesArtifacts[meeting.id]?.document else { return [] }
            let detailed = document.participantDetails?.map(\.name) ?? []
            return detailed.isEmpty ? document.participants : detailed
        }()
        let rawNames: [String]
        if !formalNames.isEmpty {
            rawNames = formalNames
        } else {
            rawNames = segmentsByMeeting[meeting.id, default: []].compactMap { segment in
                if let personID = segment.personID,
                   let person = people.first(where: { $0.id == personID }) {
                    return person.displayName
                }
                if let rawName = segment.personName {
                    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                    return name.isEmpty ? nil : name
                }
                return nil
            }
        }

        var personIDs: [VoiceprintPerson.ID] = []
        var names: [String] = []
        var unmatchedNames: [String] = []
        for rawName in Self.unique(rawNames) {
            if let person = people.first(where: { person in
                ([person.displayName] + person.aliases).contains {
                    Self.normalizedWorkItemText($0) == Self.normalizedWorkItemText(rawName)
                }
            }) {
                if !personIDs.contains(person.id) { personIDs.append(person.id) }
                if !names.contains(person.displayName) { names.append(person.displayName) }
            } else {
                if !names.contains(rawName) { names.append(rawName) }
                if !unmatchedNames.contains(rawName) { unmatchedNames.append(rawName) }
            }
        }
        return WorkbenchMeetingParticipantSnapshot(
            meetingID: meeting.id,
            personIDs: personIDs,
            names: names,
            unmatchedNames: unmatchedNames
        )
    }

    var currentQuarterWorkItems: [WorkItem] {
        let interval = MeetingCalendar.quarterInterval(containing: Date())
        return calendarReadyWorkItems.filter { item in
            guard let start = item.plannedStartDate ?? item.plannedEndDate,
                  let end = item.plannedEndDate ?? item.plannedStartDate else { return false }
            return WorkItemDate.normalized(start) < interval.end
                && WorkItemDate.normalized(end) >= interval.start
        }
    }

    func workItems(on date: Date, calendar: Calendar = .current) -> [WorkItem] {
        let day = WorkItemDate.normalized(date, calendar: calendar)
        return calendarReadyWorkItems.filter { item in
            let start = WorkItemDate.normalized(item.plannedStartDate ?? item.plannedEndDate ?? day, calendar: calendar)
            let end = WorkItemDate.normalized(item.plannedEndDate ?? item.plannedStartDate ?? day, calendar: calendar)
            return start <= day && day <= end
        }
    }

    var currentWeekWorkItems: [WorkItem] {
        let calendar = Calendar.current
        guard let interval = calendar.dateInterval(of: .weekOfYear, for: Date()) else {
            return calendarReadyWorkItems
        }
        let firstDay = WorkItemDate.normalized(interval.start, calendar: calendar)
        let lastDay = WorkItemDate.normalized(
            calendar.date(byAdding: .day, value: -1, to: interval.end) ?? interval.end,
            calendar: calendar
        )
        return calendarReadyWorkItems.filter { item in
            guard let start = item.plannedStartDate ?? item.plannedEndDate,
                  let end = item.plannedEndDate ?? item.plannedStartDate else {
                return false
            }
            return WorkItemDate.normalized(start, calendar: calendar) <= lastDay
                && WorkItemDate.normalized(end, calendar: calendar) >= firstDay
        }
    }

    func makeManualWorkItemDraft(title: String = "新任务") -> WorkItem {
        let ownerIDs = currentUserPersonID.flatMap { id in people.contains(where: { $0.id == id && $0.isActive }) ? id : nil }.map { [$0] } ?? []
        let now = Date()
        return WorkItem(title: title, ownerPersonIDs: ownerIDs, status: .pendingConfirmation, source: .manual, createdAt: now, updatedAt: now)
    }

    @discardableResult
    func saveNewManualWorkItem(_ draft: WorkItem) -> WorkItem.ID? {
        guard ensurePersistenceAvailable(action: "新建任务") else { return nil }
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { statusMessage = "任务标题不能为空。"; return nil }
        guard draft.source == .manual,
              draft.inboxState == .pending,
              draft.status == .pendingConfirmation,
              draft.importedAt == nil else {
            statusMessage = "新建任务必须保持手动待确认状态并留在任务池。"
            return nil
        }
        var item = draft
        item.title = title
        item.ownerPersonIDs = Self.unique(item.ownerPersonIDs)
        guard item.ownerPersonIDs.allSatisfy({ id in people.contains(where: { $0.id == id && $0.isActive }) }) else {
            statusMessage = "负责人必须来自人员库中的有效人员。"
            return nil
        }
        guard item.ownerPersonIDs.count <= 1 else { statusMessage = "每个工作项只能有一个负责人。"; return nil }
        item.plannedStartDate = item.plannedStartDate.map { WorkItemDate.normalized($0) }
        item.plannedEndDate = item.plannedEndDate.map { WorkItemDate.normalized($0) }
        if let start = item.plannedStartDate, let end = item.plannedEndDate, end < start {
            statusMessage = "计划结束日期不能早于计划开始日期。"
            return nil
        }
        item.updatedAt = Date()
        guard let store else {
            statusMessage = "本地数据库不可用，不能新建任务。"
            return nil
        }
        do {
            try store.createWorkItem(item)
            workItems.append(item)
            statusMessage = "已保存到任务池。"
            return item.id
        } catch {
            statusMessage = "任务保存失败：\(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func createManualWorkItem(title: String = "新任务") -> WorkItem.ID? {
        saveNewManualWorkItem(makeManualWorkItemDraft(title: title))
    }

    @discardableResult
    func updateWorkItem(_ item: WorkItem) -> Bool {
        guard ensurePersistenceAvailable(action: "编辑任务") else { return false }
        guard let store else {
            statusMessage = "本地数据库不可用，不能编辑任务。"
            return false
        }
        guard let index = workItems.firstIndex(where: { $0.id == item.id }) else {
            statusMessage = "找不到工作项。"
            return false
        }
        var updated = item
        updated.title = updated.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.title.isEmpty else {
            statusMessage = "任务标题不能为空。"
            return false
        }
        updated.ownerPersonIDs = Self.unique(updated.ownerPersonIDs)
        guard updated.ownerPersonIDs.allSatisfy({ ownerID in
            people.contains(where: { person in person.id == ownerID && person.isActive })
        }) else {
            statusMessage = "负责人必须来自人员库。"
            return false
        }
        guard updated.ownerPersonIDs.count <= 1 else {
            statusMessage = "每个工作项只能有一个负责人，请先选择唯一负责人。"
            return false
        }
        if updated.inboxState == .imported && updated.ownerPersonIDs.count != 1 {
            statusMessage = "已导入工作台的任务必须有且仅有一个负责人。"
            return false
        }
        let previous = workItems[index]
        let now = Date()
        updated.plannedStartDate = updated.plannedStartDate.map { WorkItemDate.normalized($0) }
        updated.plannedEndDate = updated.plannedEndDate.map { WorkItemDate.normalized($0) }
        if updated.inboxState == .imported,
           updated.plannedStartDate == nil,
           let endDate = updated.plannedEndDate {
            updated.plannedStartDate = endDate
        }
        if let start = updated.plannedStartDate, let end = updated.plannedEndDate, end < start {
            statusMessage = "计划结束日期不能早于计划开始日期。"
            return false
        }
        if updated.inboxState == .imported, updated.plannedEndDate == nil {
            statusMessage = "任务必须设置截止日期后才能进入工作台。"
            return false
        }
        if updated.status == .completed, previous.status != .completed {
            updated.completedAt = now
        } else if updated.status != .completed {
            updated.completedAt = nil
        }
        updated.tags = Self.unique(updated.tags.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty })
        updated.updatedAt = now
        do {
            try store.updateWorkItem(updated)
            workItems[index] = updated
            statusMessage = "任务已保存。"
            return true
        } catch {
            statusMessage = "任务保存失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func setWorkItemStatus(_ itemID: WorkItem.ID, status: WorkItemStatus, completionNote: String? = nil) -> Bool {
        guard var item = workItems.first(where: { $0.id == itemID }) else {
            statusMessage = "找不到工作项。"
            return false
        }
        if let completionNote {
            item.completionNote = completionNote
        }
        item.status = status
        return updateWorkItem(item)
    }

    @discardableResult
    func confirmWorkItem(_ itemID: WorkItem.ID) -> Bool {
        guard var item = workItems.first(where: { $0.id == itemID }) else {
            statusMessage = "找不到工作项。"
            return false
        }
        guard item.ownerPersonIDs.count == 1,
              let ownerID = item.ownerPersonIDs.first,
              people.contains(where: { $0.id == ownerID && $0.isActive }) else {
            statusMessage = "请选择一名人员库中的唯一负责人后再确认任务。"
            return false
        }
        guard let endDate = item.plannedEndDate else {
            statusMessage = "请设置截止日期后再确认任务。"
            return false
        }
        if item.plannedStartDate == nil {
            item.plannedStartDate = WorkItemDate.normalized(endDate)
        }
        guard let startDate = item.plannedStartDate, startDate <= endDate else {
            statusMessage = "计划结束日期不能早于计划开始日期。"
            return false
        }
        item.inboxState = .imported
        item.importedAt = item.importedAt ?? Date()
        if item.status == .pendingConfirmation { item.status = .notStarted }
        return updateWorkItem(item)
    }

    @discardableResult
    func ignoreWorkItem(_ itemID: WorkItem.ID) -> Bool {
        guard var item = workItems.first(where: { $0.id == itemID }) else { return false }
        item.inboxState = .ignored
        return updateWorkItem(item)
    }

    @discardableResult
    func returnWorkItemToInbox(_ itemID: WorkItem.ID) -> Bool {
        guard var item = workItems.first(where: { $0.id == itemID }) else { return false }
        item.inboxState = .pending
        item.importedAt = nil
        return updateWorkItem(item)
    }

    func importWorkItems(ids: [WorkItem.ID]) -> [String] {
        var failures: [String] = []
        for id in Set(ids).sorted() {
            let title = workItems.first(where: { $0.id == id })?.title ?? id
            if !confirmWorkItem(id) { failures.append("\(title)：\(statusMessage)") }
        }
        statusMessage = "已导入 \(Set(ids).count - failures.count) 项，\(failures.count) 项待补充。"
        return failures
    }

    func sourceSummary(for id: WorkItem.ID) -> String {
        let origins = workItemOriginsByID[id, default: []]
        return origins.compactMap { origin in
            guard let external = origin.external else { return nil }
            var lines = ["\(origin.source.displayName) · 来源状态：\(external.sourceStatus) · 同步：\(external.syncedAt.formatted(date: .abbreviated, time: .shortened))"]
            if let profile = dingTalk.profiles.first(where: { $0.id == external.profile }) {
                lines.append("来源账号：\(profile.displayName)")
            }
            lines.append("来源标题：\(origin.rawTitle)")
            if let deadline = origin.rawDeadline { lines.append("来源期限：\(deadline)") }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    func externalSourceURLs(for id: WorkItem.ID) -> [URL] {
        let origins = workItemOriginsByID[id, default: []]
        return origins.compactMap { $0.external?.url.flatMap(URL.init(string:)) }
            .filter { ["https", "http", "dingtalk"].contains($0.scheme?.lowercased() ?? "") }
    }

    private func refreshWorkItemOrigins() {
        guard let store else { return }
        do {
            workItemOriginsByID = Dictionary(grouping: try store.loadAllWorkItemOrigins(), by: \.workItemID)
        } catch { statusMessage = "任务来源读取失败：\(error.localizedDescription)" }
    }

    private func setupDingTalkIntegration() {
        dingTalk.configure(store: store, onRefresh: { [weak self] in
            guard let self, let store = self.store else { return }
            do { self.workItems = try store.loadWorkItems() }
            catch { self.statusMessage = "任务刷新失败：\(error.localizedDescription)" }
        })
    }

    func setWorkbenchLaneMode(_ mode: WorkbenchLaneMode) {
        guard workbenchLaneMode != mode else { return }
        workbenchLaneMode = mode
        persistAppSetting(AppSettingKey.workbenchLaneMode, value: mode.rawValue)
    }

    @discardableResult
    func openWorkItemSourceMeeting(_ itemID: WorkItem.ID) -> Bool {
        guard let meetingID = workItems.first(where: { $0.id == itemID })?.sourceMeetingID else {
            statusMessage = "该任务没有关联来源会议。"
            return false
        }
        return selectMeeting(meetingID)
    }

    @discardableResult
    func deleteWorkItem(_ itemID: WorkItem.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "删除任务") else { return false }
        guard let store, let index = workItems.firstIndex(where: { $0.id == itemID }) else { return false }
        do {
            try store.deleteWorkItem(id: itemID)
            workItems.remove(at: index)
            statusMessage = "任务已删除。"
            return true
        } catch {
            statusMessage = "任务删除失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func deleteWorkItems(_ itemIDs: [WorkItem.ID]) -> Bool {
        guard ensurePersistenceAvailable(action: "批量删除任务") else { return false }
        var uniqueIDs: [WorkItem.ID] = []
        for itemID in itemIDs where !itemID.isEmpty {
            if !uniqueIDs.contains(itemID) {
                uniqueIDs.append(itemID)
            }
        }
        guard !uniqueIDs.isEmpty else { return true }
        guard let store else {
            statusMessage = "本地数据库不可用，不能删除任务。"
            return false
        }
        do {
            try store.deleteWorkItems(ids: uniqueIDs)
            let deletedIDs = Set(uniqueIDs)
            workItems.removeAll { deletedIDs.contains($0.id) }
            statusMessage = "已删除 \(uniqueIDs.count) 项任务。"
            return true
        } catch {
            statusMessage = "批量删除任务失败：\(error.localizedDescription)"
            return false
        }
    }

    var isGeneratingSelectedMeetingMinutes: Bool {
        guard let selectedMeetingID else { return false }
        return generatingMeetingMinutesIDs.contains(selectedMeetingID)
            || postprocessingMeetingIDs.contains(selectedMeetingID)
    }

    var hasEnabledMeetingMinutesModel: Bool {
        defaultModelSource(type: .agent) != nil
    }

    var canGenerateSelectedMeetingMinutes: Bool {
        guard let selectedMeetingID, !selectedSegments.isEmpty else { return false }
        return hasEnabledMeetingMinutesModel
            && selectedMeetingMinutesVisionWarning == nil
            && !isMeetingRecording(selectedMeetingID)
            && !isMeetingPostprocessing(selectedMeetingID)
            && !generatingMeetingMinutesIDs.contains(selectedMeetingID)
            && !isAudioImportActive(selectedMeetingID)
    }



    init(
        storeFactory: () throws -> AppPersistenceStore = { try AppPersistenceStore() },
        pendingTranscriptionRootURL: URL? = nil,
        resumePendingTranscriptions: Bool = true,
        meetingMinutesGenerator: MeetingMinutesGenerator = MeetingMinutesGenerator(),
        zentaoMCPClient: ZentaoMCPClient = ZentaoMCPClient(),
        zentaoMCPConfigurationResolver: ClaudeCodeMCPConfigurationResolver = ClaudeCodeMCPConfigurationResolver(),
        debugLogStore: AppDebugLogStore = AppDebugLogStore(),
        recordingDependencies: RecordingDependencies = RecordingDependencies()
    ) {
        self.recordingDependencies = recordingDependencies
        self.meetingMinutesGenerator = meetingMinutesGenerator
        self.zentaoMCPClient = zentaoMCPClient
        self.zentaoMCPConfigurationResolver = zentaoMCPConfigurationResolver
        self.debugLogStore = debugLogStore
        pendingTranscriptionQueue = try? PendingTranscriptionQueue(
            rootDirectoryURL: pendingTranscriptionRootURL ?? Self.pendingTranscriptionRootURL
        )
        var persistedMicrophoneDeviceID: String?
        var shouldSeedMeetingMinutesModel = true
        var shouldPersistMeetingMinutesPromptUpgrade = false
        do {
            let store = try storeFactory()
            self.store = store
            let loadedAudioImportJobs = try store.loadAudioImportJobs()
            audioImportJobsByMeeting = Dictionary(uniqueKeysWithValues: loadedAudioImportJobs.jobs.map { ($0.meetingID, $0) })
            audioImportErrorsByMeeting = loadedAudioImportJobs.errorsByMeeting
            let snapshot = try store.loadSnapshot()
            if snapshot.meetings.isEmpty {
                meetings = snapshot.meetings
                visibleMeetings = []
                selectedMeetingID = nil
                selectedCaptureSource = .microphone
                segmentsByMeeting = snapshot.segmentsByMeeting
                notesByMeeting = snapshot.notesByMeeting
                noteImagesByMeeting = snapshot.noteImagesByMeeting
                people = snapshot.people
                terminologyEntries = snapshot.terminologyEntries
                voiceprintSamples = snapshot.voiceprintSamples
                diarizationRunsByMeeting = snapshot.diarizationRunsByMeeting
                diarizationMappingsByMeeting = snapshot.diarizationMappingsByMeeting
                workItems = snapshot.workItems
                workbenchLaneMode = WorkbenchLaneMode(rawValue: snapshot.appSettings[AppSettingKey.workbenchLaneMode] ?? "") ?? .people
                modelSources = snapshot.modelSources
                diarizationSpeakerPreset = DiarizationSpeakerPreset.parse(
                    snapshot.appSettings[AppSettingKey.diarizationSpeakerPreset]
                )
                postprocessPrompt = snapshot.appSettings[AppSettingKey.postprocessPrompt] ?? PostprocessPrompt.defaultMouthFillerCleanup
                let storedMeetingMinutesPrompt = snapshot.appSettings[AppSettingKey.meetingMinutesPrompt] ?? PostprocessPrompt.meetingMinutes
                if snapshot.appSettings[AppSettingKey.meetingMinutesPromptVersion] == PostprocessPrompt.meetingMinutesPromptVersion {
                    meetingMinutesPrompt = storedMeetingMinutesPrompt
                } else {
                    meetingMinutesPrompt = PostprocessPrompt.upgradedMeetingMinutesPrompt(storedMeetingMinutesPrompt)
                    shouldPersistMeetingMinutesPromptUpgrade = true
                }
                knowledgeBaseConfiguration = Self.decodeKnowledgeBaseConfiguration(
                    snapshot.appSettings[AppSettingKey.difyKnowledgeBaseConfiguration]
                )
                zentaoConfiguration = Self.decodeZentaoConfiguration(snapshot.appSettings[AppSettingKey.zentaoConfiguration])
                currentUserPersonID = snapshot.appSettings[AppSettingKey.currentUserPersonID]
                    .flatMap { $0.isEmpty ? nil : $0 }
                pendingPostprocessRecoveryMeetingIDs = Self.decodePostprocessRecoveryMeetingIDs(
                    snapshot.appSettings[AppSettingKey.pendingPostprocessMeetingIDs]
                )
                persistedMicrophoneDeviceID = snapshot.appSettings[AppSettingKey.microphoneDeviceID]
                shouldSeedMeetingMinutesModel = snapshot.appSettings[AppSettingKey.meetingMinutesModelSeeded] != "true"
                statusMessage = "本地数据库已初始化，请新建会议并配置 ASR 服务后开始录音。"
            } else {
                meetings = snapshot.meetings
                let initialVisibleMeetings = Self.visibleMeetings(from: snapshot.meetings, limit: Self.meetingPageSize)
                visibleMeetings = initialVisibleMeetings
                selectedMeetingID = initialVisibleMeetings.first?.id
                selectedCaptureSource = Self.normalizedCaptureSource(snapshot.meetings.first?.captureSource ?? .microphone)
                segmentsByMeeting = snapshot.segmentsByMeeting
                notesByMeeting = snapshot.notesByMeeting
                noteImagesByMeeting = snapshot.noteImagesByMeeting
                people = snapshot.people
                terminologyEntries = snapshot.terminologyEntries
                voiceprintSamples = snapshot.voiceprintSamples
                diarizationRunsByMeeting = snapshot.diarizationRunsByMeeting
                diarizationMappingsByMeeting = snapshot.diarizationMappingsByMeeting
                workItems = snapshot.workItems
                workbenchLaneMode = WorkbenchLaneMode(rawValue: snapshot.appSettings[AppSettingKey.workbenchLaneMode] ?? "") ?? .people
                modelSources = snapshot.modelSources
                diarizationSpeakerPreset = DiarizationSpeakerPreset.parse(
                    snapshot.appSettings[AppSettingKey.diarizationSpeakerPreset]
                )
                postprocessPrompt = snapshot.appSettings[AppSettingKey.postprocessPrompt] ?? PostprocessPrompt.defaultMouthFillerCleanup
                let storedMeetingMinutesPrompt = snapshot.appSettings[AppSettingKey.meetingMinutesPrompt] ?? PostprocessPrompt.meetingMinutes
                if snapshot.appSettings[AppSettingKey.meetingMinutesPromptVersion] == PostprocessPrompt.meetingMinutesPromptVersion {
                    meetingMinutesPrompt = storedMeetingMinutesPrompt
                } else {
                    meetingMinutesPrompt = PostprocessPrompt.upgradedMeetingMinutesPrompt(storedMeetingMinutesPrompt)
                    shouldPersistMeetingMinutesPromptUpgrade = true
                }
                knowledgeBaseConfiguration = Self.decodeKnowledgeBaseConfiguration(
                    snapshot.appSettings[AppSettingKey.difyKnowledgeBaseConfiguration]
                )
                zentaoConfiguration = Self.decodeZentaoConfiguration(snapshot.appSettings[AppSettingKey.zentaoConfiguration])
                currentUserPersonID = snapshot.appSettings[AppSettingKey.currentUserPersonID]
                    .flatMap { $0.isEmpty ? nil : $0 }
                pendingPostprocessRecoveryMeetingIDs = Self.decodePostprocessRecoveryMeetingIDs(
                    snapshot.appSettings[AppSettingKey.pendingPostprocessMeetingIDs]
                )
                persistedMicrophoneDeviceID = snapshot.appSettings[AppSettingKey.microphoneDeviceID]
                shouldSeedMeetingMinutesModel = snapshot.appSettings[AppSettingKey.meetingMinutesModelSeeded] != "true"
                statusMessage = "本地会议资料已加载。"
            }
        } catch {
            store = nil
            let defaults = Self.defaultSnapshot()
            meetings = defaults.meetings
            visibleMeetings = []
            selectedMeetingID = nil
            selectedCaptureSource = .microphone
            segmentsByMeeting = defaults.segmentsByMeeting
            notesByMeeting = defaults.notesByMeeting
            noteImagesByMeeting = defaults.noteImagesByMeeting
            people = defaults.people
            terminologyEntries = defaults.terminologyEntries
            voiceprintSamples = defaults.voiceprintSamples
            diarizationRunsByMeeting = defaults.diarizationRunsByMeeting
            diarizationMappingsByMeeting = defaults.diarizationMappingsByMeeting
            workItems = defaults.workItems
            workbenchLaneMode = .people
            modelSources = defaults.modelSources
            diarizationSpeakerPreset = DiarizationSpeakerPreset.parse(
                defaults.appSettings[AppSettingKey.diarizationSpeakerPreset]
            )
            postprocessPrompt = defaults.appSettings[AppSettingKey.postprocessPrompt] ?? PostprocessPrompt.defaultMouthFillerCleanup
            meetingMinutesPrompt = defaults.appSettings[AppSettingKey.meetingMinutesPrompt] ?? PostprocessPrompt.meetingMinutes
            knowledgeBaseConfiguration = Self.decodeKnowledgeBaseConfiguration(
                defaults.appSettings[AppSettingKey.difyKnowledgeBaseConfiguration]
            )
            zentaoConfiguration = Self.decodeZentaoConfiguration(defaults.appSettings[AppSettingKey.zentaoConfiguration])
            currentUserPersonID = nil
            pendingPostprocessRecoveryMeetingIDs = []
            persistedMicrophoneDeviceID = defaults.appSettings[AppSettingKey.microphoneDeviceID]
            shouldSeedMeetingMinutesModel = false
            statusMessage = "本地数据库不可用：\(error.localizedDescription)。为避免数据丢失，已禁用录音和编辑。"
        }
        if shouldPersistMeetingMinutesPromptUpgrade {
            persistAppSetting(AppSettingKey.meetingMinutesPrompt, value: meetingMinutesPrompt)
            persistAppSetting(
                AppSettingKey.meetingMinutesPromptVersion,
                value: PostprocessPrompt.meetingMinutesPromptVersion
            )
        }
        if !zentaoConfiguration.token.isEmpty {
            // 清理旧版本可能写入 app_settings 的禅道 Token。当前流程完全交给
            // Claude Code 用户级认证或环境变量，数据库中不再保留该凭证。
            zentaoConfiguration.token = ""
            if let data = try? JSONEncoder().encode(zentaoConfiguration),
               let encoded = String(data: data, encoding: .utf8) {
                persistAppSetting(AppSettingKey.zentaoConfiguration, value: encoded)
            }
        }
        removeGeneratedPlaceholderAliasesIfNeeded()
        pruneStalePostprocessRecoveryMarkers()
        recoverInterruptedMeetingsIfNeeded()
        refreshMicrophoneDevices(preferredDeviceID: persistedMicrophoneDeviceID)
        migrateExampleASRToLocalDefaultIfNeeded()
        disableExamplePostprocessSourceIfNeeded()
        _ = shouldSeedMeetingMinutesModel // 保留旧配置键，现有模型继续用于本地纪要。
        enforceSingleEnabledASRSourceIfNeeded()
        refreshVisibleMeetings()
        refreshPermissionStatus()
        refreshExportPreview()
        restoreMeetingMinutesArtifacts()
        restoreFollowUps()
        refreshDebugLogPage()
        appendDebugLog(category: "应用", message: "应用启动，已加载 \(meetings.count) 场会议。")
        if resumePendingTranscriptions {
            Task { [weak self] in
                await self?.resumeBackgroundProcessingIfNeeded()
                await self?.resumeAudioImportsIfNeeded()
            }
        }
    }

    var selectedMeetingFollowUps: [ZentaoFollowUpTodo] {
        guard let selectedMeetingID else { return [] }
        return followUpsByMeeting[selectedMeetingID, default: []]
    }

    var isMatchingSelectedMeetingFollowUps: Bool {
        guard let selectedMeetingID else { return false }
        return followUpMatchingMeetingIDs.contains(selectedMeetingID)
    }

    func regenerateSelectedMeetingFollowUps() {
        guard let meetingID = selectedMeetingID else { return }
        matchFollowUps(meetingID: meetingID)
    }

    func testZentaoMCP() {
        guard zentaoConfiguration.enabled else {
            zentaoMCPTestMessage = "请先启用禅道 MCP。"
            return
        }
        guard !zentaoMCPTestRunning else { return }
        let selection: ClaudeCodeMCPConfigurationSelection
        do {
            selection = try makeZentaoMCPConfigSelection()
        } catch {
            zentaoMCPTestDiagnostic = diagnostic(for: error, source: nil, phase: "configuration")
            zentaoMCPTestMessage = error.localizedDescription
            return
        }
        let mcpConfigURL = selection.configURL
        let runtime = FileManager.default.temporaryDirectory
        zentaoMCPTestRunning = true
        zentaoMCPTestMessage = "测试中…"
        zentaoMCPTestDiagnostic = nil
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.zentaoMCPTestRunning = false
                if let mcpConfigURL { try? FileManager.default.removeItem(at: mcpConfigURL) }
                try? FileManager.default.removeItem(at: runtime)
            }
            do {
                let result = try await self.zentaoMCPClient.probe(runtime: runtime, mcpConfigURL: mcpConfigURL)
                self.zentaoMCPTestMessage = result.message
                self.appendDebugLog(category: "禅道", message: "MCP 只读权限测试成功。")
            } catch {
                self.zentaoMCPTestMessage = error.localizedDescription
                self.zentaoMCPTestDiagnostic = self.diagnostic(for: error, source: selection.source, phase: "probe")
                self.appendDebugLog(category: "禅道", message: "MCP 只读权限测试失败：\(error.localizedDescription)")
            }
        }
    }

    func handoffFollowUp(_ todo: ZentaoFollowUpTodo) {
        guard let meeting = meetings.first(where: { $0.id == todo.meetingID }) else {
            statusMessage = "找不到对应会议。"
            return
        }
        guard todo.status == .matched, !todo.title.isEmpty,
              todo.projectName != "待确认", todo.executionName != "待确认",
              todo.ownerName != "待确认", !todo.plannedStart.isEmpty,
              todo.plannedStart != "待确认", !todo.plannedEnd.isEmpty,
              todo.plannedEnd != "待确认", nonEmpty(todo.projectID),
              nonEmpty(todo.executionID), nonEmpty(todo.ownerID) else {
            statusMessage = "任务必须完成项目、执行、负责人和计划起止时间匹配后才能交接。"
            return
        }
        let runtime = FileManager.default.temporaryDirectory
        let selection: ClaudeCodeMCPConfigurationSelection
        do {
            selection = try makeZentaoMCPConfigSelection()
        } catch {
            followUpErrorsByMeeting[meeting.id] = error.localizedDescription
            followUpDiagnosticsByMeeting[meeting.id] = diagnostic(for: error, source: nil, phase: "configuration")
            return
        }
        followUpConfigurationSourcesByMeeting[meeting.id] = selection.source
        let mcpConfigURL = selection.configURL
        Task { [weak self] in
            guard let self else { return }
            do {
                defer { if let mcpConfigURL { try? FileManager.default.removeItem(at: mcpConfigURL) } }
                let result = try await self.zentaoMCPClient.create(todo: todo, meeting: meeting, source: self.defaultModelSource(type: .agent) ?? ModelSource(id: "claude-code", type: .agent, name: "Claude Code", baseURL: ""), runtime: runtime, mcpConfigURL: mcpConfigURL)
                self.updateFollowUp(result)
                self.statusMessage = "已交接任务“\(todo.title)”到禅道。"
            } catch {
                self.statusMessage = "禅道交接失败：\(error.localizedDescription)"
                self.followUpDiagnosticsByMeeting[meeting.id] = self.diagnostic(for: error, source: selection.source, phase: "handoff")
                self.appendDebugLog(category: "禅道", message: "会后待办交接失败：\(error.localizedDescription)", meetingID: meeting.id)
            }
        }
    }

    func handoffAllSelectedMeetingFollowUps() {
        for todo in selectedMeetingFollowUps where todo.status != .handedOff {
            handoffFollowUp(todo)
        }
    }

    private func matchFollowUps(meetingID: Meeting.ID) {
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              let minutes = meetingMinutesArtifacts[meetingID]?.document else {
            followUpErrorsByMeeting[meetingID] = "请先生成会议纪要。"
            return
        }
        guard zentaoConfiguration.enabled else {
            followUpErrorsByMeeting[meetingID] = "未启用禅道 MCP，请在设置 > 外部系统中配置。"
            return
        }
        guard followUpMatchingMeetingIDs.insert(meetingID).inserted else { return }
        followUpErrorsByMeeting[meetingID] = nil
        let runtime = FileManager.default.temporaryDirectory
        let selection: ClaudeCodeMCPConfigurationSelection
        do {
            selection = try makeZentaoMCPConfigSelection()
        } catch {
            followUpMatchingMeetingIDs.remove(meetingID)
            followUpErrorsByMeeting[meetingID] = error.localizedDescription
            followUpDiagnosticsByMeeting[meetingID] = diagnostic(for: error, source: nil, phase: "configuration")
            return
        }
        followUpConfigurationSourcesByMeeting[meetingID] = selection.source
        let mcpConfigURL = selection.configURL
        Task { [weak self] in
            guard let self else { return }
            defer { self.followUpMatchingMeetingIDs.remove(meetingID) }
            do {
                defer { if let mcpConfigURL { try? FileManager.default.removeItem(at: mcpConfigURL) } }
                let result = try await self.zentaoMCPClient.match(meeting: meeting, minutes: minutes, source: self.defaultModelSource(type: .agent) ?? ModelSource(id: "claude-code", type: .agent, name: "Claude Code", baseURL: ""), runtime: runtime, mcpConfigURL: mcpConfigURL)
                self.followUpsByMeeting[meetingID] = result.todos
                self.followUpDiagnosticsByMeeting[meetingID] = nil
                self.persistFollowUps()
                if !result.normalizationWarnings.isEmpty {
                    self.appendDebugLog(
                        category: "禅道",
                        message: "会后待办响应已完成有限归一化：\(result.normalizationWarnings.joined(separator: "；"))",
                        meetingID: meetingID
                    )
                }
                self.statusMessage = "会后待办已根据禅道数据重新生成。"
            } catch {
                self.followUpErrorsByMeeting[meetingID] = error.localizedDescription
                self.followUpDiagnosticsByMeeting[meetingID] = self.diagnostic(for: error, source: selection.source, phase: "matching")
                self.appendDebugLog(category: "禅道", message: "会后待办匹配失败：\(error.localizedDescription)", meetingID: meetingID)
                self.statusMessage = "会后待办匹配失败，可稍后重新生成：\(error.localizedDescription)"
            }
        }
    }

    private func updateFollowUp(_ todo: ZentaoFollowUpTodo) {
        guard var values = followUpsByMeeting[todo.meetingID], let index = values.firstIndex(where: { $0.id == todo.id }) else { return }
        values[index] = todo
        followUpsByMeeting[todo.meetingID] = values
        persistFollowUps()
    }

    private static var followUpsURL: URL {
        ApplicationDataDirectory.child("MeetingFollowUps", isDirectory: true).appendingPathComponent("follow-ups.json")
    }

    private func restoreFollowUps() {
        if let store {
            var restored: [Meeting.ID: [ZentaoFollowUpTodo]] = [:]
            for meeting in meetings {
                if let records = try? store.loadMeetingFollowUps(meetingID: meeting.id), !records.isEmpty {
                    restored[meeting.id] = records.compactMap(Self.followUpTodo(from:))
                }
            }
            if !restored.isEmpty {
                followUpsByMeeting = restored
                return
            }
        }
        guard let data = try? Data(contentsOf: Self.followUpsURL),
              let decoded = try? JSONDecoder().decode([Meeting.ID: [ZentaoFollowUpTodo]].self, from: data) else { return }
        followUpsByMeeting = decoded
        // 兼容旧版本 JSON；成功写入 SQLite 后仍保留 JSON 作为可恢复备份。
        persistFollowUpsToSQLite()
    }

    private func persistFollowUps() {
        persistFollowUpsToSQLite()
        do {
            try FileManager.default.createDirectory(at: Self.followUpsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(followUpsByMeeting)
            try data.write(to: Self.followUpsURL, options: .atomic)
        } catch {
            appendDebugLog(category: "禅道", message: "会后待办保存失败：\(error.localizedDescription)")
        }
    }

    private func persistFollowUpsToSQLite() {
        guard let store else { return }
        do {
            for (meetingID, todos) in followUpsByMeeting {
                try store.replaceMeetingFollowUps(
                    meetingID: meetingID,
                    records: todos.map(Self.followUpRecord(from:))
                )
            }
        } catch {
            appendDebugLog(category: "禅道", message: "SQLite 会后待办保存失败：\(error.localizedDescription)")
        }
    }

    private static func followUpRecord(from todo: ZentaoFollowUpTodo) -> MeetingFollowUpRecord {
        MeetingFollowUpRecord(
            id: todo.id, meetingID: todo.meetingID, title: todo.title,
            projectName: todo.projectName, executionName: todo.executionName,
            ownerName: todo.ownerName, plannedStart: todo.plannedStart,
            plannedEnd: todo.plannedEnd, source: todo.source.rawValue,
            status: todo.status.rawValue, projectID: todo.projectID,
            executionID: todo.executionID, ownerID: todo.ownerID, taskID: todo.taskID,
            errorMessage: todo.errorMessage, matchedAt: todo.status == .matched ? todo.updatedAt : nil,
            handedOffAt: todo.status == .handedOff ? todo.updatedAt : nil, updatedAt: todo.updatedAt
        )
    }

    private static func followUpTodo(from record: MeetingFollowUpRecord) -> ZentaoFollowUpTodo? {
        guard let source = FollowUpSource(rawValue: record.source),
              let status = FollowUpMatchStatus(rawValue: record.status) else { return nil }
        return ZentaoFollowUpTodo(
            id: record.id, meetingID: record.meetingID, title: record.title,
            projectName: record.projectName, executionName: record.executionName,
            ownerName: record.ownerName, plannedStart: record.plannedStart,
            plannedEnd: record.plannedEnd, source: source, status: status,
            projectID: record.projectID, executionID: record.executionID,
            ownerID: record.ownerID, taskID: record.taskID,
            errorMessage: record.errorMessage, updatedAt: record.updatedAt
        )
    }

    private func makeZentaoMCPConfigSelection() throws -> ClaudeCodeMCPConfigurationSelection {
        try zentaoMCPConfigurationResolver.resolve(
            endpoint: zentaoConfiguration.mcpEndpoint,
            transport: zentaoConfiguration.mcpTransport
        )
    }

    private func diagnostic(
        for error: Error,
        source: ClaudeCodeMCPConfigurationSource?,
        phase: String
    ) -> ClaudeCodeDiagnostic {
        var diagnostic: ClaudeCodeDiagnostic
        if let error = error as? ClaudeCodeClientError {
            diagnostic = error.diagnostic
        } else if let error = error as? ZentaoMCPError {
            diagnostic = error.diagnostic
        } else {
            diagnostic = ClaudeCodeDiagnostic(phase: phase, summary: error.localizedDescription)
        }
        diagnostic.phase = phase == "matching" && diagnostic.phase == "process" ? "matching.process" : diagnostic.phase
        if diagnostic.executablePath == nil {
            diagnostic.executablePath = ClaudeCodeClient.executableURL()?.path
        }
        diagnostic.configurationSource = source
        diagnostic.mcpName = "zentao"
        return diagnostic
    }

    private func nonEmpty(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    func createMeeting() -> Meeting.ID? {
        guard ensurePersistenceAvailable(action: "新建会议") else {
            return nil
        }
        let meeting = Meeting(
            id: UUID().uuidString,
            title: "新会议 \(meetings.count + 1)",
            status: .draft,
            captureSource: selectedCaptureSource,
            createdAt: Date()
        )
        guard let store else {
            statusMessage = "本地数据库不可用，不能新建会议。"
            return nil
        }
        do {
            try MeetingCollectionPolicy.insert(meeting, into: &meetings) { meeting in
                try store.upsertMeeting(meeting)
            }
        } catch {
            statusMessage = "会议保存失败：\(error.localizedDescription)"
            return nil
        }
        segmentsByMeeting[meeting.id] = []
        diarizationRunsByMeeting[meeting.id] = []
        diarizationMappingsByMeeting[meeting.id] = []
        selectedMeetingID = meeting.id
        refreshVisibleMeetings()
        exportPreview = ""
        statusMessage = "已创建会议，开始录音后会写入实时片段。"
        return meeting.id
    }

    func updateSelectedMeetingTitle(_ title: String) {
        guard ensurePersistenceAvailable(action: "编辑会议") else {
            return
        }
        guard let selectedMeetingID else {
            statusMessage = "请先选择会议。"
            return
        }
        guard !isMeetingContentLocked(selectedMeetingID) else {
            statusMessage = contentLockMessage(for: selectedMeetingID)
            return
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusMessage = "会议标题不能为空。"
            return
        }
        updateMeeting(id: selectedMeetingID) { meeting in
            meeting.title = trimmed
        }
        refreshVisibleMeetings()
        refreshExportPreview()
        statusMessage = "会议标题已保存。"
    }

    func searchMeetings(query: String) -> [Meeting] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = Self.visibleMeetings(from: meetings, limit: meetings.count)
        guard !query.isEmpty else { return candidates }
        return candidates.filter { meeting in
            let metadata = [meeting.title, meeting.status.displayName, meeting.captureSource.displayName]
            if metadata.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
            if segmentsByMeeting[meeting.id, default: []].contains(where: {
                $0.rawText.localizedCaseInsensitiveContains(query) || $0.finalText.localizedCaseInsensitiveContains(query)
            }) { return true }
            if notesByMeeting[meeting.id, default: []].contains(where: { $0.body.localizedCaseInsensitiveContains(query) }) { return true }
            return meetingMinutesArtifacts[meeting.id]?.displayMarkdown.localizedCaseInsensitiveContains(query) == true
        }
    }

    func loadMoreMeetings() {
        visibleMeetingLimit += Self.meetingPageSize
        refreshVisibleMeetings()
    }

    @discardableResult
    func archiveMeeting(_ meetingID: Meeting.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "归档会议") else {
            return false
        }
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else {
            return false
        }
        guard !isMeetingProtectedFromMutation(meetingID) else {
            statusMessage = "录音或会议纪要生成中，不能归档当前会议。"
            return false
        }
        guard let store else {
            statusMessage = "本地数据库不可用，不能归档会议。"
            return false
        }

        do {
            try store.setMeetingArchived(id: meetingID, isArchived: true)
            guard let index = meetings.firstIndex(where: { $0.id == meetingID }),
                  !meetings[index].isArchived else {
                return false
            }
            meetings[index].isArchived = true
            refreshVisibleMeetings()
            statusMessage = "会议已归档：\(meeting.title)。"
            appendDebugLog(category: "归档", message: "会议已归档。", meetingID: meetingID)
            return true
        } catch {
            statusMessage = "会议归档失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func restoreMeeting(_ meetingID: Meeting.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "恢复会议"),
              let meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.isArchived,
              let store else {
            return false
        }
        do {
            try store.setMeetingArchived(
                id: meetingID,
                isArchived: false
            )
            if let index = meetings.firstIndex(where: { $0.id == meetingID }) {
                meetings[index].isArchived = false
                meetings[index].handoffStatus = .ignored
                meetings[index].handoffStartedAt = nil
                meetings[index].handoffCompletedAt = nil
                meetings[index].handoffContentHash = nil
                meetings[index].handoffError = nil
            }
            refreshVisibleMeetings()
            statusMessage = "会议已恢复：\(meeting.title)。"
            appendDebugLog(category: "归档", message: "会议已从归档恢复。", meetingID: meetingID)
            return true
        } catch {
            statusMessage = "会议恢复失败：\(error.localizedDescription)"
            return false
        }
    }

    func startObservingHandoffChanges() {
        guard handoffChangeObserver == nil else {
            return
        }
        handoffChangeObserver = HandoffChangeObserver { [weak self] in
            Task { @MainActor in
                self?.refreshHandoffStateFromPersistence()
            }
        }
    }

    func refreshHandoffStateFromPersistence() {
        guard let store else {
            return
        }
        do {
            let persistedMeetings = try store.loadMeetings()
            let persistedByID = Dictionary(uniqueKeysWithValues: persistedMeetings.map { ($0.id, $0) })
            for index in meetings.indices {
                guard let persisted = persistedByID[meetings[index].id] else {
                    continue
                }
                let current = meetings[index]
                let taskWasCancelled = persisted.isArchived && isMeetingProtectedFromMutation(current.id)
                if taskWasCancelled {
                    cancelMeetingWorkForExternalArchive(meetingID: current.id)
                }
                if current != persisted {
                    appendDebugLog(
                        category: "同步",
                        message: "检测到外部状态更新：\(current.status.rawValue)/归档=\(current.isArchived) -> \(persisted.status.rawValue)/归档=\(persisted.isArchived)。",
                        meetingID: current.id
                    )
                }
                // The handoff process owns only the confirmed title and archive fields.
                // Keep local recording/transcription state intact unless an active task was cancelled.
                var merged = current
                merged.title = persisted.title
                merged.isArchived = persisted.isArchived
                merged.handoffStatus = persisted.handoffStatus
                merged.handoffStartedAt = persisted.handoffStartedAt
                merged.handoffCompletedAt = persisted.handoffCompletedAt
                merged.handoffContentHash = persisted.handoffContentHash
                merged.handoffError = persisted.handoffError
                if taskWasCancelled {
                    merged.status = .failed
                    merged.minutesGenerationError = "会议已被外部归档，正在生成的会议纪要已取消。"
                }
                meetings[index] = merged
            }
            debugPersistedMeetingsByID = persistedByID
            refreshVisibleMeetings()
            refreshExportPreview()
        } catch {
            statusMessage = "交接状态刷新失败：\(error.localizedDescription)"
        }
    }

    func refreshDebugLogPage() {
        debugLogEntries = debugLogStore.load()
        guard let store else {
            debugPersistedMeetingsByID = [:]
            return
        }
        do {
            let persistedMeetings = try store.loadMeetings()
            debugPersistedMeetingsByID = Dictionary(uniqueKeysWithValues: persistedMeetings.map { ($0.id, $0) })
        } catch {
            statusMessage = "调试状态读取失败：\(error.localizedDescription)"
        }
    }

    func recordUpdateLog(_ message: String) {
        appendDebugLog(category: "更新", message: message)
    }

    private func appendDebugLog(category: String, message: String, meetingID: Meeting.ID? = nil) {
        let entry = AppDebugLogEntry(category: category, message: message, meetingID: meetingID)
        do {
            try debugLogStore.append(entry)
            debugLogEntries.insert(entry, at: 0)
            if debugLogEntries.count > 500 {
                debugLogEntries.removeLast(debugLogEntries.count - 500)
            }
        } catch {
            statusMessage = "调试日志写入失败：\(error.localizedDescription)"
        }
    }

    private func cancelMeetingWorkForExternalArchive(meetingID: Meeting.ID) {
        if meetingMinutesGenerationTasks[meetingID] != nil {
            let imagesByNote = Dictionary(grouping: noteImagesByMeeting[meetingID, default: []], by: \.noteID)
            let notes = notesByMeeting[meetingID, default: []].map {
                MeetingNoteContent(note: $0, images: imagesByNote[$0.id, default: []])
            }
            setMeetingNoteImageVisionStatus(notes, status: .pending)
        }
        postprocessingTasks[meetingID]?.cancel()
        postprocessingTasks.removeValue(forKey: meetingID)
        meetingMinutesGenerationTasks[meetingID]?.cancel()
        meetingMinutesGenerationTasks.removeValue(forKey: meetingID)
        postprocessingMeetingIDs.remove(meetingID)
        generatingMeetingMinutesIDs.remove(meetingID)
        _ = setPostprocessRecoveryPending(false, meetingID: meetingID)
        appendDebugLog(category: "归档", message: "检测到外部归档，已取消正在运行的会议任务。", meetingID: meetingID)
    }

    @discardableResult
    func deleteMeeting(_ meetingID: Meeting.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "删除会议") else {
            return false
        }
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else {
            return false
        }
        guard !isMeetingProtectedFromMutation(meetingID) else {
            statusMessage = "录音、会议纪要或 AI 分析进行中，不能删除当前会议。"
            return false
        }

        guard let store else {
            statusMessage = "本地数据库不可用，不能删除会议。"
            return false
        }
        do {
            try store.deleteMeeting(id: meetingID)
            try store.detachWorkItemsFromMeeting(meetingID: meetingID)
            let audioDeletionError = deleteMeetingAudioDirectory(for: meeting)
            meetings.removeAll { $0.id == meetingID }
            segmentsByMeeting.removeValue(forKey: meetingID)
            notesByMeeting.removeValue(forKey: meetingID)
            noteImagesByMeeting.removeValue(forKey: meetingID)
            diarizationRunsByMeeting.removeValue(forKey: meetingID)
            diarizationMappingsByMeeting.removeValue(forKey: meetingID)
            meetingMinutesArtifacts.removeValue(forKey: meetingID)
            workItems = (try? store.loadWorkItems()) ?? workItems.filter { $0.sourceMeetingID != meetingID }
            recentlyCompletedMeetingIDs.remove(meetingID)
            if selectedMeetingID == meetingID {
                selectedMeetingID = nil
            }
            refreshVisibleMeetings()
            refreshExportPreview()
            if let audioDeletionError {
                statusMessage = "会议已删除，但音频目录清理失败：\(audioDeletionError.localizedDescription)"
            } else {
                statusMessage = "会议已删除：\(meeting.title)。"
            }
            return true
        } catch {
            statusMessage = "会议删除失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func addMeetingNote(body: String = "") -> MeetingNote.ID? {
        guard ensurePersistenceAvailable(action: "新增笔记"), let meetingID = selectedMeetingID, let store else {
            return nil
        }
        guard !isMeetingContentLocked(meetingID) else {
            statusMessage = "当前会议暂不可编辑笔记。"
            return nil
        }
        let note = MeetingNote(meetingID: meetingID, body: body)
        do {
            try store.upsertMeetingNote(note)
            notesByMeeting[meetingID, default: []].append(note)
            invalidateMeetingMinutesArtifact(for: meetingID)
            statusMessage = "笔记已新增。"
            return note.id
        } catch {
            statusMessage = "笔记新增失败：(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func updateMeetingNote(noteID: MeetingNote.ID, body: String) -> Bool {
        guard ensurePersistenceAvailable(action: "保存笔记"), let store else {
            return false
        }
        guard let meetingID = notesByMeeting.first(where: { $0.value.contains(where: { $0.id == noteID }) })?.key,
              !isMeetingContentLocked(meetingID),
              let index = notesByMeeting[meetingID]?.firstIndex(where: { $0.id == noteID }) else {
            statusMessage = "当前会议暂不可编辑笔记。"
            return false
        }
        var note = notesByMeeting[meetingID]![index]
        note.body = body
        note.updatedAt = Date()
        do {
            try store.upsertMeetingNote(note)
            notesByMeeting[meetingID]![index] = note
            invalidateMeetingMinutesArtifact(for: meetingID)
            return true
        } catch {
            statusMessage = "笔记保存失败：(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func setMeetingNoteIncluded(noteID: MeetingNote.ID, includeInMinutes: Bool) -> Bool {
        guard ensurePersistenceAvailable(action: "更新笔记设置"), let store else {
            return false
        }
        guard let meetingID = notesByMeeting.first(where: { $0.value.contains(where: { $0.id == noteID }) })?.key,
              !isMeetingContentLocked(meetingID),
              let index = notesByMeeting[meetingID]?.firstIndex(where: { $0.id == noteID }) else {
            statusMessage = "当前会议暂不可编辑笔记。"
            return false
        }
        var note = notesByMeeting[meetingID]![index]
        note.includeInMinutes = includeInMinutes
        note.updatedAt = Date()
        do {
            try store.upsertMeetingNote(note)
            notesByMeeting[meetingID]![index] = note
            invalidateMeetingMinutesArtifact(for: meetingID)
            return true
        } catch {
            statusMessage = "笔记设置保存失败：(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func deleteMeetingNote(noteID: MeetingNote.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "删除笔记"), let store else {
            return false
        }
        guard let meetingID = notesByMeeting.first(where: { $0.value.contains(where: { $0.id == noteID }) })?.key,
              !isMeetingContentLocked(meetingID) else {
            statusMessage = "当前会议暂不可编辑笔记。"
            return false
        }
        do {
            try store.deleteMeetingNote(id: noteID)
            notesByMeeting[meetingID]?.removeAll { $0.id == noteID }
            noteImagesByMeeting[meetingID]?.removeAll { $0.noteID == noteID }
            invalidateMeetingMinutesArtifact(for: meetingID)
            statusMessage = "笔记已删除。"
            return true
        } catch {
            statusMessage = "笔记删除失败：(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func addMeetingNoteImage(
        noteID: MeetingNote.ID,
        filename: String,
        mimeType: String,
        originalData: Data,
        thumbnailData: Data
    ) -> MeetingNoteImage.ID? {
        guard ensurePersistenceAvailable(action: "保存笔记图片"), let store else {
            return nil
        }
        guard let meetingID = notesByMeeting.first(where: { $0.value.contains(where: { $0.id == noteID }) })?.key,
              !isMeetingContentLocked(meetingID) else {
            statusMessage = "当前会议暂不可编辑笔记。"
            return nil
        }
        let image = MeetingNoteImage(
            noteID: noteID,
            filename: filename,
            mimeType: mimeType,
            originalData: originalData,
            thumbnailData: thumbnailData,
            sha256: Self.sha256(originalData)
        )
        do {
            try store.upsertMeetingNoteImage(image)
            noteImagesByMeeting[meetingID, default: []].append(image)
            invalidateMeetingMinutesArtifact(for: meetingID)
            statusMessage = "笔记图片已保存。"
            return image.id
        } catch {
            statusMessage = "笔记图片保存失败：(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func deleteMeetingNoteImage(imageID: MeetingNoteImage.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "删除笔记图片"), let store else {
            return false
        }
        guard let meetingID = noteImagesByMeeting.first(where: { $0.value.contains(where: { $0.id == imageID }) })?.key,
              !isMeetingContentLocked(meetingID) else {
            statusMessage = "当前会议暂不可编辑笔记。"
            return false
        }
        do {
            try store.deleteMeetingNoteImage(id: imageID)
            noteImagesByMeeting[meetingID]?.removeAll { $0.id == imageID }
            invalidateMeetingMinutesArtifact(for: meetingID)
            return true
        } catch {
            statusMessage = "笔记图片删除失败：(error.localizedDescription)"
            return false
        }
    }

    func loadMeetingNoteContents(
        meetingID: Meeting.ID,
        includeOriginalData: Bool
    ) throws -> [MeetingNoteContent] {
        guard let store else {
            throw AppStatePersistenceError.unavailable
        }
        let (notes, images) = try store.loadMeetingNotes(
            meetingID: meetingID,
            includeOriginalData: includeOriginalData
        )
        if !includeOriginalData {
            notesByMeeting[meetingID] = notes
            noteImagesByMeeting[meetingID] = images
        }
        let imagesByNote = Dictionary(grouping: images, by: \.noteID)
        return notes
            .sorted { $0.createdAt < $1.createdAt }
            .map { MeetingNoteContent(note: $0, images: imagesByNote[$0.id, default: []]) }
    }

    private func persistMeetingNoteVisionResults(_ results: [MeetingNoteVisionResult]) {
        guard let store else { return }
        for result in results {
            do {
                try store.updateMeetingNoteImageVision(
                    id: result.imageID,
                    status: .completed,
                    text: result.text,
                    model: result.model,
                    promptVersion: result.promptVersion
                )
                for meetingID in noteImagesByMeeting.keys {
                    guard let index = noteImagesByMeeting[meetingID]?.firstIndex(where: { $0.id == result.imageID }) else {
                        continue
                    }
                    noteImagesByMeeting[meetingID]![index].visionStatus = .completed
                    noteImagesByMeeting[meetingID]![index].visionText = result.text
                    noteImagesByMeeting[meetingID]![index].visionModel = result.model
                    noteImagesByMeeting[meetingID]![index].visionPromptVersion = result.promptVersion
                    noteImagesByMeeting[meetingID]![index].visionUpdatedAt = Date()
                    noteImagesByMeeting[meetingID]![index].visionError = nil
                    break
                }
            } catch {
                statusMessage = "图片识别结果保存失败：(error.localizedDescription)"
            }
        }
    }

    private func persistMeetingNoteVisionFailures(_ failures: [MeetingNoteVisionFailure]) {
        guard let store else { return }
        for failure in failures {
            do {
                try store.updateMeetingNoteImageVision(
                    id: failure.imageID,
                    status: .failed,
                    text: "",
                    error: failure.reason
                )
                for meetingID in noteImagesByMeeting.keys {
                    guard let index = noteImagesByMeeting[meetingID]?.firstIndex(where: { $0.id == failure.imageID }) else {
                        continue
                    }
                    noteImagesByMeeting[meetingID]![index].visionStatus = .failed
                    noteImagesByMeeting[meetingID]![index].visionText = ""
                    noteImagesByMeeting[meetingID]![index].visionUpdatedAt = Date()
                    noteImagesByMeeting[meetingID]![index].visionError = failure.reason
                    break
                }
            } catch {
                statusMessage = "图片识别失败原因保存失败：\(error.localizedDescription)"
            }
        }
    }

    private func setMeetingNoteImageVisionStatus(
        _ notes: [MeetingNoteContent],
        status: MeetingNoteVisionStatus,
        error: String? = nil
    ) {
        guard let store else { return }
        for image in notes.filter(\.note.includeInMinutes).flatMap(\.images) {
            do {
                try store.updateMeetingNoteImageVision(
                    id: image.id,
                    status: status,
                    text: status == .failed ? "" : image.visionText,
                    model: image.visionModel,
                    promptVersion: image.visionPromptVersion,
                    error: error
                )
                for meetingID in noteImagesByMeeting.keys {
                    guard let index = noteImagesByMeeting[meetingID]?.firstIndex(where: { $0.id == image.id }) else {
                        continue
                    }
                    noteImagesByMeeting[meetingID]![index].visionStatus = status
                    noteImagesByMeeting[meetingID]![index].visionError = error
                    break
                }
            } catch {
                statusMessage = "图片识别状态保存失败：(error.localizedDescription)"
            }
        }
    }

    private func invalidateMeetingMinutesArtifact(for meetingID: Meeting.ID) {
        guard meetingMinutesArtifacts[meetingID] != nil else { return }
        updateMeeting(id: meetingID) {
            if $0.status != .processing {
                $0.minutesGenerationError = "会议笔记已修改，请重新生成会议纪要。"
            }
        }
        if selectedMeetingID == meetingID {
            statusMessage = "会议笔记已修改，已保留会议纪要；重新生成后会更新内容。"
        }
    }

    func updateSelectedCaptureSource(_ source: CaptureSource) {
        let source = Self.normalizedCaptureSource(source)
        selectedCaptureSource = source
        updateSelectedMeeting { meeting in
            meeting.captureSource = source
        }
        if recordingStartupState == .failed {
            recordingStartupState = .idle
            recordingStartupError = nil
            canSwitchFailedStartToMicrophone = false
        }
        refreshPermissionStatus()
        statusMessage = "采集来源已切换为：\(source.displayName)。"
    }

    func updateSelectedMicrophoneDevice(_ deviceID: String) {
        guard activeRecordingMeetingID == nil,
              !isCaptureTransitioning,
              let device = microphoneDevices.first(where: { $0.id == deviceID }) else {
            return
        }
        selectedMicrophoneDeviceID = device.id
        persistAppSetting(AppSettingKey.microphoneDeviceID, value: device.id)
        statusMessage = "录音麦克风已切换为：\(device.name)。"
    }

    func refreshMicrophoneDevices() {
        let preferredDeviceID = selectedMicrophoneDeviceID.isEmpty ? nil : selectedMicrophoneDeviceID
        refreshMicrophoneDevices(preferredDeviceID: preferredDeviceID)
        if let selectedMicrophoneDevice {
            statusMessage = "已刷新麦克风设备，当前使用：\(selectedMicrophoneDevice.name)。"
        } else {
            statusMessage = "未找到可用麦克风。"
        }
    }

    func startRecordingPreview() {
        guard ensurePersistenceAvailable(action: "开始录音") else {
            return
        }
        guard !isCaptureTransitioning else {
            statusMessage = "录音状态正在切换，请稍候。"
            return
        }
        if recordingStartupState == .paused {
            resumeRecordingPreview()
            return
        }
        guard activeCapture == nil else {
            statusMessage = "录音已经在进行中。"
            return
        }
        guard let recordingMeetingID = selectedMeetingID,
              let meeting = meetings.first(where: { $0.id == recordingMeetingID }) else {
            setRecordingStartFailure("录音未开始：请先选择会议。", canSwitchToMicrophone: false)
            return
        }
        guard !isMeetingContentLocked(recordingMeetingID) else {
            statusMessage = contentLockMessage(for: recordingMeetingID)
            return
        }
        let restartDecision = RecordingRestartPolicy.validate(
            meeting: meeting,
            existingSegmentCount: segmentsByMeeting[recordingMeetingID, default: []].count
        )
        guard restartDecision.isAccepted else {
            setRecordingStartFailure(
                restartDecision.reason ?? "当前会议已有转写记录，请新建会议后再录音。",
                canSwitchToMicrophone: false
            )
            return
        }

        recordingStartupState = .starting
        recordingStartupError = nil
        canSwitchFailedStartToMicrophone = false
        inputLevel = 0
        recordingElapsedMs = 0
        refreshPermissionStatus()
        let preflight = CaptureStartPreflight.evaluate(
            source: selectedCaptureSource,
            snapshot: permissionSnapshot
        )
        if case .blocked(let block) = preflight {
            updateSelectedMeeting { meeting in
                meeting.status = .draft
            }
            setRecordingStartFailure(block.message, canSwitchToMicrophone: block.canSwitchToMicrophone)
            return
        }

        let source = selectedCaptureSource
        activeRecordingMeetingID = recordingMeetingID
        liveRecordingOffsetMs = 0
        liveChunkAccumulator.reset()
        captureCallbackBuffer.reset()
        unresolvedTranscriptionCounts[recordingMeetingID] = 0
        do {
            try prepareMeetingAudioWriter()
        } catch {
            activeRecordingMeetingID = nil
            setRecordingStartFailure("录音未开始：会议音频文件创建失败：\(error.localizedDescription)", canSwitchToMicrophone: false)
            return
        }
        statusMessage = "正在预热转写模型。"

        beginCaptureStartup(meetingID: recordingMeetingID, source: source, resuming: false)
    }

    private func beginCaptureStartup(meetingID: Meeting.ID, source: CaptureSource, resuming: Bool) {
        let capture = makeCaptureSession(for: source)
        let captureID = UUID()
        activeCaptureID = captureID
        isResumingCapture = resuming
        captureCallbackBuffer = CaptureCallbackBuffer()
        activeCapture = capture
        recordingStartupTask = Task {
            do {
                guard activeCaptureID == captureID, !Task.isCancelled else { return }
                try await warmUpRealtimeModels()
                guard activeCaptureID == captureID, !Task.isCancelled else { return }
                statusMessage = "模型预热完成，正在启动\(source.displayName)采集。"
                try await capture.start(callbacks: makeAudioCaptureCallbacks(captureID: captureID))
                guard activeCaptureID == captureID, !Task.isCancelled else {
                    // 某些采集器不会响应任务取消；迟到启动只清理它自己。
                    await capture.stop()
                    return
                }
                updateMeeting(id: meetingID) { meeting in
                    meeting.status = .recording
                    meeting.captureSource = source
                    MeetingRecordingTimeline.beginInterval(for: &meeting, at: Date())
                }
                recordingStartupTask = nil
                recordingStartupState = .recording
                recordingStartupError = nil
                canSwitchFailedStartToMicrophone = false
                pausedCaptureSource = nil
                statusMessage = "\(source.displayName)采集中。"
            } catch {
                await capture.stop()
                guard activeCaptureID == captureID else { return }
                activeCaptureID = nil
                activeCapture = nil
                recordingStartupTask = nil
                captureCallbackBuffer.reset()
                inputLevel = 0
                let message = error is RecordingStartupError
                    ? error.localizedDescription
                    : RecordingStartupFailureMessage.captureStart(source: source, detail: errorDescription(from: error))
                if resuming {
                    recordingStartupState = .paused
                    recordingStartupError = message
                    statusMessage = message
                } else {
                    activeRecordingMeetingID = nil
                    finishMeetingAudioWriter()
                    updateMeeting(id: meetingID) { $0.status = .draft }
                    setRecordingStartFailure(message, canSwitchToMicrophone: false)
                }
            }
        }
    }

    func cancelRecordingStartup() {
        guard recordingStartupState == .starting, activeCaptureID != nil else { return }
        let capture = activeCapture
        let resuming = isResumingCapture
        // 先失效身份，再取消任务和设备；此后旧任务和回调均不能写入当前会话。
        activeCaptureID = nil
        recordingStartupTask?.cancel()
        recordingStartupTask = nil
        activeCapture = nil
        captureCallbackBuffer.reset()
        recordingStartupError = nil
        canSwitchFailedStartToMicrophone = false
        inputLevel = 0
        if resuming {
            recordingStartupState = .paused
            statusMessage = "已取消继续录音，原录音保持暂停。"
        } else {
            finishMeetingAudioWriter()
            activeRecordingMeetingID = nil
            recordingElapsedMs = 0
            recordingStartupState = .idle
            statusMessage = "已取消启动录音。"
        }
        Task { await capture?.stop() }
    }

    func refreshPermissionStatus() {
        permissionSnapshot = recordingDependencies.permissions?() ?? CapturePermissionSnapshot(
            microphone: permissionService.microphoneStatus(),
            screenRecording: permissionService.screenRecordingStatus()
        )
    }

    func permissionGuidance(for source: CaptureSource? = nil) -> CapturePermissionGuidance {
        CapturePermissionGuidance(
            requirement: CapturePermissionRequirement(source: source ?? selectedCaptureSource),
            microphone: permissionSnapshot.microphone,
            screenRecording: permissionSnapshot.screenRecording
        )
    }

    func requestMicrophonePermission() {
        statusMessage = "正在请求麦克风权限。"
        Task {
            let granted = await permissionService.requestMicrophoneAccess()
            refreshPermissionStatus()
            statusMessage = granted ? "麦克风已授权。" : "麦克风未授权，请在系统设置中允许会小纪使用麦克风。"
        }
    }

    func requestScreenRecordingPermission() {
        refreshPermissionStatus()
        switch ScreenRecordingPermissionRequestPolicy.evaluate(status: permissionSnapshot.screenRecording) {
        case .alreadyAuthorized(let message):
            statusMessage = message
        case .requestSystemPrompt:
            _ = permissionService.requestScreenRecordingAccess()
            refreshPermissionStatus()
            if permissionSnapshot.screenRecording == .authorized {
                statusMessage = "屏幕录制已授权，不需要再次授权。"
            } else {
                statusMessage = "请在系统设置中允许会小纪使用屏幕录制，授权后退出并重新打开会小纪。"
            }
        }
    }

    func openPermissionSettings(for permission: CapturePermissionKind) {
        let opened = NSWorkspace.shared.open(permissionService.settingsURL(for: permission))
        if !opened {
            NSWorkspace.shared.open(permissionService.fallbackSettingsURL)
        }
    }

    func switchFailedStartToMicrophone() {
        updateSelectedCaptureSource(.microphone)
        statusMessage = "已切换为麦克风录制，请再次点击开始。"
    }

    func setRecordingStartFailure(_ message: String, canSwitchToMicrophone: Bool) {
        recordingStartupState = .failed
        recordingStartupError = message
        canSwitchFailedStartToMicrophone = canSwitchToMicrophone
        statusMessage = message
        inputLevel = 0
    }

    func pauseRecordingPreview() {
        guard !isCaptureTransitioning else {
            statusMessage = "录音状态正在切换，请稍候。"
            return
        }
        guard recordingStartupState == .recording else {
            statusMessage = "当前没有正在进行的录音可暂停。"
            return
        }
        let capture = activeCapture
        isCaptureTransitionInFlight = true
        isStoppingCapture = true
        activeCapture = nil
        pausedCaptureSource = selectedCaptureSource
        if let activeRecordingMeetingID {
            let pausedAt = Date()
            updateMeeting(id: activeRecordingMeetingID) { meeting in
                meeting.status = .paused
                MeetingRecordingTimeline.closeInterval(
                    for: &meeting,
                    at: pausedAt
                )
            }
        }
        recordingStartupState = .paused
        recordingStartupError = nil
        canSwitchFailedStartToMicrophone = false
        inputLevel = 0
        statusMessage = "录音已暂停。"
        Task {
            defer {
                isStoppingCapture = false
                isCaptureTransitionInFlight = false
            }
            await capture?.stop()
            drainCaptureCallbackBuffer()
            flushLiveChunkAccumulator()
            if let activeRecordingMeetingID {
                await waitForPendingTranscriptionWrites(meetingID: activeRecordingMeetingID)
            }
            activeCaptureID = nil
            // pause 后立刻把 WAV header + PCM 落盘，避免硬崩后留下头字段过期的 WAV。
            do {
                try meetingAudioWriters?.flush()
            } catch {
                statusMessage = "暂停时音频落盘失败：\(error.localizedDescription)"
            }
        }
    }

    func resumeRecordingPreview() {
        guard ensurePersistenceAvailable(action: "继续录音") else {
            return
        }
        guard !isCaptureTransitioning else {
            statusMessage = "录音状态正在切换，请稍候。"
            return
        }
        guard recordingStartupState == .paused else {
            startRecordingPreview()
            return
        }
        guard activeCapture == nil else {
            statusMessage = "录音已经在进行中。"
            return
        }
        guard let recordingMeetingID = activeRecordingMeetingID else {
            setRecordingStartFailure("继续录音失败：找不到当前录音会议。", canSwitchToMicrophone: false)
            return
        }

        let source = pausedCaptureSource ?? selectedCaptureSource
        recordingStartupState = .starting
        recordingStartupError = nil
        canSwitchFailedStartToMicrophone = false
        inputLevel = 0
        refreshPermissionStatus()
        let preflight = CaptureStartPreflight.evaluate(
            source: source,
            snapshot: permissionSnapshot
        )
        if case .blocked(let block) = preflight {
            recordingStartupState = .paused
            recordingStartupError = block.message
            canSwitchFailedStartToMicrophone = block.canSwitchToMicrophone
            statusMessage = block.message
            return
        }

        guard let meetingAudioWriters else {
            recordingStartupState = .paused
            recordingStartupError = "继续录音失败：找不到当前会议的音频写入器。"
            statusMessage = recordingStartupError ?? "继续录音失败。"
            return
        }
        liveRecordingOffsetMs = meetingAudioWriters.mixedDurationMs
        liveChunkAccumulator.reset()
        captureCallbackBuffer.reset()
        isStoppingCapture = false
        statusMessage = "正在继续录音，预热转写模型。"

        beginCaptureStartup(meetingID: recordingMeetingID, source: source, resuming: true)
    }

    func stopRecordingPreview() {
        if recordingStartupState == .starting {
            cancelRecordingStartup()
            return
        }
        guard !isCaptureTransitioning else {
            statusMessage = "录音状态正在切换，请稍候。"
            return
        }
        guard recordingStartupState == .recording || recordingStartupState == .paused else {
            statusMessage = "当前没有正在进行的录音可停止。"
            return
        }
        let capture = activeCapture
        let stoppingMeetingID = activeRecordingMeetingID
        isCaptureTransitionInFlight = true
        isStoppingCapture = true
        activeCapture = nil
        let stoppedAt = Date()
        if let stoppingMeetingID {
            updateMeeting(id: stoppingMeetingID) { meeting in
                meeting.status = .processing
                MeetingRecordingTimeline.endInterval(
                    for: &meeting,
                    at: stoppedAt
                )
            }
            postprocessingMeetingIDs.insert(stoppingMeetingID)
            recentlyCompletedMeetingIDs.remove(stoppingMeetingID)
        }
        inputLevel = 0
        recordingStartupState = .idle
        recordingStartupError = nil
        canSwitchFailedStartToMicrophone = false
        pausedCaptureSource = nil
        statusMessage = "录音已停止，正在保存录音和实时记录。"
        Task {
            defer {
                isStoppingCapture = false
                isCaptureTransitionInFlight = false
            }
            await capture?.stop()
            drainCaptureCallbackBuffer()
            flushLiveChunkAccumulator()
            activeCaptureID = nil
            if let stoppingMeetingID {
                await waitForPendingTranscriptionWrites(meetingID: stoppingMeetingID)
            }
            finishMeetingAudioWriter()
            activeRecordingMeetingID = nil
            if let stoppingMeetingID {
                // 采集和音频保存已完成；后台 ASR 不再占用录音切换锁。
                recordingFinalizationTasks[stoppingMeetingID] = Task {
                    await waitForPendingLiveTranscription(meetingID: stoppingMeetingID)
                    recordingFinalizationTasks[stoppingMeetingID] = nil
                    finalizeStoppedMeeting(meetingID: stoppingMeetingID)
                }
            } else {
                statusMessage = "录音已停止。录音文件已保存，可在会议详情回放。"
            }
        }
    }

    func transcribeMockAudioWithDefaultASR() {
        guard let selectedMeetingID else {
            statusMessage = "请先选择会议。"
            return
        }
        guard !isMeetingContentLocked(selectedMeetingID) else {
            statusMessage = contentLockMessage(for: selectedMeetingID)
            return
        }
        guard let source = defaultModelSource(type: .asr) else {
            statusMessage = "请先配置默认转写模型。"
            return
        }
        guard source.baseURL.hasPrefix("mock://") || !source.baseURL.contains("example.com") else {
            statusMessage = "默认转写服务还是示例地址，请先在模型配置中填写真实 baseURL。"
            return
        }

        let sequence = (segmentsByMeeting[selectedMeetingID]?.count ?? 0) + 1
        let chunk = AudioChunk(
            sequence: sequence,
            startMs: sequence * 2_000,
            endMs: sequence * 2_000 + 1_600,
            samples: [0.0, 0.2, -0.2, 0.1, 0.0],
            format: AudioFormatDescription(sampleRate: 16_000, channels: 1)
        )

        updateSelectedMeeting { meeting in
            meeting.status = .processing
        }
        statusMessage = "正在调用默认 ASR 模型转写模拟音频。"

        Task {
            do {
                let asr: ASRSegment
                if source.baseURL.hasPrefix("mock://") {
                    asr = try await MockASRClient(text: "这是一次模拟音频转写").transcribe(chunk: chunk)
                } else {
                    asr = try await OpenAICompatibleASRClient(
                        source: source,
                        uploader: URLSessionDataUploader(session: HTTPSessionFactory.asr())
                    ).transcribe(chunk: chunk)
                }
                _ = try appendASRSegment(asr, meetingID: selectedMeetingID, sequence: sequence)
                updateMeeting(id: selectedMeetingID) { meeting in
                    meeting.status = .done
                }
                statusMessage = "ASR 转写完成，已写入会议记录。"
            } catch {
                updateMeeting(id: selectedMeetingID) { meeting in
                    meeting.status = .failed
                }
                statusMessage = "ASR 转写失败：\(error.localizedDescription)"
            }
        }
    }

    func retranscribeSelectedMeetingFromRecording() {
        guard ensurePersistenceAvailable(action: "录音重新转写") else {
            return
        }
        guard !isCaptureTransitioning else {
            statusMessage = "录音正在收尾，请等待音频保存完成后再重新转写。"
            return
        }
        guard recordingRetranscriptionTask == nil else {
            statusMessage = "录音重新转写正在进行中。"
            return
        }
        guard activeCapture == nil,
              recordingStartupState != .starting,
              recordingStartupState != .recording,
              recordingStartupState != .paused else {
            statusMessage = "录音进行中，不能重新转写。"
            return
        }
        guard let selectedMeetingID,
              let meeting = meetings.first(where: { $0.id == selectedMeetingID }) else {
            statusMessage = "请先选择会议。"
            return
        }
        guard !isMeetingAudioImporting(selectedMeetingID) else {
            statusMessage = "音频导入进行中，不能重新转写。"
            return
        }
        guard !isMeetingContentLocked(selectedMeetingID) else {
            statusMessage = contentLockMessage(for: selectedMeetingID)
            return
        }
        guard !postprocessingMeetingIDs.contains(selectedMeetingID) else {
            statusMessage = "当前会议正在生成会议纪要，请等待完成。"
            return
        }
        guard let audioFilePath = meeting.audioFilePath,
              FileManager.default.fileExists(atPath: audioFilePath) else {
            statusMessage = "当前会议没有可用的完整录音。"
            return
        }
        guard let asrSource = defaultModelSource(type: .asr),
              asrSource.baseURL.hasPrefix("mock://") || !asrSource.baseURL.contains("example.com") else {
            statusMessage = "请先配置可用的默认 ASR 服务。"
            return
        }

        recordingRetranscriptionTask = Task {
            await retranscribeMeetingFromRecording(
                meetingID: selectedMeetingID,
                audioFilePath: audioFilePath,
                asrSource: asrSource
            )
        }
    }

    func stopSelectedRecordingRetranscription() {
        guard isRecordingRetranscriptionSelectedMeeting else {
            statusMessage = "当前没有正在进行的录音重新转写。"
            return
        }
        statusMessage = "正在停止录音重新转写。"
        recordingRetranscriptionTask?.cancel()
    }

    func updateSegmentText(segmentID: TranscriptSegment.ID, text: String) {
        guard let selectedMeetingID, !isMeetingContentLocked(selectedMeetingID) else {
            statusMessage = selectedMeetingID.map { contentLockMessage(for: $0) } ?? "请先选择会议。"
            return
        }
        updateSegment(segmentID: segmentID) { segment in
            segment.finalText = text
            segment.isManual = true
            segment.manualReason = "手工编辑文本"
        }
        refreshExportPreview()
    }

    func renameSegment(segmentID: TranscriptSegment.ID, to personName: String) {
        guard let selectedMeetingID, !isMeetingContentLocked(selectedMeetingID) else {
            statusMessage = selectedMeetingID.map { contentLockMessage(for: $0) } ?? "请先选择会议。"
            return
        }
        let trimmedName = personName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            return
        }
        let person = findOrCreatePerson(named: trimmedName)
        updateSegment(segmentID: segmentID) { segment in
            segment = applyManualSpeakerName(
                to: segment,
                personID: person.id,
                personName: person.displayName
            )
        }
        refreshExportPreview()
        statusMessage = "已把片段改名为：\(trimmedName)。"
    }

    func renameSegments(segmentIDs: [TranscriptSegment.ID], to personName: String) {
        guard let selectedMeetingID, !isMeetingContentLocked(selectedMeetingID) else {
            statusMessage = selectedMeetingID.map { contentLockMessage(for: $0) } ?? "请先选择会议。"
            return
        }
        let trimmedName = personName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            return
        }
        let person = findOrCreatePerson(named: trimmedName)
        var renamedCount = 0
        for segmentID in segmentIDs {
            updateSegment(segmentID: segmentID) { segment in
                segment = applyManualSpeakerName(
                    to: segment,
                    personID: person.id,
                    personName: person.displayName
                )
                renamedCount += 1
            }
        }
        refreshExportPreview()
        statusMessage = "已把 \(renamedCount) 个片段改名为：\(trimmedName)。"
    }

    /// 保存当前会议的人工 speaker mapping，并把对应音频片段补录到长期声纹库。
    func renameDiarizedSpeakerForCurrentMeeting(
        automaticLabel: String,
        currentLabel: String,
        to name: String
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let meetingID = selectedMeetingID else {
            statusMessage = "请先选择会议。"
            return
        }
        guard !isMeetingContentLocked(meetingID) else {
            statusMessage = contentLockMessage(for: meetingID)
            return
        }
        guard automaticLabel != DiarizationApplication.multiTrackOverlapLabel else {
            statusMessage = "多人重叠片段不能批量归属，请逐句确认。"
            return
        }
        guard var mapping = diarizationMappingsByMeeting[meetingID, default: []]
            .first(where: { $0.speakerLabel == currentLabel }) else {
            statusMessage = "当前发言人不是可追溯的匿名分离结果，请逐句修改。"
            return
        }
        let person = findOrCreatePerson(named: trimmed)

        mapping.speakerLabel = trimmed
        mapping.personID = person.id
        mapping.personName = person.displayName
        mapping.isManual = true
        upsertDiarizationSpeakerMapping(mapping)

        var changedCount = 0
        for segment in segmentsByMeeting[meetingID, default: []] where
            segment.autoSpeakerLabel == automaticLabel || segment.speakerLabel == currentLabel {
            updateSegment(segmentID: segment.id) { current in
                current = applyManualSpeakerName(
                    to: current,
                    personID: person.id,
                    personName: person.displayName
                )
                changedCount += 1
            }
        }
        refreshExportPreview()
        statusMessage = "已将本次会议的 \(automaticLabel) 改为 \(trimmed)，并更新 \(changedCount) 个历史片段。"
    }

    func refreshExportPreview() {
        guard let selectedMeeting else {
            exportPreview = ""
            return
        }
        exportPreview = MarkdownExporter().export(meeting: selectedMeeting, segments: selectedSegments, version: transcriptExportVersion)
    }

    func chooseTranscriptFileForImport(onImported: @escaping (Meeting.ID) -> Void) {
        guard ensurePersistenceAvailable(action: "导入转写记录") else { return }
        let panel = NSOpenPanel()
        panel.title = "导入转写记录"
        panel.prompt = "导入"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            .text,
            UTType(filenameExtension: "md"),
            UTType(filenameExtension: "srt"),
            UTType(filenameExtension: "vtt")
        ].compactMap { $0 }
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isAccessing = url.startAccessingSecurityScopedResource()
                defer {
                    if isAccessing {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    let values = try url.resourceValues(forKeys: [
                        .fileSizeKey,
                        .contentModificationDateKey,
                        .creationDateKey
                    ])
                    if let fileSize = values.fileSize,
                       fileSize > TranscriptImportParser.maximumFileSize {
                        throw TranscriptImportError.fileTooLarge(
                            maximumBytes: TranscriptImportParser.maximumFileSize
                        )
                    }
                    var encoding = String.Encoding.utf8
                    let content = try String(contentsOf: url, usedEncoding: &encoding)
                    let title = url.deletingPathExtension().lastPathComponent
                    if let meetingID = self.importTranscript(
                        title: title,
                        content: content,
                        fileExtension: url.pathExtension,
                        meetingDate: values.contentModificationDate ?? values.creationDate
                    ) {
                        onImported(meetingID)
                    }
                } catch {
                    self.statusMessage = "转写记录导入失败：\(error.localizedDescription)"
                }
            }
        }
    }

    @discardableResult
    func importTranscript(
        title: String,
        content: String,
        fileExtension: String? = nil,
        meetingDate: Date? = nil,
        importedAt: Date = Date()
    ) -> Meeting.ID? {
        guard ensurePersistenceAvailable(action: "导入转写记录"), let store else { return nil }
        do {
            let records = try TranscriptImportParser.parse(content, fileExtension: fileExtension)
            let meetingID = UUID().uuidString
            let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let startedAt = meetingDate ?? importedAt
            let durationMs = records.map(\.endMs).max() ?? 1
            let meeting = Meeting(
                id: meetingID,
                title: normalizedTitle.isEmpty ? "导入会议" : normalizedTitle,
                status: .done,
                captureSource: .imported,
                createdAt: importedAt,
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(Double(durationMs) / 1_000)
            )
            let segments = records.map { record in
                TranscriptSegment(
                    id: UUID().uuidString,
                    meetingID: meetingID,
                    startMs: record.startMs,
                    endMs: record.endMs,
                    speakerLabel: record.speakerLabel,
                    autoSpeakerLabel: record.speakerLabel,
                    confidence: 0,
                    rawText: record.text,
                    processedText: record.text,
                    finalText: record.text
                )
            }

            try store.importTranscriptMeeting(meeting, segments: segments)
            meetings.append(meeting)
            meetings.sort { $0.createdAt > $1.createdAt }
            segmentsByMeeting[meetingID] = segments
            diarizationRunsByMeeting[meetingID] = []
            diarizationMappingsByMeeting[meetingID] = []
            selectedMeetingID = meetingID
            refreshVisibleMeetings()
            refreshExportPreview()
            statusMessage = "已导入 \(segments.count) 条转写记录，正在进入会议纪要生成流程。"
            startPostprocessing(meetingID: meetingID)
            return meetingID
        } catch {
            statusMessage = "转写记录导入失败：\(error.localizedDescription)"
            return nil
        }
    }

    func exportSelectedMeetingMarkdown() {
        guard let selectedMeeting else {
            statusMessage = "请先选择会议。"
            return
        }
        let markdown = MarkdownExporter().export(meeting: selectedMeeting, segments: selectedSegments, version: transcriptExportVersion)
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusMessage = "当前会议没有可导出的 Markdown 内容。"
            return
        }

        let panel = NSSavePanel()
        panel.title = "导出 Markdown"
        panel.nameFieldStringValue = "\(safeFilename(selectedMeeting.title)).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                return
            }
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
                Task { @MainActor in
                    self.statusMessage = "Markdown 已导出：\(url.path)。"
                }
            } catch {
                Task { @MainActor in
                    self.statusMessage = "Markdown 导出失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func refreshSelectedMeetingMinutes() {
        guard let selectedMeetingID else { return }
        do {
            let artifact = try meetingMinutesGenerator.load(meetingID: selectedMeetingID)
            guard !discardLegacyImportedTranscriptFallbackIfNeeded(
                meetingID: selectedMeetingID,
                artifact: artifact
            ) else {
                return
            }
            meetingMinutesArtifacts[selectedMeetingID] = artifact
        } catch {
            statusMessage = "会议纪要读取失败：\(error.localizedDescription)"
        }
    }


    private func restoreMeetingMinutesArtifacts() {
        var legacyFallbackArtifacts: [Meeting.ID: MeetingMinutesArtifact] = [:]
        for meeting in meetings {
            do {
                if let artifact = try meetingMinutesGenerator.load(meetingID: meeting.id) {
                    if artifact.document.isLegacyImportedTranscriptFallback {
                        legacyFallbackArtifacts[meeting.id] = artifact
                    } else {
                        meetingMinutesArtifacts[meeting.id] = artifact
                    }
                }
            } catch where meeting.id == selectedMeetingID {
                statusMessage = "会议纪要读取失败：\(error.localizedDescription)"
            } catch {
                continue
            }
        }
        for (meetingID, artifact) in legacyFallbackArtifacts {
            _ = discardLegacyImportedTranscriptFallbackIfNeeded(meetingID: meetingID, artifact: artifact)
        }
    }

    @discardableResult
    private func discardLegacyImportedTranscriptFallbackIfNeeded(
        meetingID: Meeting.ID,
        artifact: MeetingMinutesArtifact?
    ) -> Bool {
        guard artifact?.document.isLegacyImportedTranscriptFallback == true else { return false }
        meetingMinutesArtifacts.removeValue(forKey: meetingID)
        meetingMinutesGenerator.removeCachedArtifact(meetingID: meetingID)
        updateMeeting(id: meetingID) {
            $0.status = .failed
            $0.minutesGenerationError = "旧版导入基础纪要已失效，请重新生成标准会议纪要。"
        }
        return true
    }


    private func restoreWorkItemsIfNeeded() {
        guard let store else { return }
        var candidates: [WorkItemImportCandidate] = []
        for meeting in meetings {
            candidates.append(contentsOf: workItemCandidates(for: meeting))
            if let todos = try? store.loadMeetingTodos(meetingID: meeting.id) {
                candidates.append(contentsOf: todos.map { workItemCandidate(from: $0, meeting: meeting) })
            }
        }
        do {
            try store.mergeGeneratedWorkItems(candidates)
            for (meetingID, artifact) in meetingMinutesArtifacts {
                try store.reconcileMinutesWorkItems(
                    meetingID: meetingID,
                    activeSourceKeys: Set(artifact.document.actions.map { $0.sourceKey(meetingID: meetingID) })
                )
            }
            workItems = try store.loadWorkItems()
            normalizeWorkItemReadinessIfNeeded()
        } catch {
            statusMessage = "工作台任务恢复失败：\(error.localizedDescription)"
        }
    }

    @discardableResult
    private func syncWorkItems(for meetingID: Meeting.ID) -> Bool {
        do {
            guard let meeting = meetings.first(where: { $0.id == meetingID }), let store else {
                throw AppStatePersistenceError.unavailable
            }
            var candidates = workItemCandidates(for: meeting)
            let todos = try store.loadMeetingTodos(meetingID: meetingID)
            candidates.append(contentsOf: todos.map { workItemCandidate(from: $0, meeting: meeting) })
            try store.mergeGeneratedWorkItems(candidates)
            if let artifact = meetingMinutesArtifacts[meetingID] {
                try store.reconcileMinutesWorkItems(
                    meetingID: meetingID,
                    activeSourceKeys: Set(artifact.document.actions.map { $0.sourceKey(meetingID: meetingID) })
                )
            }
            workItems = try store.loadWorkItems()
            normalizeWorkItemReadinessIfNeeded()
        } catch {
            let reason: String
            switch error {
            case DatabaseError.openFailed(let detail), DatabaseError.executeFailed(let detail),
                 DatabaseError.prepareFailed(let detail), DatabaseError.stepFailed(let detail):
                reason = detail
            default:
                reason = errorDescription(from: error)
            }
            workItemSyncErrorsByMeeting[meetingID] = reason
            statusMessage = "工作台任务同步失败：\(reason)。可点击重试任务同步。"
            appendDebugLog(category: "任务", message: statusMessage, meetingID: meetingID)
            return false
        }
        workItemSyncErrorsByMeeting[meetingID] = nil
        return true
    }

    @discardableResult
    func retryMeetingWorkItemSync(meetingID: Meeting.ID) -> Bool {
        guard !isMeetingContentLocked(meetingID) else { return false }
        let succeeded = syncWorkItems(for: meetingID)
        if succeeded { statusMessage = "工作台任务同步完成。" }
        return succeeded
    }

    private func setMinutesCompletionMessage(_ message: String, meetingID: Meeting.ID) {
        statusMessage = message
    }

    private func workItemCandidates(for meeting: Meeting) -> [WorkItemImportCandidate] {
        var candidates: [WorkItemImportCandidate] = []
        if let minutes = meetingMinutesArtifacts[meeting.id]?.document {
            candidates.append(contentsOf: minutes.actions.enumerated().map { index, action in
                workItemCandidate(from: action, index: index, meeting: meeting)
            })
        }
        return candidates
    }

    func saveMeetingMinutesDocument(expected: MeetingMinutesDocument, edited: MeetingMinutesDocument) throws {
        let meetingID = expected.meetingID
        guard selectedMeetingID == meetingID,
              let meeting = meetings.first(where: { $0.id == meetingID }), !meeting.isArchived,
              !isMeetingContentLocked(meetingID), !isMeetingRecording(meetingID),
              let original = meetingMinutesArtifacts[meetingID], original.document == expected,
              edited.meetingID == meetingID else {
            throw MeetingMinutesEditError.message("会议正在处理或纪要已变化，请保留草稿并重新打开后核对。")
        }
        guard try meetingMinutesGenerator.load(meetingID: meetingID)?.document == expected else {
            throw MeetingMinutesEditError.message("磁盘中的纪要已变化，请保留草稿并重新打开后核对。")
        }
        var document = edited
        document.title = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !document.title.isEmpty else { throw MeetingMinutesEditError.message("纪要标题不能为空。") }
        // 待办有独立编辑器；正文编辑不得覆盖同时维护的待办内容。
        if var topics = document.mainTopics {
            let previousTopics = expected.mainTopics ?? []
            for index in topics.indices where previousTopics.indices.contains(index) {
                if topics[index].details != previousTopics[index].details {
                    // 旧模型的结构化步骤优先于正文显示；人工重写后不能继续展示旧步骤。
                    topics[index].discussionSteps = nil
                    if topics[index].discussionProcess == previousTopics[index].discussionProcess {
                        topics[index].discussionProcess = nil
                    }
                }
            }
            document.mainTopics = topics
        }
        document.actions = expected.actions
        document.actionsManuallyEdited = expected.actionsManuallyEdited
        document.manuallyEditedAt = Date()
        let updated = meetingMinutesGenerator.replacingDocument(document, in: original)
        try meetingMinutesGenerator.save(updated)
        meetingMinutesArtifacts[meetingID] = updated
        statusMessage = "纪要正文已保存，导出内容已同步更新。"
    }

    func saveMeetingMinutesAction(
        meetingID: String,
        actionIndex: Int,
        expectedDocument: MeetingMinutesDocument,
        editedAction: MeetingMinutesAction,
        ownerPersonID: String?,
        statusChanged: Bool
    ) throws {
        guard selectedMeetingID == meetingID,
              let meeting = meetings.first(where: { $0.id == meetingID }), !meeting.isArchived,
              !isMeetingContentLocked(meetingID), !isMeetingRecording(meetingID),
              let original = meetingMinutesArtifacts[meetingID], original.document == expectedDocument,
              expectedDocument.actions.indices.contains(actionIndex),
              expectedDocument.meetingID == meetingID else {
            throw MeetingMinutesEditError.message("会议正在处理或纪要已变化，请重新打开后编辑待办。")
        }
        guard isPersistenceAvailable,
              try meetingMinutesGenerator.load(meetingID: meetingID)?.document == expectedDocument else {
            throw MeetingMinutesEditError.message("纪要无法保存或磁盘内容已变化，请重新打开后核对。")
        }
        let previous = expectedDocument.actions[actionIndex]
        var action = editedAction
        action.action = action.action.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !action.action.isEmpty else { throw MeetingMinutesEditError.message("待办内容不能为空。") }
        action.id = previous.id ?? UUID().uuidString
        action.evidence = previous.evidence
        if let ownerPersonID, !ownerPersonID.isEmpty {
            guard let person = people.first(where: { $0.id == ownerPersonID && $0.isActive }) else {
                throw MeetingMinutesEditError.message("所选人员已不可用，请重新输入负责人。")
            }
            action.owners = [person.displayName]
        } else if ownerPersonID == "" {
            action.owners = ["待确认"]
        }
        if !statusChanged { action.status = previous.status }
        let deadline = action.deadline.trimmingCharacters(in: .whitespacesAndNewlines)
        action.deadline = deadline.isEmpty ? "待确认" : deadline
        if action.owners.isEmpty { action.owners = ["待确认"] }
        var document = expectedDocument
        document.actions[actionIndex] = action
        document.actionsManuallyEdited = true
        let updated = meetingMinutesGenerator.replacingDocument(document, in: original)
        try meetingMinutesGenerator.save(updated)
        meetingMinutesArtifacts[meetingID] = updated
        statusMessage = "会议待办已保存。"
    }

    private static func legacyMinutesSourceKey(action: MeetingMinutesAction, meetingID: String) -> String {
        return "minutes:\(meetingID):\(action.legacyFingerprint)"
    }

    private func workItemCandidate(
        from action: MeetingMinutesAction,
        index: Int,
        meeting: Meeting
    ) -> WorkItemImportCandidate {
        let owners = resolveSingleWorkItemOwner(action.owners)
        let deadline = action.deadline.trimmingCharacters(in: .whitespacesAndNewlines)
        let meetingDate = workItemMeetingDate(for: meeting)
        let endDate = WorkItemDateParser.parse(deadline, referenceDate: meetingDate)
        let detail = action.dependencies?.filter { !$0.isEmpty }.joined(separator: "；") ?? ""
        let sourceKey = action.sourceKey(meetingID: meeting.id)
        let item = WorkItem(
            title: action.action,
            detail: detail,
            deliverable: action.deliverable ?? "",
            acceptanceCriteria: action.acceptanceCriteria ?? "",
            ownerPersonIDs: owners.ids,
            ownerNameHints: owners.hints,
            sourceDeadlineText: deadline.isEmpty ? nil : deadline,
            plannedStartDate: nil,
            plannedEndDate: endDate,
            status: .pendingConfirmation,
            sourceMeetingID: meeting.id,
            sourceMeetingTitle: meeting.title,
            source: .meetingMinutes,
            createdAt: meeting.createdAt,
            inboxState: .pending
        )
        let origin = WorkItemOrigin(
            workItemID: item.id,
            source: .meetingMinutes,
            sourceKey: sourceKey,
            meetingID: meeting.id,
            meetingTitle: meeting.title,
            rawTitle: action.action,
            rawOwnerNames: action.owners,
            rawDeadline: deadline.isEmpty ? nil : deadline,
            createdAt: meeting.createdAt
        )
        return WorkItemImportCandidate(item: item, origin: origin)
    }

    private func workItemCandidate(from todo: MeetingTodo, meeting: Meeting) -> WorkItemImportCandidate {
        let ownerNames: [String]
        if let owner = todo.owner, owner != "待确认" {
            ownerNames = [owner]
        } else {
            ownerNames = []
        }
        let owners = resolveSingleWorkItemOwner(ownerNames)
        let deadline = todo.deadline?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let meetingDate = workItemMeetingDate(for: meeting)
        let endDate = WorkItemDateParser.parse(deadline, referenceDate: meetingDate)
        let item = WorkItem(
            title: todo.title,
            detail: todo.detail,
            deliverable: todo.deliverable ?? "",
            acceptanceCriteria: todo.acceptanceCriteria ?? "",
            ownerPersonIDs: owners.ids,
            ownerNameHints: owners.hints,
            sourceDeadlineText: deadline.isEmpty ? nil : deadline,
            plannedStartDate: nil,
            plannedEndDate: endDate,
            status: .pendingConfirmation,
            sourceMeetingID: meeting.id,
            sourceMeetingTitle: meeting.title,
            source: .meetingAgent,
            createdAt: todo.createdAt,
            inboxState: .pending
        )
        let origin = WorkItemOrigin(
            workItemID: item.id,
            source: .meetingAgent,
            sourceKey: "agent:\(todo.jobID):\(todo.todoID)",
            meetingID: meeting.id,
            meetingTitle: meeting.title,
            jobID: todo.jobID,
            todoID: todo.todoID,
            rawTitle: todo.title,
            rawOwnerNames: ownerNames,
            rawDeadline: deadline.isEmpty ? nil : deadline,
            evidence: todo.evidence,
            createdAt: todo.createdAt
        )
        return WorkItemImportCandidate(item: item, origin: origin)
    }

    private func workItemMeetingDate(for meeting: Meeting) -> Date {
        WorkItemDate.normalized(meeting.startedAt ?? meeting.createdAt)
    }

    /// 负责人姓名统一按人员库解析：标准姓名优先，其次是称呼别名和带称谓的写法；
    /// 人员库确实没有对应人员时保留原始姓名，交给待办任务池人工指派。
    private func resolveWorkItemOwners(_ names: [String]) -> (ids: [String], hints: [String]) {
        let resolver = PersonNameResolver(people: people)
        var ids: [String] = []
        var hints: [String] = []
        for rawName in names {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != "待确认" else { continue }
            if let person = resolver.resolve(name) {
                if !ids.contains(person.id) { ids.append(person.id) }
            } else if !hints.contains(name) {
                hints.append(name)
            }
        }
        return (ids, hints)
    }

    private func resolveSingleWorkItemOwner(_ names: [String]) -> (ids: [String], hints: [String]) {
        let cleanedNames = Self.unique(names.compactMap { rawName in
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty || name == "待确认" ? nil : name
        })
        let resolved = resolveWorkItemOwners(cleanedNames)
        guard cleanedNames.count == 1, resolved.ids.count + resolved.hints.count == 1 else {
            return ([], cleanedNames)
        }
        return resolved
    }

    private func normalizeWorkItemReadinessIfNeeded() {
        guard let store else { return }
        for index in workItems.indices {
            var item = workItems[index]
            var changed = false
            let ownerIDs = Self.unique(item.ownerPersonIDs)
            let validOwnerIDs = ownerIDs.filter { ownerID in
                people.contains { $0.id == ownerID && $0.isActive }
            }

            if ownerIDs.count != 1 || validOwnerIDs.count != 1 {
                let names = ownerIDs.compactMap { id in
                    people.first(where: { $0.id == id })?.displayName
                }
                item.ownerNameHints = Self.unique(item.ownerNameHints + names)
                item.ownerPersonIDs = []
                changed = item.ownerPersonIDs != workItems[index].ownerPersonIDs
                    || item.ownerNameHints != workItems[index].ownerNameHints
            } else if item.ownerPersonIDs != validOwnerIDs {
                item.ownerPersonIDs = validOwnerIDs
                changed = true
            }

            guard changed else { continue }
            item.updatedAt = Date()
            if (try? store.updateWorkItem(item)) != nil {
                workItems[index] = item
            }
        }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func normalizedWorkItemText(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            .lowercased()
    }

    func generateSelectedMeetingMinutes(additionalPrompt: String = "", preserveManualActions: Bool = true, replaceManualContent: Bool = false) {
        guard let meeting = selectedMeeting else {
            statusMessage = "请先选择会议。"
            return
        }
        let meetingID = meeting.id
        if meetingMinutesArtifacts[meetingID]?.document.manuallyEditedAt != nil && !replaceManualContent {
            statusMessage = "纪要已有人工编辑，请确认替换后再重新整理。"
            return
        }
        let segments = selectedSegments
        guard !segments.isEmpty else {
            statusMessage = "当前会议没有转写内容，无法生成会议纪要。"
            return
        }
        guard let source = defaultModelSource(type: .agent) else {
            statusMessage = "请先在模型配置中新增、启用并测试纪要模型。"
            return
        }
        if let visionWarning = selectedMeetingMinutesVisionWarning {
            statusMessage = visionWarning
            return
        }
        guard !isMeetingRecording(meetingID), !isMeetingPostprocessing(meetingID) else {
            statusMessage = "请等待当前会议录音和自动纪要生成完成后再重新生成。"
            return
        }
        let notes: [MeetingNoteContent]
        do {
            notes = try loadMeetingNoteContents(meetingID: meetingID, includeOriginalData: true)
        } catch {
            let reason = errorDescription(from: error)
            statusMessage = "读取会议笔记失败：\(reason)"
            appendDebugLog(
                category: "纪要",
                message: "手动纪要生成失败：阶段=读取会议笔记；失败原因=\(reason)；错误类型=\(errorTypeDescription(from: error))。",
                meetingID: meetingID
            )
            return
        }
        if source.supportsVision {
            setMeetingNoteImageVisionStatus(notes, status: .processing)
        }
        guard generatingMeetingMinutesIDs.insert(meetingID).inserted else {
            return
        }
        let modelName = source.selectedModel ?? source.name
        updateMeeting(id: meetingID) {
            $0.status = .processing
            $0.minutesGenerationError = nil
        }
        statusMessage = "“\(meeting.title)”已加入会议纪要生成队列，将按顺序使用“\(modelName)”执行。"
        appendDebugLog(
            category: "纪要",
            message: "手动纪要生成已加入队列：模型=\(modelName)；转写片段=\(segments.count)。",
            meetingID: meetingID
        )

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.generatingMeetingMinutesIDs.remove(meetingID)
                self.meetingMinutesGenerationTasks.removeValue(forKey: meetingID)
            }
            do {
                let artifact = try await self.generateStandardMeetingMinutes(
                    meeting: meeting,
                    segments: segments,
                    source: source,
                    prompt: self.meetingMinutesPrompt,
                    additionalPrompt: additionalPrompt,
                    notes: notes,
                    preserveManualActions: preserveManualActions,
                    replaceManualContent: replaceManualContent
                )
                guard !Task.isCancelled,
                      let currentMeeting = self.meetings.first(where: { $0.id == meetingID }),
                      !currentMeeting.isArchived else {
                    self.setMeetingNoteImageVisionStatus(notes, status: .pending)
                    return
                }
                self.meetingMinutesArtifacts[meetingID] = artifact
                // 外部系统交接不属于会议整理流程。
                self.persistMeetingNoteVisionResults(artifact.noteVisionResults)
                self.persistMeetingNoteVisionFailures(artifact.noteVisionFailures)
                _ = self.setPostprocessRecoveryPending(false, meetingID: meetingID)
                self.updateMeeting(id: meetingID) {
                    $0.status = .done
                    $0.minutesGenerationError = nil
                }
                do {
                    let generatedTitle = try self.persistGeneratedMeetingTitle(
                        meeting: meeting,
                        artifact: artifact
                    )
                    let titleMessage = generatedTitle.map { "，标题已更新为“\($0)”" } ?? ""
                    let imageMessage = artifact.noteVisionFailures.isEmpty
                        ? ""
                        : "；\(artifact.noteVisionFailures.count) 张图片识别失败，已保留原因且未影响纪要生成"
                    self.setMinutesCompletionMessage("会议纪要已生成\(titleMessage)\(imageMessage)，可预览或导出 MD、HTML。", meetingID: meetingID)
                } catch {
                    self.setMinutesCompletionMessage("会议纪要已生成，但标题更新失败：\(error.localizedDescription)。", meetingID: meetingID)
                }
                self.appendDebugLog(category: "纪要", message: "手动纪要生成完成。", meetingID: meetingID)
            } catch is CancellationError {
                self.setMeetingNoteImageVisionStatus(notes, status: .pending)
                self.appendDebugLog(category: "纪要", message: "手动纪要生成已取消。", meetingID: meetingID)
            } catch {
                self.setMeetingNoteImageVisionStatus(notes, status: .pending)
                self.markStandardMinutesGenerationFailed(
                    meetingID: meetingID,
                    error: error,
                    source: source,
                    mode: "手动"
                )
            }
        }
        meetingMinutesGenerationTasks[meetingID] = task
    }

    func exportSelectedMeetingMinutes(_ format: MeetingMinutesExportFormat) {
        guard let artifact = selectedMeetingMinutesArtifact else {
            statusMessage = "请先生成会议纪要。"
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出会议纪要 \(format.displayName)"
        panel.nameFieldStringValue = MeetingMinutesGenerator.exportFileName(
            document: artifact.document,
            pathExtension: format.pathExtension
        )
        panel.allowedContentTypes = [format.contentType]
        panel.canCreateDirectories = true
        let meetingID = artifact.document.meetingID
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let content = try self.latestMeetingMinutesExportContent(meetingID: meetingID, format: format)
                try content.write(to: url, atomically: true, encoding: .utf8)
                Task { @MainActor in
                    self.statusMessage = "会议纪要 \(format.displayName) 已导出：\(url.path)。"
                }
            } catch {
                Task { @MainActor in
                    self.statusMessage = "会议纪要导出失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func latestMeetingMinutesExportContent(meetingID: String, format: MeetingMinutesExportFormat) throws -> String {
        guard let meeting = meetings.first(where: { $0.id == meetingID }), !meeting.isArchived,
              let artifact = meetingMinutesArtifacts[meetingID] else {
            throw MeetingMinutesEditError.message("会议纪要已不可用，请重新打开会议后导出。")
        }
        return format.content(from: artifact)
    }

    func previewSelectedMeetingMinutesHTML() {
        guard let meetingID = selectedMeetingID,
              let url = meetingMinutesGenerator.cachedHTMLURL(meetingID: meetingID) else {
            statusMessage = "请先生成会议纪要。"
            return
        }
        guard NSWorkspace.shared.open(url) else {
            statusMessage = "无法打开会议纪要 HTML 预览。"
            return
        }
        statusMessage = "已打开会议纪要 HTML 预览。"
    }





    func exportMeetingAudioFile(url: URL, title: String, meetingTitle: String) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            statusMessage = "录音文件不存在，无法导出。"
            return
        }

        let fileExtension = url.pathExtension.isEmpty ? "wav" : url.pathExtension
        let panel = NSSavePanel()
        panel.title = "导出录音"
        panel.nameFieldStringValue = "\(safeFilename("\(meetingTitle)-\(title)")).\(fileExtension)"
        panel.allowedContentTypes = [UTType(filenameExtension: fileExtension) ?? .audio]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destinationURL = panel.url else {
                return
            }

            do {
                let sourceURL = url.standardizedFileURL
                let targetURL = destinationURL.standardizedFileURL
                guard sourceURL != targetURL else {
                    Task { @MainActor in
                        self.statusMessage = "导出位置不能与原录音文件相同。"
                    }
                    return
                }
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    try FileManager.default.removeItem(at: targetURL)
                }
                try FileManager.default.copyItem(at: sourceURL, to: targetURL)
                Task { @MainActor in
                    self.statusMessage = "录音已导出：\(targetURL.path)。"
                }
            } catch {
                Task { @MainActor in
                    self.statusMessage = "录音导出失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func addModelSource(type: ModelSourceType) {
        if type == .voiceprint {
            statusMessage = "声纹识别使用会小纪内置服务，可直接启停或配置 Hugging Face token。"
            return
        }
        let source = ModelSource(
            id: UUID().uuidString,
            type: type,
            name: "新增\(type.displayName)服务",
            baseURL: "",
            selectedModel: nil,
            enabled: false
        )
        modelSources.append(source)
        persistModelSource(source)
    }

    func updateModelSource(_ source: ModelSource) {
        guard let index = modelSources.firstIndex(where: { $0.id == source.id }) else {
            return
        }
        if source.type == .asr {
            var updated = source
            if updated.enabled || updated.isDefault {
                updated.enabled = true
                updated.isDefault = true
                applyExclusiveASRSelection(source: updated)
            } else {
                updated.isDefault = false
                modelSources[index] = updated
                persistModelSource(updated)
            }
            return
        }
        modelSources[index] = source
        persistModelSource(source)
    }

    func deleteModelSource(_ sourceID: ModelSource.ID) {
        guard let source = modelSources.first(where: { $0.id == sourceID }) else {
            return
        }
        let wasDefault = source.isDefault
        modelSources.removeAll { $0.id == sourceID }
        do {
            try store?.deleteModelSource(id: sourceID)
        } catch {
            statusMessage = "\(source.type.displayName)模型服务删除失败：\(error.localizedDescription)"
            return
        }

        if wasDefault,
           let replacementIndex = modelSources.firstIndex(where: { $0.type == source.type && $0.enabled }) {
            modelSources[replacementIndex].isDefault = true
            persistModelSource(modelSources[replacementIndex])
            statusMessage = "已删除\(source.type.displayName)模型服务：\(source.name)。已切换默认服务为：\(modelSources[replacementIndex].name)。"
            return
        }

        if wasDefault {
            statusMessage = "已删除默认\(source.type.displayName)模型服务：\(source.name)。当前没有可用默认服务，请新增并测试。"
        } else {
            statusMessage = "已删除\(source.type.displayName)模型服务：\(source.name)。"
        }
    }

    func setDefaultModelSource(_ sourceID: ModelSource.ID) {
        guard let source = modelSources.first(where: { $0.id == sourceID }) else {
            return
        }
        if source.type == .asr {
            var updated = source
            updated.enabled = true
            updated.isDefault = true
            applyExclusiveASRSelection(source: updated)
            statusMessage = "已启用并设为默认转写模型服务：\(updated.name)。"
            return
        }
        for index in modelSources.indices where modelSources[index].type == source.type {
            modelSources[index].isDefault = modelSources[index].id == sourceID
            persistModelSource(modelSources[index])
        }
        statusMessage = "已设置默认\(source.type.displayName)模型服务：\(source.name)。"
    }

    func testModelSource(_ sourceID: ModelSource.ID) {
        guard let source = modelSources.first(where: { $0.id == sourceID }) else {
            return
        }
        Task {
            var testedSource = source
            let result: ModelSourceTestResult
            if source.type == .asr {
                result = await testASRModelSource(source)
            } else if source.type == .voiceprint {
                result = await testVoiceprintModelSource(source)
            } else {
                result = await modelTester.test(source: source)
            }
            testedSource.availableModels = result.models
            if testedSource.selectedModel == nil {
                testedSource.selectedModel = result.models.first
            }
            testedSource.lastTestOK = result.ok
            testedSource.lastTestMessage = result.message
            testedSource.lastTestAt = Date()
            updateModelSource(testedSource)
            statusMessage = "\(testedSource.name)：\(result.message)。"
        }
    }

    func updateKnowledgeBaseConfiguration(_ configuration: DifyKnowledgeBaseConfiguration) {
        var normalized = configuration
        normalized.baseURL = normalized.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.selectedKnowledgeBaseIDs = Array(Set(normalized.selectedKnowledgeBaseIDs)).sorted()
        knowledgeBaseConfiguration = normalized
        persistKnowledgeBaseConfiguration()
        libraryStatusMessage = "知识库配置已保存。"
    }

    func testAndLoadKnowledgeBases(_ configuration: DifyKnowledgeBaseConfiguration) {
        var probe = configuration
        probe.enabled = true
        Task {
            do {
                let client = DifyKnowledgeBaseClient(
                    configuration: probe,
                    transport: URLSessionDifyHTTPTransport()
                )
                let knowledgeBases = try await client.fetchKnowledgeBases()
                var updated = configuration
                updated.knowledgeBases = knowledgeBases
                let availableIDs = Set(knowledgeBases.map(\.id))
                updated.selectedKnowledgeBaseIDs.removeAll { !availableIDs.contains($0) }
                knowledgeBaseConfiguration = updated
                persistKnowledgeBaseConfiguration()
                libraryStatusMessage = "Dify 服务可用，已加载 \(knowledgeBases.count) 个知识库。"
            } catch {
                libraryStatusMessage = "Dify 连接失败：\(error.localizedDescription)"
            }
        }
    }

    private func testASRModelSource(_ source: ModelSource) async -> ModelSourceTestResult {
        let modelListResult = await modelTester.test(source: source)
        guard source.selectedModel?.isEmpty == false else {
            return ModelSourceTestResult(
                ok: false,
                message: "请先选择 ASR 模型。",
                models: modelListResult.models
            )
        }

        let sampleRate = 16_000
        let samples = (0..<sampleRate).map { index in
            Float(0.04 * sin(2 * Double.pi * 220 * Double(index) / Double(sampleRate)))
        }
        let probeChunk = AudioChunk(
            sequence: 0,
            startMs: 0,
            endMs: 1_000,
            samples: samples,
            format: AudioFormatDescription(sampleRate: Double(sampleRate), channels: 1)
        )

        do {
            _ = try await transcribeRecordingChunk(probeChunk, using: source)
            let models = modelListResult.models.isEmpty
                ? source.availableModels
                : modelListResult.models
            return ModelSourceTestResult(
                ok: true,
                message: "真实转写接口可用。",
                models: models
            )
        } catch {
            let models = modelListResult.models.isEmpty
                ? source.availableModels
                : modelListResult.models
            return ModelSourceTestResult(
                ok: false,
                message: "真实转写失败：\(errorDescription(from: error))",
                models: models
            )
        }
    }

    private func testVoiceprintModelSource(_ source: ModelSource) async -> ModelSourceTestResult {
        guard source.baseURL == "sidecar://diarization" else {
            return ModelSourceTestResult(ok: false, message: "当前仅支持会小纪内置声纹服务。", models: [])
        }
        let token = DiarizationTokenResolver.resolve(
            source: source,
            environment: ProcessInfo.processInfo.environment
        )
        do {
            let transport = try makeFinalDiarizationTransport(huggingFaceToken: token)
            defer { Task { await transport.shutdown() } }
            let health = try await DiarizationSidecarClient(transport: transport)
                .preload(huggingFaceToken: token)
            return ModelSourceTestResult(
                ok: true,
                message: "本机说话人分离与声纹模型已加载。",
                models: health.models.isEmpty ? [VoiceprintModelMigration.sidecarModel] : health.models
            )
        } catch {
            return ModelSourceTestResult(
                ok: false,
                message: "真实模型加载失败：\(errorDescription(from: error))",
                models: [VoiceprintModelMigration.sidecarModel]
            )
        }
    }

    func updatePostprocessPrompt(_ prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        postprocessPrompt = trimmed.isEmpty ? PostprocessPrompt.defaultMouthFillerCleanup : prompt
        persistAppSetting(AppSettingKey.postprocessPrompt, value: postprocessPrompt)
        statusMessage = "后处理提示词已保存。"
    }

    @discardableResult
    func updateZentaoConfiguration(_ configuration: ZentaoConfiguration) -> Bool {
        var value = configuration
        value.baseURL = value.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value.baseURL),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            statusMessage = "禅道地址无效，请填写完整的 http:// 或 https:// 地址。"
            return false
        }
        value.token = ""
        zentaoConfiguration = value
        // Claude Code 通过用户环境变量读取 MCP Token；不把 Token 写入 SQLite/app_settings。
        if let data = try? JSONEncoder().encode(value), let encoded = String(data: data, encoding: .utf8) {
            persistAppSetting(AppSettingKey.zentaoConfiguration, value: encoded)
        }
        statusMessage = "禅道配置已保存。"
        return true
    }

    func prepareZentaoHandoff(title: String, detail: String, owner: String?, deadline: String?) {
        guard zentaoConfiguration.enabled, let url = URL(string: zentaoConfiguration.baseURL) else {
            statusMessage = "请先在 设置 > 外部系统 > 禅道 中启用并配置连接。"
            return
        }
        let payload = "标题：\(title)\n任务：\(detail)\n负责人：\(owner ?? "待确认")\n截止时间：\(deadline ?? "待确认")"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)
        NSWorkspace.shared.open(url)
        statusMessage = "已复制禅道任务草稿并打开禅道；请在禅道中确认后创建。"
    }

    private static func decodeZentaoConfiguration(_ value: String?) -> ZentaoConfiguration {
        guard let value, let data = value.data(using: .utf8), let decoded = try? JSONDecoder().decode(ZentaoConfiguration.self, from: data) else { return ZentaoConfiguration() }
        return decoded
    }

    func updateMeetingMinutesPrompt(_ prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        meetingMinutesPrompt = trimmed.isEmpty ? PostprocessPrompt.meetingMinutes : prompt
        persistAppSetting(AppSettingKey.meetingMinutesPrompt, value: meetingMinutesPrompt)
        persistAppSetting(
            AppSettingKey.meetingMinutesPromptVersion,
            value: PostprocessPrompt.meetingMinutesPromptVersion
        )
        statusMessage = "会议纪要提示词已保存。"
    }


    private func defaultModelSource(type: ModelSourceType) -> ModelSource? {
        modelSources.first { $0.type == type && $0.isDefault && $0.enabled }
            ?? modelSources.first { $0.type == type && $0.enabled }
    }

    private func retranscribeMeetingFromRecording(
        meetingID: Meeting.ID,
        audioFilePath: String,
        asrSource: ModelSource,
        isUserInitiated: Bool = true
    ) async {
        if isUserInitiated {
            recordingRetranscriptionMeetingID = meetingID
        }
        defer {
            if isUserInitiated {
                recordingRetranscriptionMeetingID = nil
                recordingRetranscriptionTask = nil
            }
        }
        updateMeeting(id: meetingID) { meeting in
            meeting.status = .processing
            meeting.minutesGenerationError = nil
            meeting.diarizationStatus = .notStarted
        }
        statusMessage = "正在读取录音并准备重新转写。"

        var completedSegments = 0
        var skippedTurns = 0
        var failedTurns = 0
        var emptyTextTurns = 0
        var firstTranscriptionError: String?
        var originalSegments: [TranscriptSegment] = []
        var turnCount = 0
        do {
            try Task.checkCancellation()
            let meeting = meetings.first(where: { $0.id == meetingID })
            let inputs = meeting.map { FinalTrackTranscriptionPlan.inputs(for: $0) }
                ?? [FinalTrackTranscriptionInput(track: .mixed, audioFilePath: audioFilePath)]
            guard !inputs.isEmpty else {
                throw WAVAudioSegmentReaderError.fileTooSmall
            }
            var chunksByTrack: [(FinalTrackTranscriptionInput, [AudioChunk])] = []
            for input in inputs {
                try Task.checkCancellation()
                let url = URL(fileURLWithPath: input.audioFilePath)
                _ = try MeetingAudioFileRepair.repairLegacyZeroHeaderIfNeeded(url: url)
                let audioDurationMs = try WAVAudioSegmentReader.durationMs(from: url)
                guard audioDurationMs > 0 else {
                    continue
                }
                let chunks = try WAVAudioSegmentReader.readChunks(from: url, chunkDurationMs: 10_000)
                guard !chunks.isEmpty else {
                    continue
                }
                chunksByTrack.append((input, chunks))
            }
            guard !chunksByTrack.isEmpty else {
                throw WAVAudioSegmentReaderError.fileTooSmall
            }
            turnCount = chunksByTrack.reduce(0) { $0 + $1.1.count }
            try Task.checkCancellation()

            originalSegments = segmentsByMeeting[meetingID, default: []]
            clearTranscriptSegments(meetingID: meetingID)
            // 会议级人工 mapping 是独立事实；重新转写不能清掉。
            try Task.checkCancellation()

            var sequence = 0
            for (input, chunks) in chunksByTrack {
                for (index, chunk) in chunks.enumerated() {
                    try Task.checkCancellation()
                    sequence += 1
                    let speechQuality = SpeechQualityGate.analyze(chunk)
                    if !speechQuality.shouldTranscribe {
                        skippedTurns += 1
                        continue
                    }
                    statusMessage = "\(finalDiarizationTrackName(input.track))重新转写中：\(index + 1)/\(chunks.count)。"
                    do {
                        let asr = try await transcribeRecordingChunk(chunk, using: asrSource)
                        try Task.checkCancellation()
                        let text = asr.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else {
                            emptyTextTurns += 1
                            skippedTurns += 1
                            continue
                        }
                        let segment = try appendASRSegment(
                            asr,
                            meetingID: meetingID,
                            sequence: sequence,
                            speaker: disabledSpeakerResolution(),
                            sourceTrack: input.track,
                            deduplicate: false
                        )
                        if !segment.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            completedSegments += 1
                        }
                    } catch {
                        if error is CancellationError || Task.isCancelled {
                            throw CancellationError()
                        }
                        failedTurns += 1
                        if firstTranscriptionError == nil {
                            firstTranscriptionError = errorDescription(from: error)
                        }
                        skippedTurns += 1
                        statusMessage = "\(finalDiarizationTrackName(input.track))片段 \(index + 1)/\(chunks.count) 转写失败，已跳过：\(errorDescription(from: error))"
                    }
                }
            }

            if completedSegments > 0 {
                updateMeeting(id: meetingID) { meeting in
                    meeting.status = .done
                    meeting.diarizationStatus = .notStarted
                }
                let skippedMessage = skippedTurns > 0 ? "，跳过 \(skippedTurns) 个空白或失败片段" : ""
                statusMessage = "录音重新转写完成：生成 \(completedSegments) 个片段\(skippedMessage)。"
            } else {
                if !originalSegments.isEmpty {
                    restoreTranscriptSegments(originalSegments)
                }
                updateMeeting(id: meetingID) { meeting in
                    meeting.status = .failed
                    meeting.diarizationStatus = .notStarted
                }
                statusMessage = recordingRetranscriptionEmptyResultMessage(
                    skippedTurns: skippedTurns,
                    failedTurns: failedTurns,
                    emptyTextTurns: emptyTextTurns,
                    firstTranscriptionError: firstTranscriptionError,
                    restoredOriginalCount: originalSegments.count
                )
            }
            refreshExportPreview()
        } catch is CancellationError {
            if completedSegments == 0, !originalSegments.isEmpty {
                restoreTranscriptSegments(originalSegments)
            }
            updateMeeting(id: meetingID) { meeting in
                meeting.status = .done
                meeting.diarizationStatus = .notStarted
            }
            refreshExportPreview()
            let segmentMessage = completedSegments > 0 ? "，已保留 \(completedSegments) 个已完成片段" : ""
            let totalMessage = turnCount > 0 ? "，共 \(turnCount) 个待处理片段" : ""
            let restoreMessage = completedSegments == 0 && !originalSegments.isEmpty ? "，已恢复原有 \(originalSegments.count) 个片段" : ""
            statusMessage = "已停止录音重新转写\(segmentMessage)\(totalMessage)\(restoreMessage)。"
        } catch {
            if completedSegments == 0, !originalSegments.isEmpty {
                restoreTranscriptSegments(originalSegments)
            }
            updateMeeting(id: meetingID) { meeting in
                meeting.status = .failed
                meeting.diarizationStatus = .notStarted
            }
            let restoreMessage = completedSegments == 0 && !originalSegments.isEmpty ? " 已恢复原有 \(originalSegments.count) 个片段。" : ""
            statusMessage = "录音重新转写失败：\(errorDescription(from: error))\(restoreMessage)"
        }

    }

    private func runFinalSpeakerProcessing(meetingID: Meeting.ID) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard let voiceprintSource = defaultModelSource(type: .voiceprint),
              voiceprintSource.baseURL == "sidecar://diarization" else {
            updateMeeting(id: meetingID) { $0.diarizationStatus = .notStarted }
            statusMessage = "未启用会小纪内置声纹模型，已跳过会后说话人处理。"
            return
        }
        let tracks = finalDiarizationTracks(for: meeting)
        guard !tracks.isEmpty else {
            updateMeeting(id: meetingID) { $0.diarizationStatus = .notStarted }
            return
        }

        updateMeeting(id: meetingID) { $0.diarizationStatus = .temporary }
        statusMessage = "录音已保存，正在按音轨进行说话人分离与声纹识别。"

        let huggingFaceToken = DiarizationTokenResolver.resolve(
            source: voiceprintSource,
            environment: ProcessInfo.processInfo.environment
        )

        let transport: PersistentJSONLSidecarTransport
        do {
            transport = try makeFinalDiarizationTransport(huggingFaceToken: huggingFaceToken)
        } catch {
            recordFinalDiarizationFailure(meetingID: meetingID, tracks: tracks, error: error)
            return
        }
        defer { Task { await transport.shutdown() } }

        let client = DiarizationSidecarClient(transport: transport)
        var collectedTurns: [DiarizationTurn] = []
        var embeddingCandidatesBySpeakerKey: [String: [VoiceprintResult]] = [:]
        var succeededTracks = 0
        var failureMessages: [String] = []

        do {
            statusMessage = "正在加载本地说话人分离与声纹模型。首次使用可能需要下载模型权重。"
            _ = try await client.preload(huggingFaceToken: huggingFaceToken)
        } catch {
            recordFinalDiarizationFailure(meetingID: meetingID, tracks: tracks, error: error)
            return
        }

        for (track, path) in tracks {
            let runID = "final_\(meetingID)_\(track.rawValue)"
            upsertDiarizationRun(DiarizationRun(
                id: runID,
                meetingID: meetingID,
                scope: .full,
                status: .running,
                audioFilePath: path
            ))
            do {
                statusMessage = "正在分离\(finalDiarizationTrackName(track))。"
                let turns = try await client.diarizeFile(
                    path: path,
                    speakerConstraint: diarizationSpeakerPreset.constraint
                )
                let scopedTurns = turns.map { turn in
                    DiarizationTurn(
                        startMs: turn.startMs,
                        endMs: turn.endMs,
                        speakerKey: "\(track.rawValue):\(turn.speakerKey)",
                        confidence: turn.confidence
                    )
                }
                for speakerKey in Set(turns.map(\.speakerKey)) {
                    let scopedKey = "\(track.rawValue):\(speakerKey)"
                    let windows = DiarizationSpeakerMatcher.embeddingWindows(
                        for: speakerKey,
                        turns: turns
                    )
                    for window in windows {
                        if let embedding = try? await client.embedSpeaker(
                            path: path,
                            startMs: window.startMs,
                            endMs: window.endMs
                        ) {
                            embeddingCandidatesBySpeakerKey[scopedKey, default: []].append(embedding)
                        }
                    }
                }
                collectedTurns.append(contentsOf: scopedTurns)
                succeededTracks += 1
                upsertDiarizationRun(DiarizationRun(
                    id: runID,
                    meetingID: meetingID,
                    scope: .full,
                    status: .succeeded,
                    audioFilePath: path,
                    turns: scopedTurns
                ))
            } catch {
                let message = errorDescription(from: error)
                failureMessages.append("\(finalDiarizationTrackName(track))：\(message)")
                upsertDiarizationRun(DiarizationRun(
                    id: runID,
                    meetingID: meetingID,
                    scope: .full,
                    status: .failed,
                    audioFilePath: path,
                    errorMessage: message
                ))
            }
        }

        guard succeededTracks > 0 else {
            updateMeeting(id: meetingID) { $0.diarizationStatus = .failed }
            statusMessage = "说话人分离与声纹识别失败：\(failureMessages.joined(separator: "；"))"
            return
        }

        if !collectedTurns.isEmpty {
            let existingMappings = diarizationMappingsByMeeting[meetingID, default: []]
            let automaticMappings = DiarizationSpeakerMatcher.buildMappings(
                meetingID: meetingID,
                turns: collectedTurns,
                embeddingCandidatesBySpeakerKey: embeddingCandidatesBySpeakerKey,
                people: people,
                samples: voiceprintSamples
            )
            let mappings = DiarizationSpeakerMatcher.preservingManualMappings(
                existing: existingMappings,
                automatic: automaticMappings
            )
            let result = DiarizationApplication.apply(
                turns: collectedTurns,
                to: segmentsByMeeting[meetingID, default: []],
                mappings: mappings
            )
            replaceTranscriptSegments(meetingID: meetingID, with: result.segments)
            replaceDiarizationSpeakerMappings(meetingID: meetingID, with: result.mappings)
        }

        updateMeeting(id: meetingID) { $0.diarizationStatus = .final }
        refreshExportPreview()
        let failureSuffix = failureMessages.isEmpty ? "" : "；部分音轨失败：\(failureMessages.joined(separator: "；"))"
        let turnSuffix = collectedTurns.isEmpty ? "未检测到可归属的说话人片段" : "已生成 \(collectedTurns.count) 个说话人片段并完成声纹匹配"
        statusMessage = "会后说话人处理完成：\(turnSuffix)\(failureSuffix)。"
    }

    private func finalDiarizationTrackName(_ track: AudioCaptureTrack) -> String {
        switch track {
        case .microphone:
            return "麦克风音轨"
        case .computer:
            return "电脑音频音轨"
        case .mixed:
            return "混合音轨"
        }
    }

    private func finalDiarizationTracks(for meeting: Meeting) -> [(AudioCaptureTrack, String)] {
        let separateTracks: [(AudioCaptureTrack, String)] = [
            (AudioCaptureTrack.microphone, meeting.microphoneAudioFilePath),
            (AudioCaptureTrack.computer, meeting.computerAudioFilePath)
        ].compactMap { track, path -> (AudioCaptureTrack, String)? in
            guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
            return (track, path)
        }
        if !separateTracks.isEmpty {
            return separateTracks
        }
        guard let path = meeting.audioFilePath, FileManager.default.fileExists(atPath: path) else {
            return []
        }
        return [(.mixed, path)]
    }

    private func makeFinalDiarizationTransport(
        huggingFaceToken: String?
    ) throws -> PersistentJSONLSidecarTransport {
        let fileManager = FileManager.default
        let currentDirectoryURL = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        let homeDirectoryURL = fileManager.homeDirectoryForCurrentUser
        let bundleResourcesURL = Bundle.main.resourceURL
        let projectRootURL = DiarizationSidecarRuntimeResolver.resolveProjectRoot(
            currentDirectoryURL: currentDirectoryURL,
            homeDirectoryURL: homeDirectoryURL
        )
        guard let scriptURL = DiarizationSidecarRuntimeResolver.resolveSidecarScriptURL(
            currentDirectoryURL: currentDirectoryURL,
            homeDirectoryURL: homeDirectoryURL,
            bundleResourcesURL: bundleResourcesURL
        ), let setupScriptURL = DiarizationSidecarRuntimeResolver.resolveSetupScriptURL(
            currentDirectoryURL: currentDirectoryURL,
            homeDirectoryURL: homeDirectoryURL,
            bundleResourcesURL: bundleResourcesURL
        ) else {
            throw FinalDiarizationSetupError(message: "未找到说话人分离 sidecar 源文件。请重新安装会小纪。")
        }

        let isBundled = bundleResourcesURL.map { scriptURL.path.hasPrefix($0.path) } ?? false
        let defaultEnvironmentRoot = DiarizationSidecarRuntimeResolver.sidecarEnvironmentRootURL()
        let environment = DiarizationSidecarRuntimeResolver.resolvePythonEnvironment(
            projectRootURL: projectRootURL,
            homeDirectoryURL: homeDirectoryURL,
            allowProjectFallback: !isBundled
        )
        let environmentRoot = environment?.rootURL ?? defaultEnvironmentRoot
        let missingPythonMessage = DiarizationSidecarRuntimeResolver.missingPythonEnvironmentMessage(
            environmentRootURL: environmentRoot,
            setupScriptURL: setupScriptURL
        )
        let launch = DiarizationSidecarLaunchConfiguration(
            scriptURL: scriptURL,
            backend: .production,
            huggingFaceToken: huggingFaceToken,
            pythonExecutableURL: environment?.executableURL,
            workingDirectoryURL: environmentRoot,
            missingPythonMessage: missingPythonMessage,
            sidecarErrorMessageTransform: { message in
                DiarizationSidecarRuntimeResolver.missingDependencyMessage(
                    message,
                    environmentRootURL: environmentRoot,
                    setupScriptURL: setupScriptURL
                ) ?? message
            }
        )
        return PersistentJSONLSidecarTransport(configuration: launch)
    }

    private func recordFinalDiarizationFailure(
        meetingID: Meeting.ID,
        tracks: [(AudioCaptureTrack, String)],
        error: Error
    ) {
        let message = errorDescription(from: error)
        for (track, path) in tracks {
            upsertDiarizationRun(DiarizationRun(
                id: "final_\(meetingID)_\(track.rawValue)",
                meetingID: meetingID,
                scope: .full,
                status: .failed,
                audioFilePath: path,
                errorMessage: message
            ))
        }
        updateMeeting(id: meetingID) { $0.diarizationStatus = .failed }
        statusMessage = "说话人分离与声纹识别未启动：\(message)"
    }

    private func transcribeRecordingChunk(_ chunk: AudioChunk, using source: ModelSource) async throws -> ASRSegment {
        if let transcribe = recordingDependencies.transcribe { return try await transcribe(chunk, source) }
        if source.baseURL.hasPrefix("mock://") {
            return try await MockASRClient(text: "录音重新转写片段").transcribe(chunk: chunk)
        }
        return try await OpenAICompatibleASRClient(
            source: source,
            uploader: URLSessionDataUploader(session: HTTPSessionFactory.asr())
        ).transcribe(chunk: chunk)
    }

    private func recordingRetranscriptionEmptyResultMessage(
        skippedTurns: Int,
        failedTurns: Int,
        emptyTextTurns: Int,
        firstTranscriptionError: String?,
        restoredOriginalCount: Int
    ) -> String {
        let detail: String
        if let firstTranscriptionError {
            detail = "ASR 转写全部失败，首个错误：\(firstTranscriptionError)"
        } else if emptyTextTurns > 0 {
            detail = "ASR 对 \(emptyTextTurns) 个片段返回空文本"
        } else if skippedTurns > 0 {
            detail = "所有片段被判定为空白、低质量或转写失败"
        } else {
            detail = "录音没有生成可转写片段"
        }
        let failedMessage = failedTurns > 0 ? "，失败片段 \(failedTurns) 个" : ""
        let restoreMessage = restoredOriginalCount > 0 ? "，已恢复原有 \(restoredOriginalCount) 个片段" : ""
        return "录音重新转写未生成有效片段：\(detail)\(failedMessage)\(restoreMessage)。"
    }

    private func clearTranscriptSegments(meetingID: Meeting.ID) {
        let existingSegments = segmentsByMeeting[meetingID, default: []]
        segmentsByMeeting[meetingID] = []
        for segment in existingSegments {
            do {
                try store?.deleteSegment(id: segment.id)
            } catch {
                statusMessage = "旧转写片段删除失败：\(error.localizedDescription)"
            }
        }
        refreshExportPreview()
    }

    private func restoreTranscriptSegments(_ segments: [TranscriptSegment]) {
        guard let meetingID = segments.first?.meetingID else {
            return
        }
        let restored = segments.sorted { $0.startMs < $1.startMs }
        segmentsByMeeting[meetingID] = restored
        for segment in restored {
            persistSegment(segment)
        }
        refreshExportPreview()
    }

    private func appendASRSegment(
        _ asr: ASRSegment,
        meetingID: Meeting.ID,
        sequence: Int,
        speaker: LiveSpeakerResolution? = nil,
        sourceTrack: AudioCaptureTrack? = nil,
        timelineOffsetMs: Int = 0,
        deduplicate: Bool = true
    ) throws -> TranscriptSegment {
        let shiftedASR = RecordingTimelineContinuation.apply(offsetMs: timelineOffsetMs, to: asr)
        let fallbackLabel = "未知发言人 \(sequence)"
        let label = speaker?.label ?? fallbackLabel
        let text = shiftedASR.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var segments = segmentsByMeeting[meetingID, default: []]

        // 实时 ASR 会重复回传同一窗口的前缀或整段幻觉短语；
        // 与最近 N 段（不区分 speaker）做重复检测，命中则丢弃或吸收进上一段。
        let recentAutoSegments = segments.suffix(LiveTranscriptDeduplicator.defaultRecentComparisonWindow)
            .filter { !$0.isManual }
        let recentTexts: [String] = recentAutoSegments.map { seg in
            let final = seg.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            return final.isEmpty ? seg.rawText : final
        }

        if deduplicate, !recentTexts.isEmpty {
            let appendText = LiveTranscriptDeduplicator.appendableText(
                recentTexts: recentTexts,
                currentText: text
            )
            guard let appendText, !appendText.isEmpty else {
                // 整段被判定重复：拉伸上一段 endMs 保持时间线连续，不新增段落
                if let previousSegment = segments.last, !previousSegment.isManual {
                    var updatedPrevious = previousSegment
                    updatedPrevious.endMs = max(updatedPrevious.endMs, shiftedASR.endMs)
                    try persistSegmentOrThrow(updatedPrevious)
                    segments[segments.count - 1] = updatedPrevious
                    segmentsByMeeting[meetingID] = segments
                    refreshExportPreview()
                    return updatedPrevious
                }
                // 无历史段可拉伸 → 直接丢弃，返回一个不落库的占位段
                return TranscriptSegment(
                    id: "segment_\(meetingID)_asr_dropped_\(sequence)_\(UUID().uuidString)",
                    meetingID: meetingID,
                    startMs: shiftedASR.startMs,
                    endMs: shiftedASR.endMs,
                    speakerLabel: label,
                    autoSpeakerLabel: speaker?.autoLabel ?? label,
                    sourceTrack: sourceTrack,
                    personID: speaker?.personID,
                    personName: speaker?.personName,
                    confidence: speaker?.confidence ?? 0,
                    rawText: "",
                    processedText: "",
                    finalText: ""
                )
            }
            let segment = TranscriptSegment(
                id: "segment_\(meetingID)_asr_\(sequence)_\(UUID().uuidString)",
                meetingID: meetingID,
                startMs: shiftedASR.startMs,
                endMs: shiftedASR.endMs,
                speakerLabel: label,
                autoSpeakerLabel: speaker?.autoLabel ?? label,
                sourceTrack: sourceTrack,
                personID: speaker?.personID,
                personName: speaker?.personName,
                confidence: speaker?.confidence ?? 0,
                rawText: appendText,
                processedText: appendText,
                finalText: appendText
            )
            try persistSegmentOrThrow(segment)
            segments.append(segment)
            segmentsByMeeting[meetingID] = segments
            refreshExportPreview()
            return segment
        }

        let segment = TranscriptSegment(
            id: "segment_\(meetingID)_asr_\(sequence)_\(UUID().uuidString)",
            meetingID: meetingID,
            startMs: shiftedASR.startMs,
            endMs: shiftedASR.endMs,
            speakerLabel: label,
            autoSpeakerLabel: speaker?.autoLabel ?? label,
            sourceTrack: sourceTrack,
            personID: speaker?.personID,
            personName: speaker?.personName,
            confidence: speaker?.confidence ?? 0,
            rawText: text,
            processedText: text,
            finalText: text
        )
        try persistSegmentOrThrow(segment)
        segments.append(segment)
        segmentsByMeeting[meetingID] = segments
        refreshExportPreview()
        return segment
    }

    private func handleLiveChunk(_ chunk: AudioChunk) {
        guard (activeCapture != nil || isStoppingCapture), activeRecordingMeetingID != nil else {
            return
        }
        do {
            try meetingAudioWriters?.appendMixed(chunk)
            if let elapsedMs = meetingAudioWriters?.mixedDurationMs,
               elapsedMs / 1_000 != recordingElapsedMs / 1_000 {
                recordingElapsedMs = elapsedMs
            }
        } catch {
            statusMessage = "会议音频保存失败：\(error.localizedDescription)"
        }
        for transcribableChunk in liveChunkAccumulator.appendAll(chunk) {
            enqueueLiveTranscriptionChunk(transcribableChunk)
        }
    }

    private func handleTrackChunk(_ track: AudioCaptureTrack, _ chunk: AudioChunk) {
        do {
            try meetingAudioWriters?.appendTrack(track, chunk: chunk)
        } catch {
            statusMessage = "会议分轨音频保存失败：\(error.localizedDescription)"
        }
    }

    private func flushLiveChunkAccumulator() {
        for transcribableChunk in liveChunkAccumulator.flushAll() {
            enqueueLiveTranscriptionChunk(transcribableChunk)
        }
    }

    private func enqueueLiveTranscriptionChunk(_ chunk: AudioChunk) {
        guard let meetingID = activeRecordingMeetingID else {
            return
        }
        var timelineChunk = chunk
        timelineChunk.startMs += liveRecordingOffsetMs
        timelineChunk.endMs += liveRecordingOffsetMs
        pendingTranscriptionWriteCounts[meetingID, default: 0] += 1
        Task {
            defer {
                pendingTranscriptionWriteCounts[meetingID, default: 1] -= 1
                if pendingTranscriptionWriteCounts[meetingID] == 0 {
                    pendingTranscriptionWriteCounts[meetingID] = nil
                }
            }
            do {
                guard let pendingTranscriptionQueue else {
                    throw PendingTranscriptionQueueError.invalidConfiguration
                }
                _ = try await pendingTranscriptionQueue.enqueue(
                    meetingID: meetingID,
                    chunk: timelineChunk
                )
                startPendingTranscriptionWorker(meetingID: meetingID)
            } catch {
                unresolvedTranscriptionCounts[meetingID, default: 0] += 1
                if selectedMeetingID == meetingID {
                    statusMessage = "实时转写片段保存失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func startPendingTranscriptionWorker(meetingID: Meeting.ID) {
        guard pendingTranscriptionWorkers[meetingID] == nil else {
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runPendingTranscriptionWorker(meetingID: meetingID)
            self.pendingTranscriptionWorkers[meetingID] = nil
            await self.finishRecoveredTranscriptionIfNeeded(meetingID: meetingID)
        }
        pendingTranscriptionWorkers[meetingID] = task
    }

    private func runPendingTranscriptionWorker(meetingID: Meeting.ID) async {
        guard let pendingTranscriptionQueue else {
            unresolvedTranscriptionCounts[meetingID, default: 0] += 1
            return
        }

        while !Task.isCancelled {
            let item: PendingTranscriptionItem
            do {
                guard let next = try await pendingTranscriptionQueue.next(meetingID: meetingID) else {
                    break
                }
                item = next
            } catch {
                let records = await pendingTranscriptionQueue.pendingRecords(meetingID: meetingID)
                unresolvedTranscriptionCounts[meetingID] = max(1, records.count)
                markPendingTranscriptionBlocked(
                    meetingID: meetingID,
                    message: "待转写音频恢复失败：\(error.localizedDescription)"
                )
                break
            }

            if Self.isNearSilentChunk(item.chunk) {
                do {
                    try await pendingTranscriptionQueue.markSilent(id: item.record.id)
                } catch {
                    let records = await pendingTranscriptionQueue.pendingRecords(meetingID: meetingID)
                    unresolvedTranscriptionCounts[meetingID] = max(1, records.count)
                    markPendingTranscriptionBlocked(
                        meetingID: meetingID,
                        message: "静音片段清理失败，待识别音频已保留：\(error.localizedDescription)"
                    )
                    break
                }
                continue
            }

            guard let asrSource = defaultModelSource(type: .asr),
                  asrSource.baseURL.hasPrefix("mock://") || !asrSource.baseURL.contains("example.com") else {
                let shouldContinue = await recordPendingTranscriptionFailure(
                    item: item,
                    queue: pendingTranscriptionQueue,
                    message: "未配置可用的默认 ASR。"
                )
                if !shouldContinue { break }
                continue
            }

            do {
                let asr = try await transcribeRecordingChunk(item.chunk, using: asrSource)
                guard !asr.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    let shouldContinue = await recordPendingTranscriptionFailure(
                        item: item,
                        queue: pendingTranscriptionQueue,
                        message: "ASR 未返回文字。"
                    )
                    if !shouldContinue { break }
                    continue
                }
                let segment = try appendASRSegment(
                    asr,
                    meetingID: meetingID,
                    sequence: item.chunk.sequence,
                    speaker: disabledSpeakerResolution()
                )
                try await pendingTranscriptionQueue.markSucceeded(id: item.record.id)
                unresolvedTranscriptionCounts[meetingID] = 0
                if selectedMeetingID == meetingID {
                    statusMessage = "已处理实时音频片段：\(segment.rawText)"
                }
            } catch {
                let shouldContinue = await recordPendingTranscriptionFailure(
                    item: item,
                    queue: pendingTranscriptionQueue,
                    message: errorDescription(from: error),
                    allowRetry: Self.shouldAutomaticallyRetryASR(after: error)
                )
                if !shouldContinue { break }
            }
        }
    }

    private func recordPendingTranscriptionFailure(
        item: PendingTranscriptionItem,
        queue: PendingTranscriptionQueue,
        message: String,
        allowRetry: Bool = true
    ) async -> Bool {
        do {
            let disposition = try await queue.markFailed(
                id: item.record.id,
                allowRetry: allowRetry
            )
            switch disposition {
            case .retryable(let attemptCount):
                if selectedMeetingID == item.record.meetingID {
                    statusMessage = "实时转写失败，正在重试（\(attemptCount)/\(PendingTranscriptionQueue.defaultMaximumAttempts)）：\(message)"
                }
                try? await Task.sleep(for: .milliseconds(400 * attemptCount))
                return true
            case .exhausted:
                let records = await queue.pendingRecords(meetingID: item.record.meetingID)
                unresolvedTranscriptionCounts[item.record.meetingID] = records.count
                let failureSummary = allowRetry ? "实时转写连续失败" : "实时转写已暂停自动重试"
                markPendingTranscriptionBlocked(
                    meetingID: item.record.meetingID,
                    message: "\(failureSummary)，待识别音频已保留：\(message)"
                )
                return false
            }
        } catch {
            unresolvedTranscriptionCounts[item.record.meetingID, default: 0] += 1
            markPendingTranscriptionBlocked(
                meetingID: item.record.meetingID,
                message: "待转写音频状态保存失败：\(error.localizedDescription)"
            )
            return false
        }
    }

    private func markPendingTranscriptionBlocked(meetingID: Meeting.ID, message: String) {
        postprocessingMeetingIDs.remove(meetingID)
        updateMeeting(id: meetingID) { meeting in
            meeting.status = .failed
        }
        if selectedMeetingID == meetingID {
            statusMessage = message
        }
    }

    static func shouldAutomaticallyRetryASR(after error: Error) -> Bool {
        if error is CancellationError {
            return false
        }
        guard let urlError = error as? URLError else {
            return true
        }
        return urlError.code != .timedOut && urlError.code != .cancelled
    }

    private func disabledSpeakerResolution() -> LiveSpeakerResolution {
        LiveSpeakerResolution(
            label: "未分配发言人",
            autoLabel: "未分配发言人",
            personID: nil,
            personName: nil,
            confidence: 0,
            embedding: nil
        )
    }

    /// 静音判定：整块 RMS 低于 `silenceRMSThreshold`（≈ -50 dBFS）即视为空白，
    /// 用于跳过 ASR 避免大量幻觉重复。
    static let silenceRMSThreshold: Float = 0.003
    static func isNearSilentChunk(_ chunk: AudioChunk) -> Bool {
        !SpeechQualityGate.analyze(chunk).shouldTranscribe
    }

    private func makeCaptureSession(for source: CaptureSource) -> AudioCaptureSession {
        if let makeCapture = recordingDependencies.makeCapture { return makeCapture(source) }
        let microphoneDeviceID = selectedMicrophoneDeviceID.isEmpty ? nil : selectedMicrophoneDeviceID
        switch Self.normalizedCaptureSource(source) {
        case .microphone:
            return MicrophoneCapture(deviceID: microphoneDeviceID)
        case .screenAudio:
            return ScreenAudioCapture()
        case .mixed:
            return MixedAudioCapture(microphoneDeviceID: microphoneDeviceID)
        case .appAudio, .systemAudio, .imported:
            // normalizedCaptureSource 已兼容旧数据，永远不会到这里。
            return ScreenAudioCapture()
        }
    }

    private func refreshMicrophoneDevices(preferredDeviceID: String?) {
        let devices = MicrophoneDeviceCatalog.availableDevices()
        let selectedID = MicrophoneSelectionPolicy.preferredDeviceID(
            devices: devices,
            persistedDeviceID: preferredDeviceID?.isEmpty == false ? preferredDeviceID : nil,
            systemDefaultDeviceID: MicrophoneDeviceCatalog.systemDefaultDeviceID(),
            isBluetoothOutput: MicrophoneDeviceCatalog.isBluetoothDefaultOutput()
        )
        microphoneDevices = devices
        selectedMicrophoneDeviceID = selectedID ?? ""
        if let selectedID, store != nil {
            persistAppSetting(AppSettingKey.microphoneDeviceID, value: selectedID)
        }
    }

    private func makeAudioCaptureCallbacks(captureID: UUID) -> AudioCaptureCallbacks {
        let callbackBuffer = captureCallbackBuffer
        return AudioCaptureCallbacks(
            onChunk: { [weak self] chunk in
                callbackBuffer.append(.mixed(chunk))
                Task { @MainActor in
                    guard let self, self.activeCaptureID == captureID else {
                        callbackBuffer.reset()
                        return
                    }
                    self.drainCaptureCallbackBuffer()
                }
            },
            onTrackChunk: { [weak self] track, chunk in
                callbackBuffer.append(.track(track, chunk))
                Task { @MainActor in
                    guard let self, self.activeCaptureID == captureID else {
                        callbackBuffer.reset()
                        return
                    }
                    self.drainCaptureCallbackBuffer()
                }
            },
            onLevel: { [weak self] level in
                Task { @MainActor in
                    guard let self, self.activeCaptureID == captureID else {
                        return
                    }
                    guard level.isFinite else {
                        self.inputLevel = 0
                        return
                    }
                    self.inputLevel = min(max(Double(level), 0), 1)
                }
            },
            onError: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.activeCaptureID == captureID else {
                        return
                    }
                    self.statusMessage = "采集错误：\(self.errorDescription(from: error))"
                }
            }
        )
    }

    private func drainCaptureCallbackBuffer() {
        for event in captureCallbackBuffer.drain() {
            switch event {
            case .mixed(let chunk):
                handleLiveChunk(chunk)
            case .track(let track, let chunk):
                handleTrackChunk(track, chunk)
            }
        }
    }

    private func warmUpRealtimeModels() async throws {
        if let warmUp = recordingDependencies.warmUp { try await warmUp(); return }
        let asrSource: ModelSource
        do {
            asrSource = try RealtimeASRWarmupPreflight.validate(asr: defaultModelSource(type: .asr))
        } catch {
            switch error {
            case RealtimeModelWarmupError.missingASR,
                 RealtimeModelWarmupError.invalidASRBaseURL:
                throw RecordingStartupError.asrWarmup(errorDescription(from: error))
            default:
                throw RecordingStartupError.asrWarmup(error.localizedDescription)
            }
        }

        let warmupChunk = AudioChunk(
            sequence: 0,
            startMs: 0,
            endMs: 300,
            samples: Array(repeating: 0, count: 4_800),
            format: AudioFormatDescription(sampleRate: 16_000, channels: 1)
        )

        do {
            if asrSource.baseURL.hasPrefix("mock://") {
                _ = try await MockASRClient(text: "").transcribe(chunk: warmupChunk)
            } else {
                    _ = try await OpenAICompatibleASRClient(
                        source: asrSource,
                        uploader: URLSessionDataUploader(session: HTTPSessionFactory.asr())
                    ).transcribe(chunk: warmupChunk)
            }
        } catch {
            throw RecordingStartupError.asrWarmup(error.localizedDescription)
        }
    }

    private func errorDescription(from error: Error) -> String {
        if let captureError = error as? AudioCaptureError {
            return captureError.displayMessage
        }
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    private func errorTypeDescription(from error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain)#\(nsError.code)"
    }

    private func prepareMeetingAudioWriter() throws {
        guard let activeRecordingMeetingID else {
            throw RecordingWriterError.missingMeeting
        }
        let audioURL = meetingAudioURL(meetingID: activeRecordingMeetingID, fileName: "recording.wav")
        let microphoneURL = selectedCaptureSource == .mixed ? meetingAudioURL(meetingID: activeRecordingMeetingID, fileName: "microphone.wav") : nil
        let computerURL = selectedCaptureSource == .mixed ? meetingAudioURL(meetingID: activeRecordingMeetingID, fileName: "computer.wav") : nil
        meetingAudioWriters = try MeetingAudioTrackWriters(
            mixedURL: audioURL,
            microphoneURL: microphoneURL,
            computerURL: computerURL
        )
        updateMeeting(id: activeRecordingMeetingID) { meeting in
            meeting.audioFilePath = audioURL.path
            meeting.microphoneAudioFilePath = microphoneURL?.path
            meeting.computerAudioFilePath = computerURL?.path
            meeting.diarizationStatus = .notStarted
        }
    }

    private func finishMeetingAudioWriter() {
        do {
            try meetingAudioWriters?.finish()
        } catch {
            statusMessage = "会议音频文件保存失败：\(error.localizedDescription)"
        }
        meetingAudioWriters = nil
    }

    private func waitForPendingTranscriptionWrites(meetingID: Meeting.ID) async {
        while pendingTranscriptionWriteCounts[meetingID, default: 0] > 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitForPendingLiveTranscription(meetingID: Meeting.ID) async {
        while pendingTranscriptionWriteCounts[meetingID, default: 0] > 0
            || pendingTranscriptionWorkers[meetingID] != nil {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let pendingTranscriptionQueue else {
            unresolvedTranscriptionCounts[meetingID, default: 0] += 1
            return
        }
        let records = await pendingTranscriptionQueue.pendingRecords(meetingID: meetingID)
        unresolvedTranscriptionCounts[meetingID] = records.count
    }

    private func finishRecoveredTranscriptionIfNeeded(meetingID: Meeting.ID) async {
        guard activeRecordingMeetingID != meetingID,
              recordingFinalizationTasks[meetingID] == nil,
              pendingTranscriptionWriteCounts[meetingID, default: 0] == 0,
              let pendingTranscriptionQueue,
              await pendingTranscriptionQueue.isDrained(meetingID: meetingID),
              let meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.endedAt != nil,
              meeting.status == .processing || meeting.status == .failed else {
            return
        }
        unresolvedTranscriptionCounts[meetingID] = 0
        startPostprocessing(meetingID: meetingID)
    }

    private func suspendPendingTranscriptionsAfterRestart() async {
        guard let pendingTranscriptionQueue else { return }
        let records = await pendingTranscriptionQueue.pendingRecords()
        for meetingID in Set(records.map(\.meetingID)) where meetings.contains(where: { $0.id == meetingID }) {
            let pendingCount = records.lazy.filter { $0.meetingID == meetingID }.count
            unresolvedTranscriptionCounts[meetingID] = pendingCount
            postprocessingMeetingIDs.remove(meetingID)
            recentlyCompletedMeetingIDs.remove(meetingID)
            updateMeeting(id: meetingID) { meeting in
                meeting.status = .failed
            }
            _ = setPostprocessRecoveryPending(false, meetingID: meetingID)
            if selectedMeetingID == meetingID {
                statusMessage = "发现 \(pendingCount) 个上次遗留的待转写片段，已暂停自动恢复，避免占用模型服务。"
            }
        }
    }

    private func resumeBackgroundProcessingIfNeeded() async {
        await suspendPendingTranscriptionsAfterRestart()
        let audioImportMeetingIDs = Set(audioImportJobsByMeeting.values
            .filter { $0.stage != .failed && $0.stage != .completed }
            .map(\.meetingID))
        let pendingMeetingIDs: Set<Meeting.ID>
        if let pendingTranscriptionQueue {
            pendingMeetingIDs = Set(await pendingTranscriptionQueue.pendingRecords().map(\.meetingID))
        } else {
            pendingMeetingIDs = []
        }
        let activeProcessingMeetingIDs = Set(
            meetings.lazy.filter { $0.status == .processing }.map(\.id)
        ).union(audioImportMeetingIDs)
        let staleRecoveryMeetingIDs = pendingPostprocessRecoveryMeetingIDs.subtracting(
            activeProcessingMeetingIDs.union(pendingMeetingIDs)
        )
        for meetingID in staleRecoveryMeetingIDs {
            _ = setPostprocessRecoveryPending(false, meetingID: meetingID)
        }
        let recoverableMeetingIDs = meetings.lazy
            .filter { meeting in
                self.pendingPostprocessRecoveryMeetingIDs.contains(meeting.id)
                    && meeting.status == .processing
                    && meeting.endedAt != nil
                    && !pendingMeetingIDs.contains(meeting.id)
                    && !audioImportMeetingIDs.contains(meeting.id)
            }
            .map(\.id)
        for meetingID in recoverableMeetingIDs {
            startPostprocessing(meetingID: meetingID)
        }

        let interruptedUnknownProcessingIDs = meetings.lazy
            .filter { meeting in
                meeting.status == .processing
                    && meeting.endedAt != nil
                    && !pendingMeetingIDs.contains(meeting.id)
                    && !self.pendingPostprocessRecoveryMeetingIDs.contains(meeting.id)
                    && !audioImportMeetingIDs.contains(meeting.id)
            }
            .map(\.id)
        for meetingID in interruptedUnknownProcessingIDs {
            updateMeeting(id: meetingID) { meeting in
                meeting.status = .failed
            }
        }
    }

    private var hasActiveRecordingWork: Bool {
        activeRecordingMeetingID != nil
            || activeCapture != nil
            || isCaptureTransitioning
            || recordingStartupState == .starting
            || recordingStartupState == .recording
            || recordingStartupState == .paused
    }

    @discardableResult
    private func ensurePersistenceAvailable(action: String) -> Bool {
        guard store != nil else {
            statusMessage = "本地数据库不可用，不能\(action)。请先恢复数据库后再继续。"
            return false
        }
        return true
    }

    private static func normalizedCaptureSource(_ source: CaptureSource) -> CaptureSource {
        switch source {
        case .appAudio, .systemAudio:
            return .screenAudio
        case .imported:
            return .microphone
        case .microphone, .screenAudio, .mixed:
            return source
        }
    }

    private func meetingAudioURL(meetingID: Meeting.ID, fileName: String) -> URL {
        meetingAudioDirectoryURL(meetingID: meetingID).appendingPathComponent(fileName)
    }

    private static var pendingTranscriptionRootURL: URL {
        ApplicationDataDirectory.rootURL
            .appendingPathComponent("PendingASR", isDirectory: true)
    }




    private func meetingAudioDirectoryURL(meetingID: Meeting.ID) -> URL {
        (recordingDependencies.audioRootURL ?? ApplicationDataDirectory.rootURL)
            .appendingPathComponent("Meetings", isDirectory: true)
            .appendingPathComponent(meetingID, isDirectory: true)
    }

    private func safeFilename(_ value: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        let cleaned = value
            .components(separatedBy: illegal)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "会议纪要" : cleaned
    }

    private func deleteMeetingAudioDirectory(for meeting: Meeting) -> Error? {
        let directoryURL = meetingAudioDirectoryURL(meetingID: meeting.id)
        guard FileManager.default.fileExists(atPath: directoryURL.path) else {
            return nil
        }
        do {
            try FileManager.default.removeItem(at: directoryURL)
            return nil
        } catch {
            return error
        }
    }

    func finalizeStoppedMeeting(meetingID: Meeting.ID) {
        let unresolvedCount = unresolvedTranscriptionCounts[meetingID, default: 0]
        if unresolvedCount > 0 {
            postprocessingMeetingIDs.remove(meetingID)
            _ = setPostprocessRecoveryPending(false, meetingID: meetingID)
            updateMeeting(id: meetingID) { meeting in
                meeting.status = .failed
            }
            if selectedMeetingID == meetingID {
                statusMessage = "录音已保存，但有 \(unresolvedCount) 个实时片段未完成转写；已保留待恢复数据，不会生成会议纪要。"
            }
            return
        }
        startPostprocessing(meetingID: meetingID)
    }

    func startPostprocessing(meetingID: Meeting.ID) {
        guard meetings.contains(where: { $0.id == meetingID }),
              postprocessingTasks[meetingID] == nil else {
            return
        }
        guard pendingPostprocessRecoveryMeetingIDs.contains(meetingID)
                || setPostprocessRecoveryPending(true, meetingID: meetingID) else {
            postprocessingMeetingIDs.remove(meetingID)
            updateMeeting(id: meetingID) { meeting in
                meeting.status = .failed
            }
            if selectedMeetingID == meetingID {
                statusMessage = "会议纪要生成未启动：无法保存恢复状态。"
            }
            return
        }

        updateMeeting(id: meetingID) { meeting in
            meeting.status = .processing
        }
        postprocessingMeetingIDs.insert(meetingID)
        recentlyCompletedMeetingIDs.remove(meetingID)
        let queuedModelName = defaultModelSource(type: .agent).flatMap { $0.selectedModel ?? $0.name } ?? "未配置"
        appendDebugLog(
            category: "纪要",
            message: "自动纪要生成已加入队列：模型=\(queuedModelName)；等待转写完成后生成。",
            meetingID: meetingID
        )
        if selectedMeetingID == meetingID {
            let sourceMessage = meetings.first(where: { $0.id == meetingID })?.captureSource == .imported
                ? "转写记录已导入"
                : "录音已保存"
            statusMessage = "\(sourceMessage)，会议纪要已加入生成队列，将按顺序生成并更新标题。"
        }

        let task = Task { [weak self] in
            guard let self else { return }
            let completed = await self.runPostprocess(meetingID: meetingID)
            self.finishPostprocessing(meetingID: meetingID, completed: completed)
        }
        postprocessingTasks[meetingID] = task
    }

    func waitForPostprocessing(meetingID: Meeting.ID) async {
        while postprocessingTasks[meetingID] != nil || recordingFinalizationTasks[meetingID] != nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func generateStandardMeetingMinutes(
        meeting: Meeting,
        segments: [TranscriptSegment],
        source: ModelSource,
        prompt: String,
        additionalPrompt: String = "",
        notes: [MeetingNoteContent] = [],
        preserveManualActions: Bool = true,
        replaceManualContent: Bool = false
    ) async throws -> MeetingMinutesArtifact {
        var lastErrorDescription = "未知错误"

        for attempt in 1...Self.standardMinutesGenerationAttempts {
            do {
                return try await meetingMinutesGenerator.generate(
                    meeting: meeting,
                    segments: segments,
                    source: source,
                    vocabulary: meetingMinutesVocabulary,
                    prompt: prompt,
                    additionalPrompt: additionalPrompt,
                    notes: notes,
                    preserveManualActions: preserveManualActions,
                    replaceManualContent: replaceManualContent
                )
            } catch let error as MeetingMinutesEditError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastErrorDescription = errorDescription(from: error)
                guard attempt < Self.standardMinutesGenerationAttempts else { break }
                appendDebugLog(
                    category: "纪要",
                    message: "标准纪要生成第 \(attempt) 次失败：失败原因=\(lastErrorDescription)；错误类型=\(errorTypeDescription(from: error))；将自动重试。",
                    meetingID: meeting.id
                )
                if selectedMeetingID == meeting.id {
                    statusMessage = "标准会议纪要第 \(attempt) 次生成失败，正在自动重试（\(attempt + 1)/\(Self.standardMinutesGenerationAttempts)）。"
                }
                try await Task.sleep(for: .milliseconds(250 * attempt))
            }
        }

        throw StandardMinutesGenerationFailure(
            attempts: Self.standardMinutesGenerationAttempts,
            reason: lastErrorDescription
        )
    }

    private func markStandardMinutesGenerationFailed(
        meetingID: Meeting.ID,
        error: Error,
        source: ModelSource? = nil,
        mode: String = "自动"
    ) {
        let reason = errorDescription(from: error)
        let modelName = source.flatMap { $0.selectedModel ?? $0.name } ?? "未知"
        updateMeeting(id: meetingID) {
            $0.status = .failed
            $0.minutesGenerationError = reason
        }
        _ = setPostprocessRecoveryPending(false, meetingID: meetingID)
        recentlyCompletedMeetingIDs.remove(meetingID)
        appendDebugLog(
            category: "纪要",
            message: "标准纪要生成失败：阶段=标准会议纪要；方式=\(mode)；模型=\(modelName)；失败原因=\(reason)；错误类型=\(errorTypeDescription(from: error))。",
            meetingID: meetingID
        )
        if selectedMeetingID == meetingID {
            refreshExportPreview()
            statusMessage = "标准会议纪要生成失败：\(reason) 可重新生成。"
        }
    }

    private func finishPostprocessing(meetingID: Meeting.ID, completed: Bool) {
        postprocessingTasks[meetingID] = nil
        postprocessingMeetingIDs.remove(meetingID)
        guard completed,
              meetings.contains(where: { $0.id == meetingID }) else {
            return
        }
        _ = setPostprocessRecoveryPending(false, meetingID: meetingID)
        recentlyCompletedMeetingIDs.insert(meetingID)
    }

    @discardableResult
    private func runPostprocess(meetingID: Meeting.ID) async -> Bool {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else {
            return false
        }
        let segments = segmentsByMeeting[meetingID, default: []].sorted(by: { $0.startMs < $1.startMs })
        let notes: [MeetingNoteContent]
        do {
            notes = try loadMeetingNoteContents(meetingID: meetingID, includeOriginalData: true)
        } catch {
            let reason = errorDescription(from: error)
            updateMeeting(id: meetingID) {
                $0.status = .failed
                $0.minutesGenerationError = "读取会议笔记失败：\(reason)"
            }
            appendDebugLog(
                category: "纪要",
                message: "自动纪要生成失败：阶段=读取会议笔记；失败原因=\(reason)；错误类型=\(errorTypeDescription(from: error))。",
                meetingID: meetingID
            )
            return false
        }
        guard !segments.isEmpty else {
            updateMeeting(id: meetingID) { meeting in
                meeting.status = .done
                meeting.minutesGenerationError = nil
            }
            if selectedMeetingID == meetingID {
                statusMessage = "会议没有可用转写内容，未生成会议纪要。"
                refreshExportPreview()
            }
            return true
        }
        guard let source = defaultModelSource(type: .agent),
              source.baseURL.hasPrefix("mock://") || !source.baseURL.contains("example.com") else {
            let reason = "未配置可用纪要模型"
            appendDebugLog(
                category: "纪要",
                message: "自动纪要生成失败：阶段=模型配置；失败原因=\(reason)。",
                meetingID: meetingID
            )
            if meeting.captureSource == .imported {
                updateMeeting(id: meetingID) {
                    $0.status = .failed
                    $0.minutesGenerationError = "未配置可用纪要模型。"
                }
            } else {
                updateMeeting(id: meetingID) {
                    $0.status = .done
                    $0.minutesGenerationError = nil
                }
            }
            if selectedMeetingID == meetingID {
                statusMessage = meeting.captureSource == .imported
                    ? "标准会议纪要生成失败：未配置可用纪要模型。"
                    : "未配置可用纪要模型，已保留原始转写，可稍后手动生成会议纪要。"
                refreshExportPreview()
            }
            return meeting.captureSource != .imported
        }

        if source.supportsVision {
            setMeetingNoteImageVisionStatus(notes, status: .processing)
        }

        do {
            let artifact = try await generateStandardMeetingMinutes(
                meeting: meeting,
                segments: segments,
                source: source,
                prompt: meetingMinutesPrompt,
                notes: notes
            )
            guard !Task.isCancelled,
                  meetings.contains(where: { $0.id == meetingID }) else {
                setMeetingNoteImageVisionStatus(notes, status: .pending)
                return false
            }
            meetingMinutesArtifacts[meetingID] = artifact
            // 外部系统交接不属于会议整理流程。
            persistMeetingNoteVisionResults(artifact.noteVisionResults)
            persistMeetingNoteVisionFailures(artifact.noteVisionFailures)
            updateMeeting(id: meetingID) {
                $0.status = .done
                $0.minutesGenerationError = nil
            }
            appendDebugLog(category: "纪要", message: "自动纪要生成完成。", meetingID: meetingID)
            var generatedTitle: String?
            var titleUpdateError: Error?
            do {
                generatedTitle = try persistGeneratedMeetingTitle(
                    meeting: meeting,
                    artifact: artifact
                )
            } catch {
                titleUpdateError = error
            }
            if selectedMeetingID == meetingID {
                refreshExportPreview()
                if let titleUpdateError {
                    setMinutesCompletionMessage("会议纪要已生成，但标题更新失败：\(titleUpdateError.localizedDescription)。", meetingID: meetingID)
                } else {
                    let titleMessage = generatedTitle.map { "，标题已更新为“\($0)”" } ?? ""
                    let imageMessage = artifact.noteVisionFailures.isEmpty
                        ? ""
                        : "；\(artifact.noteVisionFailures.count) 张图片识别失败，已保留原因且未影响纪要生成"
                    setMinutesCompletionMessage("会议纪要已生成\(titleMessage)\(imageMessage)，可导出 MD 或 HTML。", meetingID: meetingID)
                }
            }
        } catch is CancellationError {
            setMeetingNoteImageVisionStatus(notes, status: .pending)
            return false
        } catch {
            setMeetingNoteImageVisionStatus(notes, status: .pending)
            markStandardMinutesGenerationFailed(meetingID: meetingID, error: error, source: source, mode: "自动")
            return false
        }
        return true
    }

    private func persistGeneratedMeetingTitle(
        meeting: Meeting,
        artifact: MeetingMinutesArtifact
    ) throws -> String? {
        guard MeetingTitleGeneration.shouldReplace(title: meeting.title),
              artifact.document.meetingName != meeting.title,
              let store,
              let persisted = try store.updateGeneratedMeetingTitle(
                  id: meeting.id,
                  expectedTitle: meeting.title,
                  title: artifact.document.meetingName
              ),
              let index = meetings.firstIndex(where: { $0.id == meeting.id }) else {
            return nil
        }
        meetings[index] = persisted
        refreshVisibleMeetings()
        return persisted.title
    }

    @discardableResult
    func addPerson() -> VoiceprintPerson.ID? {
        guard ensurePersistenceAvailable(action: "新增人员"), let store else {
            return nil
        }
        let defaultName = Self.uniqueDefaultName(
            prefix: "新同事",
            existing: people.map(\.displayName)
        )
        let person = VoiceprintPerson(
            id: UUID().uuidString,
            displayName: defaultName
        )
        do {
            try store.upsertPerson(person)
            people.append(person)
            libraryStatusMessage = "已新增人员。"
            return person.id
        } catch {
            libraryStatusMessage = "人员新增失败：\(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func savePerson(_ value: VoiceprintPerson) -> Bool {
        guard ensurePersistenceAvailable(action: "保存人员"), let store else {
            return false
        }
        var person = value
        person.displayName = person.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        person.jobTitle = person.jobTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        person.responsibilities = person.responsibilities.trimmingCharacters(in: .whitespacesAndNewlines)
        person.zentaoAccount = person.zentaoAccount.trimmingCharacters(in: .whitespacesAndNewlines)
        person.zentaoUserID = person.zentaoUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        person.aliases = Self.cleanedList(person.aliases, excluding: person.displayName)
            .filter { !LibraryPlaceholderPolicy.isGeneratedPersonName($0) }
        person.roleTags = Self.cleanedList(person.roleTags)
        guard !person.displayName.isEmpty else {
            libraryStatusMessage = "人员姓名不能为空。"
            return false
        }
        if let previous = people.first(where: { $0.id == person.id }),
           previous.displayName != person.displayName,
           !LibraryPlaceholderPolicy.isGeneratedPersonName(previous.displayName) {
            person.aliases = Self.cleanedList(person.aliases + [previous.displayName], excluding: person.displayName)
        }
        if let conflict = vocabularyConflict(
            canonicalName: person.displayName,
            aliases: person.aliases,
            excludingPersonID: person.id,
            excludingTerminologyID: nil,
            isActive: person.isActive
        ) {
            libraryStatusMessage = conflict
            return false
        }
        if person.isActive,
           !person.zentaoAccount.isEmpty,
           let duplicate = people.first(where: {
               $0.id != person.id && $0.isActive
                   && $0.zentaoAccount.caseInsensitiveCompare(person.zentaoAccount) == .orderedSame
           }) {
            libraryStatusMessage = "禅道账号已映射给“\(duplicate.displayName)”。"
            return false
        }
        do {
            try store.upsertPerson(person)
            if let index = people.firstIndex(where: { $0.id == person.id }) {
                people[index] = person
            } else {
                people.append(person)
            }
            if currentUserPersonID == person.id, !person.isActive {
                _ = setCurrentUserPerson(nil)
            }
            normalizeWorkItemReadinessIfNeeded()
            libraryStatusMessage = "人员“\(person.displayName)”已保存。"
            return true
        } catch {
            libraryStatusMessage = "人员保存失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func setCurrentUserPerson(_ personID: VoiceprintPerson.ID?) -> Bool {
        guard ensurePersistenceAvailable(action: "设置当前用户"), let store else {
            return false
        }
        if let personID,
           !people.contains(where: { $0.id == personID && $0.isActive }) {
            libraryStatusMessage = "只能将启用中的人员设为当前用户。"
            return false
        }
        do {
            try store.setAppSetting(AppSettingKey.currentUserPersonID, value: personID ?? "")
            currentUserPersonID = personID
            if let personID, let person = people.first(where: { $0.id == personID }) {
                libraryStatusMessage = "已将“\(person.displayName)”设为当前用户。"
            } else {
                libraryStatusMessage = "已取消当前用户标记。"
            }
            return true
        } catch {
            libraryStatusMessage = "当前用户保存失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func deletePerson(_ personID: VoiceprintPerson.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "删除人员"), let store else {
            return false
        }
        do {
            try store.deletePerson(id: personID)
            people.removeAll { $0.id == personID }
            voiceprintSamples.removeAll { $0.personID == personID }
            if currentUserPersonID == personID {
                currentUserPersonID = nil
                try? store.setAppSetting(AppSettingKey.currentUserPersonID, value: "")
            }
            normalizeWorkItemReadinessIfNeeded()
            libraryStatusMessage = "人员已删除。"
            return true
        } catch {
            libraryStatusMessage = "人员删除失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func addTerminologyEntry() -> TerminologyEntry.ID? {
        guard ensurePersistenceAvailable(action: "新增常用词"), let store else {
            return nil
        }
        let defaultName = Self.uniqueDefaultName(
            prefix: "新专有名词",
            existing: terminologyEntries.map(\.canonicalName)
        )
        let entry = TerminologyEntry(
            id: UUID().uuidString,
            canonicalName: defaultName
        )
        do {
            try store.upsertTerminologyEntry(entry)
            terminologyEntries.append(entry)
            terminologyEntries.sort { $0.canonicalName.localizedStandardCompare($1.canonicalName) == .orderedAscending }
            libraryStatusMessage = "已新增常用词。"
            return entry.id
        } catch {
            libraryStatusMessage = "常用词新增失败：\(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func saveTerminologyEntry(_ value: TerminologyEntry) -> Bool {
        guard ensurePersistenceAvailable(action: "保存常用词"), let store else {
            return false
        }
        var entry = value
        entry.canonicalName = entry.canonicalName.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.category = entry.category.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.notes = entry.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.aliases = Self.cleanedList(entry.aliases, excluding: entry.canonicalName)
            .filter { !LibraryPlaceholderPolicy.isGeneratedTerminologyName($0) }
        guard !entry.canonicalName.isEmpty else {
            libraryStatusMessage = "标准名称不能为空。"
            return false
        }
        if let previous = terminologyEntries.first(where: { $0.id == entry.id }),
           previous.canonicalName != entry.canonicalName,
           !LibraryPlaceholderPolicy.isGeneratedTerminologyName(previous.canonicalName) {
            entry.aliases = Self.cleanedList(entry.aliases + [previous.canonicalName], excluding: entry.canonicalName)
        }
        if let conflict = vocabularyConflict(
            canonicalName: entry.canonicalName,
            aliases: entry.aliases,
            excludingPersonID: nil,
            excludingTerminologyID: entry.id,
            isActive: entry.isActive
        ) {
            libraryStatusMessage = conflict
            return false
        }
        do {
            try store.upsertTerminologyEntry(entry)
            if let index = terminologyEntries.firstIndex(where: { $0.id == entry.id }) {
                terminologyEntries[index] = entry
            } else {
                terminologyEntries.append(entry)
            }
            terminologyEntries.sort { $0.canonicalName.localizedStandardCompare($1.canonicalName) == .orderedAscending }
            libraryStatusMessage = "常用词“\(entry.canonicalName)”已保存。"
            return true
        } catch {
            libraryStatusMessage = "常用词保存失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func deleteTerminologyEntry(_ entryID: TerminologyEntry.ID) -> Bool {
        guard ensurePersistenceAvailable(action: "删除常用词"), let store else {
            return false
        }
        do {
            try store.deleteTerminologyEntry(id: entryID)
            terminologyEntries.removeAll { $0.id == entryID }
            libraryStatusMessage = "常用词已删除。"
            return true
        } catch {
            libraryStatusMessage = "常用词删除失败：\(error.localizedDescription)"
            return false
        }
    }

    private var meetingMinutesVocabulary: MeetingMinutesVocabulary {
        MeetingMinutesVocabulary(
            terminologyEntries: terminologyEntries,
            people: people
        )
    }

    private func vocabularyConflict(
        canonicalName: String,
        aliases: [String],
        excludingPersonID: VoiceprintPerson.ID?,
        excludingTerminologyID: TerminologyEntry.ID?,
        isActive: Bool
    ) -> String? {
        guard isActive else { return nil }
        let candidateTokens = Set(
            Self.cleanedList([canonicalName] + aliases).map { $0.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "zh_CN")
            ) }
        )
        for person in people where person.isActive && person.id != excludingPersonID {
            let existing = Set(Self.cleanedList([person.displayName] + person.aliases).map {
                $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "zh_CN"))
            })
            if let duplicate = candidateTokens.intersection(existing).first {
                return "称呼“\(duplicate)”已属于人员“\(person.displayName)”。"
            }
        }
        for entry in terminologyEntries where entry.isActive && entry.id != excludingTerminologyID {
            let existing = Set(Self.cleanedList([entry.canonicalName] + entry.aliases).map {
                $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "zh_CN"))
            })
            if let duplicate = candidateTokens.intersection(existing).first {
                return "称呼“\(duplicate)”已属于常用词“\(entry.canonicalName)”。"
            }
        }
        return nil
    }

    private static func cleanedList(_ values: [String], excluding excluded: String? = nil) -> [String] {
        let normalizedExcluded = excluded?.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen: Set<String> = []
        return values.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.caseInsensitiveCompare(normalizedExcluded ?? "") != .orderedSame else {
                return nil
            }
            let key = trimmed.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "zh_CN")
            )
            return seen.insert(key).inserted ? trimmed : nil
        }
    }

    private static func uniqueDefaultName(prefix: String, existing: [String]) -> String {
        let names = Set(existing)
        var index = 1
        while names.contains("\(prefix) \(index)") {
            index += 1
        }
        return "\(prefix) \(index)"
    }

    private func removeGeneratedPlaceholderAliasesIfNeeded() {
        guard let store else { return }
        var removedCount = 0
        do {
            for index in people.indices {
                let aliases = people[index].aliases.filter {
                    !LibraryPlaceholderPolicy.isGeneratedPersonName($0)
                }
                guard aliases != people[index].aliases else { continue }
                removedCount += people[index].aliases.count - aliases.count
                people[index].aliases = aliases
                try store.upsertPerson(people[index])
            }
            for index in terminologyEntries.indices {
                let aliases = terminologyEntries[index].aliases.filter {
                    !LibraryPlaceholderPolicy.isGeneratedTerminologyName($0)
                }
                guard aliases != terminologyEntries[index].aliases else { continue }
                removedCount += terminologyEntries[index].aliases.count - aliases.count
                terminologyEntries[index].aliases = aliases
                try store.upsertTerminologyEntry(terminologyEntries[index])
            }
            if removedCount > 0 {
                libraryStatusMessage = "已清理 \(removedCount) 个系统占位称呼。"
            }
        } catch {
            libraryStatusMessage = "系统占位称呼清理失败：\(error.localizedDescription)"
        }
    }

    private func findOrCreatePerson(named displayName: String) -> VoiceprintPerson {
        if let existingPerson = people.first(where: { $0.displayName == displayName }) {
            return existingPerson
        }
        let person = VoiceprintPerson(id: UUID().uuidString, displayName: displayName)
        people.append(person)
        persistPerson(person)
        return person
    }

    private func updateSelectedMeeting(_ update: (inout Meeting) -> Void) {
        guard let selectedMeetingID else {
            return
        }
        updateMeeting(id: selectedMeetingID, update: update)
    }

    private func updateMeeting(id: Meeting.ID, update: (inout Meeting) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else {
            return
        }
        let previous = meetings[index]
        var candidate = previous
        update(&candidate)
        guard candidate != previous else {
            return
        }
        guard let store else {
            statusMessage = "本地数据库不可用，会议修改未保存。"
            return
        }
        do {
            candidate.handoffStatus = .ignored
            candidate.handoffStartedAt = nil
            candidate.handoffCompletedAt = nil
            candidate.handoffContentHash = nil
            candidate.handoffError = nil
            try store.upsertMeeting(candidate)
            meetings[index] = candidate
            if previous.status != candidate.status
                || previous.isArchived != candidate.isArchived
                || previous.minutesGenerationError != candidate.minutesGenerationError {
                appendDebugLog(
                    category: "状态",
                    message: "会议状态：\(previous.status.rawValue)/归档=\(previous.isArchived) -> \(candidate.status.rawValue)/归档=\(candidate.isArchived)。",
                    meetingID: id
                )
            }
            refreshVisibleMeetings()
        } catch {
            statusMessage = "会议保存失败：\(error.localizedDescription)"
        }
    }

    private func updateSegment(segmentID: TranscriptSegment.ID, update: (inout TranscriptSegment) -> Void) {
        guard let selectedMeetingID,
              var segments = segmentsByMeeting[selectedMeetingID],
              let index = segments.firstIndex(where: { $0.id == segmentID }) else {
            return
        }
        let previous = segments[index]
        var candidate = previous
        update(&candidate)
        guard candidate != previous else {
            return
        }
        do {
            try persistSegmentOrThrow(candidate)
            segments[index] = candidate
            segmentsByMeeting[selectedMeetingID] = segments
        } catch {
            statusMessage = "片段保存失败：\(error.localizedDescription)"
        }
    }

    private func replaceSegment(_ segment: TranscriptSegment, refreshPreview: Bool = true) {
        guard var segments = segmentsByMeeting[segment.meetingID],
              let index = segments.firstIndex(where: { $0.id == segment.id }) else {
            return
        }
        segments[index] = segment
        segmentsByMeeting[segment.meetingID] = segments
        persistSegment(segment)
        if refreshPreview {
            refreshExportPreview()
        }
    }

    private func replaceSegments(_ replacementSegments: [TranscriptSegment], originalSegmentIDs: Set<TranscriptSegment.ID>) -> Bool {
        guard let meetingID = replacementSegments.first?.meetingID,
              var segments = segmentsByMeeting[meetingID] else {
            return false
        }
        let originalSegments = segments.filter { originalSegmentIDs.contains($0.id) }
        let decision = TranscriptSegmentReplacementPolicy.validate(
            replacementSegments: replacementSegments,
            originalSegments: originalSegments
        )
        guard decision.isAccepted else {
            statusMessage = "自动校正结果未替换原记录：\(decision.reason ?? "结果不完整，已保留原记录。")"
            refreshExportPreview()
            return false
        }
        segments.removeAll { originalSegmentIDs.contains($0.id) }
        segments.append(contentsOf: replacementSegments)
        segments.sort { $0.startMs < $1.startMs }
        segmentsByMeeting[meetingID] = segments
        for id in originalSegmentIDs where !replacementSegments.contains(where: { $0.id == id }) {
            do {
                try store?.deleteSegment(id: id)
            } catch {
                statusMessage = "旧片段删除失败：\(error.localizedDescription)"
            }
        }
        for segment in replacementSegments {
            persistSegment(segment)
        }
        refreshExportPreview()
        return true
    }

    private func persistDefaults(_ snapshot: AppPersistenceSnapshot) throws {
        for meeting in snapshot.meetings {
            try store?.upsertMeeting(meeting)
        }
        for segments in snapshot.segmentsByMeeting.values {
            for segment in segments {
                try store?.upsertSegment(segment)
            }
        }
        for person in snapshot.people {
            try store?.upsertPerson(person)
        }
        for entry in snapshot.terminologyEntries {
            try store?.upsertTerminologyEntry(entry)
        }
        for sample in snapshot.voiceprintSamples {
            try store?.upsertVoiceprintSample(sample)
        }
        for runs in snapshot.diarizationRunsByMeeting.values {
            for run in runs {
                try store?.upsertDiarizationRun(run)
            }
        }
        for mappings in snapshot.diarizationMappingsByMeeting.values {
            for mapping in mappings {
                try store?.upsertDiarizationSpeakerMapping(mapping)
            }
        }
        for source in snapshot.modelSources {
            try store?.upsertModelSource(source)
        }
        for (key, value) in snapshot.appSettings {
            try store?.setAppSetting(key, value: value)
        }
    }

    private func persistMeeting(_ meeting: Meeting) {
        do {
            try store?.upsertMeeting(meeting)
        } catch {
            statusMessage = "会议保存失败：\(error.localizedDescription)"
        }
    }

    private func recoverInterruptedMeetingsIfNeeded() {
        guard store != nil else {
            return
        }

        for index in meetings.indices {
            let meeting = meetings[index]
            guard (meeting.status == .recording && meeting.endedAt == nil) || meeting.status == .paused,
                  let startedAt = meeting.startedAt else {
                continue
            }

            let audioDurationMs = [
                meeting.audioFilePath,
                meeting.microphoneAudioFilePath,
                meeting.computerAudioFilePath
            ]
            .compactMap { path -> Int? in
                guard let path,
                      FileManager.default.fileExists(atPath: path) else {
                    return nil
                }
                return try? WAVAudioSegmentReader.durationMs(from: URL(fileURLWithPath: path))
            }
            .max() ?? 0

            let duration = audioDurationMs > 0
                ? TimeInterval(audioDurationMs) / 1_000
                : MeetingRecordingTimeline.fallbackDuration
            let recovered = MeetingRecordingTimeline.recovered(
                meeting,
                endingAt: startedAt.addingTimeInterval(duration)
            )
            guard recovered != meeting else {
                continue
            }
            meetings[index] = recovered
            persistMeeting(recovered)
        }
    }

    private func refreshVisibleMeetings() {
        visibleMeetings = Self.visibleMeetings(
            from: meetings,
            limit: visibleMeetingLimit
        )
        let resolvedSelection = MeetingCollectionPolicy.resolvedSelection(
            currentID: selectedMeetingID,
            allMeetingIDs: Set(meetings.map(\.id))
        )
        guard resolvedSelection != selectedMeetingID else {
            return
        }
        selectedMeetingID = resolvedSelection
        if selectedMeetingID == nil {
            refreshExportPreview()
        }
    }

    private func contentLockMessage(for meetingID: Meeting.ID) -> String {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else {
            return "会议不存在。"
        }
        if meeting.isArchived {
            return "会议已归档，请先恢复后再编辑。"
        }
        if isMeetingMinutesActive(meetingID) {
            return "会议纪要正在排队或生成，请等待完成后再编辑。"
        }
        if activeRecordingMeetingID == meetingID {
            return "会议正在录音，请先停止录音。"
        }
        return "当前会议暂不可编辑。"
    }

    private static func visibleMeetings(from meetings: [Meeting], limit: Int) -> [Meeting] {
        MeetingCollectionPolicy.sidebarMeetings(from: meetings, limit: limit)
    }

    private func persistSegment(_ segment: TranscriptSegment) {
        do {
            try persistSegmentOrThrow(segment)
        } catch {
            statusMessage = "片段保存失败：\(error.localizedDescription)"
        }
    }

    private func persistSegmentOrThrow(_ segment: TranscriptSegment) throws {
        guard let store else {
            throw AppStatePersistenceError.unavailable
        }
        try store.upsertSegment(segment)
    }

    private func persistPerson(_ person: VoiceprintPerson) {
        do {
            try store?.upsertPerson(person)
        } catch {
            statusMessage = "声纹人员保存失败：\(error.localizedDescription)"
        }
    }

    private func persistVoiceprintSample(_ sample: VoiceprintSample) {
        do {
            try store?.upsertVoiceprintSample(sample)
        } catch {
            statusMessage = "声纹样本保存失败：\(error.localizedDescription)"
        }
    }

    private func enrollVoiceprintSampleIfPossible(person: VoiceprintPerson, segment: TranscriptSegment) {
        enrollVoiceprintSamplesIfPossible(person: person, segments: [segment])
    }

    private func enrollVoiceprintSamplesIfPossible(person: VoiceprintPerson, segments: [TranscriptSegment]) {
        guard !segments.isEmpty else {
            return
        }
        guard let meeting = meetings.first(where: { $0.id == segments[0].meetingID }) else {
            return
        }
        let requests = segments.compactMap { segment -> (TranscriptSegment, String)? in
            guard let path = voiceprintAudioPath(for: segment, meeting: meeting) else {
                return nil
            }
            return (segment, path)
        }
        guard !requests.isEmpty else {
            statusMessage = "人工修正已保存，但没有找到对应录音，暂时无法加入声纹库。"
            return
        }

        statusMessage = "正在把人工确认的 \(requests.count) 段声音加入声纹库。"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard let source = self.defaultModelSource(type: .voiceprint),
                      source.baseURL == "sidecar://diarization" else {
                    self.statusMessage = "人工修正已保存，但声纹模型未启用，暂时无法加入声纹库。"
                    return
                }
                let token = DiarizationTokenResolver.resolve(
                    source: source,
                    environment: ProcessInfo.processInfo.environment
                )
                let transport = try self.makeFinalDiarizationTransport(huggingFaceToken: token)
                defer { Task { await transport.shutdown() } }
                let client = DiarizationSidecarClient(transport: transport)
                _ = try await client.preload(huggingFaceToken: token)

                var enrolledCount = 0
                var failures: [String] = []
                for (segment, path) in requests {
                    do {
                        let result = try await client.embedSpeaker(
                            path: path,
                            startMs: segment.startMs,
                            endMs: segment.endMs
                        )
                        let sample = try VoiceprintEnrollment.makeSample(
                            person: person,
                            segment: segment,
                            embedding: result.embedding,
                            confidence: result.confidence,
                            manualEnrollment: true
                        )
                        self.upsertVoiceprintSample(sample)
                        enrolledCount += 1
                    } catch {
                        failures.append("\(segment.id)：\(self.errorDescription(from: error))")
                    }
                }

                if failures.isEmpty {
                    self.statusMessage = "人工修正已保存，已将 \(enrolledCount) 段声音加入声纹库。"
                } else {
                    self.statusMessage = "人工修正已保存，已将 \(enrolledCount)/\(requests.count) 段声音加入声纹库；其余片段入库失败：\(failures.joined(separator: "；"))"
                }
            } catch {
                self.statusMessage = "人工修正已保存，但声纹样本入库失败：\(self.errorDescription(from: error))"
            }
        }
    }

    private func voiceprintAudioPath(for segment: TranscriptSegment, meeting: Meeting) -> String? {
        let preferredPaths: [String?]
        switch segment.sourceTrack {
        case .microphone:
            preferredPaths = [meeting.microphoneAudioFilePath, meeting.audioFilePath, meeting.computerAudioFilePath]
        case .computer:
            preferredPaths = [meeting.computerAudioFilePath, meeting.audioFilePath, meeting.microphoneAudioFilePath]
        case .mixed:
            preferredPaths = [meeting.audioFilePath, meeting.microphoneAudioFilePath, meeting.computerAudioFilePath]
        case nil:
            preferredPaths = [meeting.audioFilePath, meeting.microphoneAudioFilePath, meeting.computerAudioFilePath]
        }
        return preferredPaths
            .compactMap { $0 }
            .first { FileManager.default.fileExists(atPath: $0) }
    }

    private func upsertVoiceprintSample(_ sample: VoiceprintSample) {
        if let index = voiceprintSamples.firstIndex(where: { $0.id == sample.id }) {
            voiceprintSamples[index] = sample
        } else {
            voiceprintSamples.append(sample)
        }
        persistVoiceprintSample(sample)
    }

    private func replaceTranscriptSegments(meetingID: Meeting.ID, with replacement: [TranscriptSegment]) {
        let previous = segmentsByMeeting[meetingID, default: []]
        let replacementIDs = Set(replacement.map(\.id))
        for segment in previous where !replacementIDs.contains(segment.id) {
            do {
                try store?.deleteSegment(id: segment.id)
            } catch {
                statusMessage = "旧转写片段清理失败：\(error.localizedDescription)"
            }
        }
        let sorted = replacement.sorted { left, right in
            if left.startMs == right.startMs { return left.endMs < right.endMs }
            return left.startMs < right.startMs
        }
        segmentsByMeeting[meetingID] = sorted
        for segment in sorted {
            persistSegment(segment)
        }
    }

    private func replaceDiarizationSpeakerMappings(
        meetingID: Meeting.ID,
        with mappings: [DiarizationSpeakerMapping]
    ) {
        diarizationMappingsByMeeting[meetingID] = mappings
        do {
            try store?.deleteDiarizationSpeakerMappings(meetingID: meetingID)
            for mapping in mappings {
                try store?.upsertDiarizationSpeakerMapping(mapping)
            }
        } catch {
            statusMessage = "说话人映射保存失败：\(error.localizedDescription)"
        }
    }

    private func upsertDiarizationRun(_ run: DiarizationRun) {
        var runs = diarizationRunsByMeeting[run.meetingID, default: []]
        if let index = runs.firstIndex(where: { $0.id == run.id }) {
            runs[index] = run
        } else {
            runs.append(run)
        }
        diarizationRunsByMeeting[run.meetingID] = runs
        do {
            try store?.upsertDiarizationRun(run)
        } catch {
            statusMessage = "说话人分离结果保存失败：\(error.localizedDescription)"
        }
    }

    private func upsertDiarizationSpeakerMapping(_ mapping: DiarizationSpeakerMapping) {
        var mappings = diarizationMappingsByMeeting[mapping.meetingID, default: []]
        if let index = mappings.firstIndex(where: { $0.speakerKey == mapping.speakerKey }) {
            mappings[index] = mapping
        } else {
            mappings.append(mapping)
        }
        diarizationMappingsByMeeting[mapping.meetingID] = mappings
        do {
            try store?.upsertDiarizationSpeakerMapping(mapping)
        } catch {
            statusMessage = "说话人映射保存失败：\(error.localizedDescription)"
        }
    }

    private func resetDiarizationSpeakerMappings(meetingID: Meeting.ID) {
        diarizationMappingsByMeeting[meetingID] = []
        do {
            try store?.deleteDiarizationSpeakerMappings(meetingID: meetingID)
        } catch {
            statusMessage = "旧说话人映射清理失败：\(error.localizedDescription)"
        }
    }

    private func persistModelSource(_ source: ModelSource) {
        do {
            try store?.upsertModelSource(source)
        } catch {
            statusMessage = "模型配置保存失败：\(error.localizedDescription)"
        }
    }

    private func persistAppSetting(_ key: String, value: String) {
        do {
            try store?.setAppSetting(key, value: value)
        } catch {
            statusMessage = "设置保存失败：\(error.localizedDescription)"
        }
    }

    private func persistKnowledgeBaseConfiguration() {
        do {
            let data = try JSONEncoder().encode(knowledgeBaseConfiguration)
            persistAppSetting(
                AppSettingKey.difyKnowledgeBaseConfiguration,
                value: String(decoding: data, as: UTF8.self)
            )
        } catch {
            libraryStatusMessage = "知识库配置保存失败：\(error.localizedDescription)"
        }
    }

    private static func decodeKnowledgeBaseConfiguration(_ rawValue: String?) -> DifyKnowledgeBaseConfiguration {
        guard let rawValue, !rawValue.isEmpty,
              let configuration = try? JSONDecoder().decode(
                DifyKnowledgeBaseConfiguration.self,
                from: Data(rawValue.utf8)
              )
        else {
            return DifyKnowledgeBaseConfiguration(baseURL: "http://127.0.0.1:15080/v1")
        }
        return configuration
    }

    @discardableResult
    private func setPostprocessRecoveryPending(_ pending: Bool, meetingID: Meeting.ID) -> Bool {
        let previous = pendingPostprocessRecoveryMeetingIDs
        if pending {
            pendingPostprocessRecoveryMeetingIDs.insert(meetingID)
        } else {
            pendingPostprocessRecoveryMeetingIDs.remove(meetingID)
        }
        do {
            guard let store else {
                throw AppStatePersistenceError.unavailable
            }
            let value = String(
                decoding: try JSONEncoder().encode(pendingPostprocessRecoveryMeetingIDs.sorted()),
                as: UTF8.self
            )
            try store.setAppSetting(AppSettingKey.pendingPostprocessMeetingIDs, value: value)
            return true
        } catch {
            pendingPostprocessRecoveryMeetingIDs = previous
            statusMessage = "会议纪要恢复状态保存失败：\(error.localizedDescription)"
            return false
        }
    }

    private func pruneStalePostprocessRecoveryMarkers() {
        let recoverableMeetingIDs = Set(
            meetings.lazy
                .filter { $0.status == .processing && $0.endedAt != nil }
                .map(\.id)
        )
        let retainedMeetingIDs = pendingPostprocessRecoveryMeetingIDs.intersection(recoverableMeetingIDs)
        guard retainedMeetingIDs != pendingPostprocessRecoveryMeetingIDs else {
            return
        }
        let previousMeetingIDs = pendingPostprocessRecoveryMeetingIDs
        do {
            guard let store else {
                throw AppStatePersistenceError.unavailable
            }
            let value = String(
                decoding: try JSONEncoder().encode(retainedMeetingIDs.sorted()),
                as: UTF8.self
            )
            try store.setAppSetting(AppSettingKey.pendingPostprocessMeetingIDs, value: value)
            pendingPostprocessRecoveryMeetingIDs = retainedMeetingIDs
        } catch {
            pendingPostprocessRecoveryMeetingIDs = previousMeetingIDs
            statusMessage = "过期会议纪要恢复状态清理失败：\(error.localizedDescription)"
        }
    }

    private static func decodePostprocessRecoveryMeetingIDs(_ value: String?) -> Set<Meeting.ID> {
        guard let value,
              let data = value.data(using: .utf8),
              let ids = try? JSONDecoder().decode([Meeting.ID].self, from: data) else {
            return []
        }
        return Set(ids)
    }

    private func migrateExampleASRToLocalDefaultIfNeeded() {
        guard let index = modelSources.firstIndex(where: { $0.type == .asr && $0.isDefault }),
              modelSources[index].baseURL.contains("example.com") else {
            return
        }
        modelSources[index].name = "本地 OMLX 转写服务"
        modelSources[index].baseURL = "http://127.0.0.1:18001/v1"
        modelSources[index].apiKey = "1234"
        modelSources[index].selectedModel = "Qwen3-ASR-1.7B-8bit"
        modelSources[index].availableModels = ["Qwen3-ASR-1.7B-8bit"]
        persistModelSource(modelSources[index])
        statusMessage = "已把默认 ASR 切换为本地 OMLX 转写服务。"
    }

    private func seedMeetingMinutesModelIfNeeded(_ shouldSeed: Bool) {
        guard shouldSeed else { return }
        if modelSources.contains(where: { $0.type == .meetingMinutes }) {
            persistAppSetting(AppSettingKey.meetingMinutesModelSeeded, value: "true")
            return
        }
        guard let template = modelSources.first(where: {
            $0.type == .postprocess
                && !$0.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.selectedModel?.isEmpty == false
        }) else {
            return
        }

        let source = ModelSource(
            id: "meeting-minutes-default",
            type: .meetingMinutes,
            name: "会议纪要模型",
            baseURL: template.baseURL,
            apiKey: template.apiKey,
            selectedModel: template.selectedModel,
            availableModels: template.availableModels,
            isDefault: true,
            enabled: true,
            lastTestOK: template.lastTestOK,
            lastTestMessage: template.lastTestMessage,
            lastTestAt: template.lastTestAt
        )
        do {
            guard let store else { throw AppStatePersistenceError.unavailable }
            try store.upsertModelSource(source)
            try store.setAppSetting(AppSettingKey.meetingMinutesModelSeeded, value: "true")
            modelSources.append(source)
            statusMessage = "已根据现有文本模型创建独立会议纪要模型配置。"
        } catch {
            statusMessage = "会议纪要模型初始化失败：\(error.localizedDescription)"
        }
    }

    private func applyExclusiveASRSelection(source: ModelSource) {
        for index in modelSources.indices where modelSources[index].type == .asr {
            if modelSources[index].id == source.id {
                modelSources[index] = source
                modelSources[index].enabled = true
                modelSources[index].isDefault = true
            } else {
                modelSources[index].enabled = false
                modelSources[index].isDefault = false
            }
            persistModelSource(modelSources[index])
        }
    }

    private func enforceSingleEnabledASRSourceIfNeeded() {
        let asrSources = modelSources.filter { $0.type == .asr }
        guard !asrSources.isEmpty else {
            return
        }
        let selectedID = asrSources.first(where: { $0.isDefault && $0.enabled })?.id
            ?? asrSources.first(where: \.isDefault)?.id
            ?? asrSources.first(where: \.enabled)?.id
        guard let selectedID else {
            return
        }

        var changed = false
        for index in modelSources.indices where modelSources[index].type == .asr {
            let shouldSelect = modelSources[index].id == selectedID
            if modelSources[index].enabled != shouldSelect || modelSources[index].isDefault != shouldSelect {
                modelSources[index].enabled = shouldSelect
                modelSources[index].isDefault = shouldSelect
                persistModelSource(modelSources[index])
                changed = true
            }
        }
        if changed {
            statusMessage = "已修正转写模型配置：仅启用当前默认服务。"
        }
    }

    private func restoreVoiceprintModelSourcesIfNeeded() {
        let restored = VoiceprintModelMigration.restoreBundledSidecar(modelSources)
        guard restored != modelSources else { return }
        modelSources = restored
        for source in restored where source.type == .voiceprint {
            persistModelSource(source)
        }
        statusMessage = "已恢复会小纪内置说话人分离与声纹模型配置。"
    }

    private func disableExamplePostprocessSourceIfNeeded() {
        let exampleIDs = modelSources
            .filter { source in
                source.type == .postprocess
                    && (source.baseURL.contains("llm.example.com") || source.selectedModel == "meeting-polish-v1")
            }
            .map(\.id)
        guard !exampleIDs.isEmpty else {
            return
        }
        modelSources.removeAll { exampleIDs.contains($0.id) }
        for id in exampleIDs {
            do {
                try store?.deleteModelSource(id: id)
            } catch {
                statusMessage = "示例后处理服务清理失败：\(error.localizedDescription)"
                return
            }
        }
        statusMessage = "已移除示例后处理服务，请新增并配置真实 OpenAI 兼容服务后再启用。"
    }

    private func raiseUnsafeVoiceprintThresholdsIfNeeded() {
        var changed = false
        for index in people.indices where people[index].threshold < VoiceprintMatchingPolicy.minimumPersonThreshold {
            people[index].threshold = VoiceprintMatchingPolicy.minimumPersonThreshold
            persistPerson(people[index])
            changed = true
        }
        if changed {
        }
    }

    private static func defaultSnapshot() -> AppPersistenceSnapshot {
        AppPersistenceSnapshot(
            meetings: [],
            segmentsByMeeting: [:],
            people: [],
            terminologyEntries: [],
            voiceprintSamples: [],
            modelSources: [],
            appSettings: [
                AppSettingKey.postprocessPrompt: PostprocessPrompt.defaultMouthFillerCleanup,
                AppSettingKey.meetingMinutesPrompt: PostprocessPrompt.meetingMinutes,
                AppSettingKey.meetingMinutesPromptVersion: PostprocessPrompt.meetingMinutesPromptVersion,
                AppSettingKey.meetingAnalysisPrompt: PostprocessPrompt.meetingAnalysis,
                AppSettingKey.diarizationSpeakerPreset: DiarizationSpeakerPreset.automatic.rawValue,
                AppSettingKey.pendingPostprocessMeetingIDs: "[]",
                AppSettingKey.meetingMinutesModelSeeded: "false",
                AppSettingKey.difyKnowledgeBaseConfiguration: "",
                AppSettingKey.currentUserPersonID: "",
                AppSettingKey.workbenchLaneMode: WorkbenchLaneMode.people.rawValue,
                AppSettingKey.meetingAgentWorkspacePath: ""
            ]
        )
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

}

private enum RecordingWriterError: LocalizedError {
    case missingMeeting

    var errorDescription: String? {
        "找不到当前录音会议。"
    }
}

private extension AudioCaptureError {
    var displayMessage: String {
        switch self {
        case .permissionDenied(let message),
             .unsupported(let message),
             .startFailed(let message):
            return message
        case .stopped:
            return "采集已停止"
        }
    }
}

extension CaptureSource {
    static let recordingPickerSources: [CaptureSource] = [.microphone, .screenAudio, .mixed]

    var displayName: String {
        switch self {
        case .microphone:
            return "麦克风"
        case .screenAudio:
            return "电脑音频"
        case .appAudio, .systemAudio:
            return "电脑音频（兼容旧记录）"
        case .mixed:
            return "麦克风 + 电脑音频"
        case .imported:
            return "外部导入"
        }
    }
}

extension MeetingStatus {
    var displayName: String {
        switch self {
        case .draft:
            return "未开始"
        case .permissionChecking:
            return "权限检查中"
        case .recording:
            return "录音中"
        case .paused:
            return "已暂停"
        case .processing:
            return "处理中"
        case .done:
            return "已完成"
        case .failed:
            return "失败"
        }
    }
}

extension ModelSourceType {
    var displayName: String {
        switch self {
        case .asr:
            return "转写"
        case .voiceprint:
            return "声纹"
        case .postprocess:
            return "后处理"
        case .meetingMinutes:
            return "会议纪要"
        case .agent:
            return "会议纪要"
        }
    }
}

enum MeetingMinutesExportFormat {
    case markdown
    case html

    var displayName: String {
        switch self {
        case .markdown: "MD"
        case .html: "HTML"
        }
    }

    var pathExtension: String {
        switch self {
        case .markdown: "md"
        case .html: "html"
        }
    }

    var contentType: UTType {
        switch self {
        case .markdown: UTType(filenameExtension: "md") ?? .plainText
        case .html: .html
        }
    }

    func content(from artifact: MeetingMinutesArtifact) -> String {
        switch self {
        case .markdown: artifact.markdown
        case .html: artifact.html
        }
    }


}

private struct LiveSpeakerResolution {
    var label: String
    var autoLabel: String
    var personID: String?
    var personName: String?
    var confidence: Double
    var embedding: [Double]?
}
