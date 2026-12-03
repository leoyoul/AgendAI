import AItingjiCore
import AVFoundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct AudioImportProbeResult: Sendable, Equatable {
    let durationMs: Int
    let contentModificationDate: Date?
}

struct AudioImportDraftPart: Identifiable, Equatable, Sendable {
    var id: String { url.standardizedFileURL.path }
    let url: URL
    let displayName: String
    var durationMs: Int?
    var contentModificationDate: Date?
    var isProbing: Bool
    var errorMessage: String?
}

@Observable @MainActor
final class AudioImportDraftModel {
    typealias Probe = @Sendable (URL) async throws -> AudioImportProbeResult

    private(set) var parts: [AudioImportDraftPart] = []
    private(set) var totalDurationMs = 0
    private(set) var meetingStartDate = Date()
    private(set) var isDateCustomized = false
    private(set) var inputErrorMessage: String?

    @ObservationIgnored private var scopedURLs: [String: URL] = [:]
    @ObservationIgnored private var probeTasks: [String: Task<Void, Never>] = [:]
    private let probe: Probe

    init(probe: @escaping Probe = AudioImportDraftModel.probeAudio) {
        self.probe = probe
    }

    var canConfirm: Bool {
        !parts.isEmpty && parts.allSatisfy { !$0.isProbing && $0.errorMessage == nil && $0.durationMs != nil }
    }

    func add(urls: [URL]) {
        inputErrorMessage = nil
        for url in urls {
            let standardizedURL = url.standardizedFileURL
            let key = standardizedURL.path
            guard !parts.contains(where: { $0.id == key }) else { continue }
            let startedScopedAccess = url.startAccessingSecurityScopedResource()
            if startedScopedAccess { scopedURLs[key] = url }
            var part = AudioImportDraftPart(
                url: url,
                displayName: url.lastPathComponent,
                durationMs: nil,
                contentModificationDate: nil,
                isProbing: true,
                errorMessage: nil
            )
            if !startedScopedAccess && !FileManager.default.isReadableFile(atPath: standardizedURL.path) {
                part.isProbing = false
                part.errorMessage = "无法访问该文件，请重新选择。"
            }
            parts.append(part)
            guard part.isProbing else { continue }
            let probe = self.probe
            probeTasks[key] = Task { [weak self] in
                do {
                    let result = try await probe(url)
                    guard !Task.isCancelled, let self,
                          let index = self.parts.firstIndex(where: { $0.id == key }) else { return }
                    self.parts[index].durationMs = result.durationMs
                    self.parts[index].contentModificationDate = result.contentModificationDate
                    self.parts[index].isProbing = false
                    self.parts[index].errorMessage = nil
                    self.refreshSummaryAndDefaultDate()
                    self.probeTasks[key] = nil
                } catch {
                    guard !Task.isCancelled, let self,
                          let index = self.parts.firstIndex(where: { $0.id == key }) else { return }
                    self.parts[index].isProbing = false
                    self.parts[index].errorMessage = error.localizedDescription
                    self.probeTasks[key] = nil
                    self.refreshSummaryAndDefaultDate()
                }
            }
        }
        refreshSummaryAndDefaultDate()
    }

    func remove(at index: Int) {
        guard parts.indices.contains(index) else { return }
        let part = parts.remove(at: index)
        probeTasks.removeValue(forKey: part.id)?.cancel()
        releaseAccess(for: part.id)
        refreshSummaryAndDefaultDate()
    }

    func move(from source: Int, to destination: Int) {
        guard parts.indices.contains(source), destination >= 0, destination < parts.count, source != destination else { return }
        let part = parts.remove(at: source)
        parts.insert(part, at: destination)
        refreshSummaryAndDefaultDate()
    }

    func setMeetingStartDate(_ date: Date) {
        meetingStartDate = date
        isDateCustomized = true
    }

    func waitForProbes() async {
        let tasks = Array(probeTasks.values)
        for task in tasks { await task.value }
    }

    func releaseAllAccess() {
        probeTasks.values.forEach { $0.cancel() }
        probeTasks.removeAll()
        let urls = Array(scopedURLs.values)
        scopedURLs.removeAll()
        urls.forEach { $0.stopAccessingSecurityScopedResource() }
    }

    deinit {
        probeTasks.values.forEach { $0.cancel() }
        scopedURLs.values.forEach { $0.stopAccessingSecurityScopedResource() }
    }

    private func releaseAccess(for key: String) {
        scopedURLs.removeValue(forKey: key)?.stopAccessingSecurityScopedResource()
    }

    private func refreshSummaryAndDefaultDate() {
        totalDurationMs = parts.compactMap(\.durationMs).reduce(0, +)
        guard !isDateCustomized else { return }
        let earliestStart = parts.compactMap { part -> Date? in
            guard let modified = part.contentModificationDate, let durationMs = part.durationMs else { return nil }
            return modified.addingTimeInterval(-Double(durationMs) / 1_000)
        }.min()
        if let earliestStart { meetingStartDate = earliestStart }
    }

    private static func probeAudio(_ url: URL) async throws -> AudioImportProbeResult {
        try await Task.detached(priority: .utility) {
            let file = try AVAudioFile(forReading: url)
            let sampleRate = file.fileFormat.sampleRate
            guard sampleRate.isFinite, sampleRate > 0, file.length > 0 else {
                throw AudioImportDraftError.emptyOrInvalidAudio
            }
            let durationMs = Int((Double(file.length) / sampleRate * 1_000).rounded())
            guard durationMs > 0 else { throw AudioImportDraftError.emptyOrInvalidAudio }
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return AudioImportProbeResult(durationMs: durationMs, contentModificationDate: modified)
        }.value
    }
}

private enum AudioImportDraftError: LocalizedError {
    case emptyOrInvalidAudio

    var errorDescription: String? { "文件没有可读取的音频内容。" }
}

struct AudioImportSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var draft = AudioImportDraftModel()
    @State private var showsFileImporter = false
    @State private var showsCancelConfirmation = false
    @State private var submissionError: String?

    let meetingID: Meeting.ID
    let onOpenModelSettings: () -> Void
    let onStarted: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("导入录音")
                        .font(.title2.bold())
                    Text("按列表顺序无缝拼接为一段完整录音。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("添加音频", systemImage: "plus") { showsFileImporter = true }
                    .buttonStyle(.bordered)
            }

            if let reason = appState.audioImportAvailabilityMessage(meetingID: meetingID) {
                HStack(alignment: .top, spacing: 10) {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if reason.contains("模型") {
                        Button("打开模型设置", systemImage: "gearshape") {
                            onOpenModelSettings()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(12)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            if draft.parts.isEmpty {
                ContentUnavailableView("请选择一个或多个音频文件", systemImage: "waveform.badge.plus")
                    .frame(maxWidth: .infinity, minHeight: 150)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(Array(draft.parts.enumerated()), id: \.element.id) { index, part in
                            AudioImportDraftPartRow(
                                index: index,
                                part: part,
                                canMoveUp: index > 0,
                                canMoveDown: index < draft.parts.count - 1,
                                onMoveUp: { draft.move(from: index, to: index - 1) },
                                onMoveDown: { draft.move(from: index, to: index + 1) },
                                onRemove: { draft.remove(at: index) }
                            )
                        }
                    }
                }
                .frame(maxHeight: 300)
            }

            HStack {
                Text("总时长：\(AudioImportPresentationDuration.format(draft.totalDurationMs))")
                    .font(.callout.monospacedDigit())
                Spacer()
            }

            DatePicker(
                "会议开始时间",
                selection: Binding(get: { draft.meetingStartDate }, set: draft.setMeetingStartDate),
                displayedComponents: [.date, .hourAndMinute]
            )
            .datePickerStyle(.field)

            if let message = submissionError ?? draft.inputErrorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Button("取消", role: .cancel) { showsCancelConfirmation = true }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("确认并开始导入", systemImage: "arrow.down.doc.fill") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.canConfirm || appState.audioImportAvailabilityMessage(meetingID: meetingID) != nil)
            }
        }
        .padding(22)
        .frame(width: 620)
        .frame(minHeight: 420)
        .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true, onCompletion: handleFileSelection)
        .confirmationDialog("取消本次音频导入？", isPresented: $showsCancelConfirmation, titleVisibility: .visible) {
            Button("取消导入", role: .destructive) {
                draft.releaseAllAccess()
                dismiss()
            }
            Button("继续选择", role: .cancel) {}
        } message: {
            Text("已选择的文件不会被修改。")
        }
        .onDisappear { draft.releaseAllAccess() }
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case let .success(urls): draft.add(urls: urls)
        case let .failure(error): submissionError = error.localizedDescription
        }
    }

    private func submit() {
        guard draft.canConfirm else { return }
        submissionError = nil
        let urls = draft.parts.map(\.url)
        let started: Bool
        if appState.audioImportJobsByMeeting[meetingID]?.stage == .failed {
            started = appState.retryAudioImport(meetingID: meetingID, orderedURLs: urls, meetingStartDate: draft.meetingStartDate)
        } else {
            started = appState.startAudioImport(meetingID: meetingID, orderedURLs: urls, meetingStartDate: draft.meetingStartDate)
        }
        guard started else {
            submissionError = "无法开始导入，请检查会议状态和模型配置后重试。"
            return
        }
        draft.releaseAllAccess()
        onStarted()
        dismiss()
    }
}

private struct AudioImportDraftPartRow: View {
    let index: Int
    let part: AudioImportDraftPart
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit().bold())
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(part.displayName).lineLimit(1).truncationMode(.middle)
                if part.isProbing {
                    Label("正在读取音频信息…", systemImage: "hourglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let error = part.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else {
                    Text(AudioImportPresentationDuration.format(part.durationMs ?? 0))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Button(action: onMoveUp) { Image(systemName: "arrow.up") }
                .disabled(!canMoveUp)
                .help("上移")
            Button(action: onMoveDown) { Image(systemName: "arrow.down") }
                .disabled(!canMoveDown)
                .help("下移")
            Button(role: .destructive, action: onRemove) { Image(systemName: "xmark.circle") }
                .help("移除音频")
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }
}

