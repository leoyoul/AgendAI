import AItingjiCore
import AppKit
import AVFoundation
import Observation
import SwiftUI

struct MeetingAudioPlaybackView: View {
    @Environment(AppState.self) private var appState
    let meeting: Meeting
    @Environment(MeetingAudioPlaybackController.self) private var player
    @State private var showingStopConfirmation = false
    @State private var showsSeparateTracks = false
    @State private var files: [MeetingAudioFile] = []
    @State private var isLoadingFiles = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("录音回放", systemImage: "waveform.circle")
                    .font(.headline)
                Spacer()
                if let error = player.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if appState.isRecordingRetranscriptionSelectedMeeting {
                    Button(role: .destructive) {
                        showingStopConfirmation = true
                    } label: {
                        Label("停止重新转写", systemImage: "stop.circle")
                    }
                } else {
                    Button {
                        appState.retranscribeSelectedMeetingFromRecording()
                    } label: {
                        Label("重新转写", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(
                        FinalTrackTranscriptionPlan.inputs(for: meeting).isEmpty
                            || appState.isPostprocessingSelectedMeeting
                            || appState.isMeetingAudioImporting(meeting.id)
                            || appState.hasActiveRecording
                            || !appState.isPersistenceAvailable
                            || appState.isCaptureTransitioning
                    )
                }
            }

            if isLoadingFiles {
                ProgressView("读取录音信息…").controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else if files.isEmpty {
                ContentUnavailableView("暂无录音文件", systemImage: "waveform.slash")
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                VStack(spacing: 10) {
                    if let mainFile = files.first {
                        MeetingAudioFileRow(file: mainFile, meetingTitle: meeting.title, player: player)
                    }
                    if files.count > 1 {
                        DisclosureGroup("分轨录音（\(files.count - 1)）", isExpanded: $showsSeparateTracks) {
                            ForEach(Array(files.dropFirst())) { file in
                                Divider()
                                MeetingAudioFileRow(file: file, meetingTitle: meeting.title, player: player)
                            }
                        }
                        .font(.callout)
                    }
                }
            }
        }
        .panelStyle()
        .task(id: meeting) {
            let currentMeeting = meeting
            let loaded = await Task.detached(priority: .userInitiated) {
                Self.audioFiles(for: currentMeeting)
            }.value
            guard !Task.isCancelled else { return }
            files = loaded
            isLoadingFiles = false
        }
        .onChange(of: meeting.id) { _, _ in
            player.stop()
        }
        .confirmationDialog(
            "停止录音重新转写？",
            isPresented: $showingStopConfirmation,
            titleVisibility: .visible
        ) {
            Button("停止重新转写", role: .destructive) {
                appState.stopSelectedRecordingRetranscription()
            }
            Button("继续转写", role: .cancel) {}
        } message: {
            Text("停止后会保留原有转写记录，不会覆盖已有内容。")
        }
    }

    nonisolated private static func audioFiles(for meeting: Meeting) -> [MeetingAudioFile] {
        let files = [
            makeFile(id: "mixed", title: "完整录音", systemImage: "waveform", path: meeting.audioFilePath),
            makeFile(id: "microphone", title: "麦克风轨", systemImage: "mic", path: meeting.microphoneAudioFilePath),
            makeFile(id: "computer", title: "电脑音频轨", systemImage: "speaker.wave.2", path: meeting.computerAudioFilePath)
        ].compactMap { $0 }
        guard meeting.captureSource != .imported else {
            return files.filter { $0.title == "完整录音" }
        }
        return files
    }

    nonisolated private static func makeFile(id: String, title: String, systemImage: String, path: String?) -> MeetingAudioFile? {
        guard let path, !path.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: path)
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let size = attributes?[.size] as? NSNumber
        let durationMs = try? WAVAudioSegmentReader.durationMs(from: url)
        return MeetingAudioFile(
            id: "\(id)-\(path)",
            title: title,
            systemImage: systemImage,
            url: url,
            exists: FileManager.default.fileExists(atPath: path),
            byteCount: size?.int64Value,
            duration: durationMs.map { TimeInterval($0) / 1_000 }
        )
    }
}

private struct MeetingAudioFileRow: View {
    @Environment(AppState.self) private var appState
    let file: MeetingAudioFile
    let meetingTitle: String
    let player: MeetingAudioPlaybackController

    var body: some View {
        let isCurrent = player.currentFileID == file.id
        let duration = isCurrent ? player.duration : (file.duration ?? 0)
        let currentTime = isCurrent ? player.currentTime : 0

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Label(file.title, systemImage: file.systemImage)
                    .font(.headline)
                    .help(file.url.path)

                Spacer()
                Button {
                    player.toggle(file)
                } label: {
                    Label(player.actionTitle(for: file), systemImage: player.actionIcon(for: file))
                }
                .disabled(!file.exists)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(player.actionTitle(for: file))

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([file.url])
                } label: {
                    Label("显示", systemImage: "folder")
                }
                .disabled(!file.exists)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("在访达中显示")

                Button {
                    appState.exportMeetingAudioFile(
                        url: file.url,
                        title: file.title,
                        meetingTitle: meetingTitle
                    )
                } label: {
                    Label("导出", systemImage: "square.and.arrow.down")
                }
                .disabled(!file.exists)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("导出录音")
            }

            Text(file.exists ? file.summary : "文件不存在")
                .font(.caption)
                .foregroundStyle(file.exists ? Color.secondary : Color.red)

            HStack(spacing: 10) {
                Text(formatTime(currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .trailing)
                Slider(
                    value: Binding(
                        get: { isCurrent ? player.currentTime : 0 },
                        set: { player.seek(to: $0) }
                    ),
                    in: 0...max(duration, 0.01)
                )
                .disabled(!file.exists || !isCurrent)
                Text(formatTime(duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .leading)
            }


        }
        .padding(.vertical, 8)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return "00:00"
        }
        let totalSeconds = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

struct MeetingAudioFile: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let systemImage: String
    let url: URL
    let exists: Bool
    let byteCount: Int64?
    let duration: TimeInterval?

    var summary: String {
        [durationText, sizeText]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private var durationText: String? {
        guard let duration else {
            return nil
        }
        let totalSeconds = Int(duration.rounded(.down))
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    private var sizeText: String? {
        guard let byteCount else {
            return nil
        }
        return ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

@MainActor
@Observable
final class MeetingAudioPlaybackController {
    private(set) var currentFileID: String?
    private(set) var isPlaying = false
    var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    var errorMessage: String?

    private var audioPlayer: AVAudioPlayer?
    private var timer: Timer?

    func play(meeting: Meeting, at time: TimeInterval) {
        guard let path = meeting.audioFilePath else {
            errorMessage = "当前会议没有保存的录音。"
            return
        }
        let file = MeetingAudioFile(id: "mixed-\(path)", title: "完整录音", systemImage: "waveform", url: URL(fileURLWithPath: path), exists: FileManager.default.fileExists(atPath: path), byteCount: nil, duration: nil)
        if currentFileID != file.id || audioPlayer == nil { load(file) }
        guard let audioPlayer else { return }
        seek(to: time)
        guard audioPlayer.play() else {
            errorMessage = "录音无法播放，请检查文件是否完整。"
            return
        }
        isPlaying = true
        startTimer()
    }

    func toggle(_ file: MeetingAudioFile) {
        if currentFileID != file.id || audioPlayer == nil {
            load(file)
        }
        guard let audioPlayer else {
            return
        }
        if audioPlayer.isPlaying {
            pause()
        } else {
            errorMessage = nil
            guard audioPlayer.play() else {
                errorMessage = "录音无法播放，请检查文件是否完整。"
                return
            }
            isPlaying = true
            startTimer()
        }
    }

    func actionTitle(for file: MeetingAudioFile) -> String {
        currentFileID == file.id && isPlaying ? "暂停" : "播放"
    }

    func actionIcon(for file: MeetingAudioFile) -> String {
        currentFileID == file.id && isPlaying ? "pause.circle" : "play.circle"
    }

    func seek(to time: TimeInterval) {
        guard let audioPlayer else {
            return
        }
        let nextTime = min(max(0, time), audioPlayer.duration)
        audioPlayer.currentTime = nextTime
        currentTime = nextTime
    }

    func stop() {
        audioPlayer?.stop()
        audioPlayer = nil
        currentFileID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        stopTimer()
    }

    private func load(_ file: MeetingAudioFile) {
        stop()
        do {
            let nextPlayer = try AVAudioPlayer(contentsOf: file.url)
            nextPlayer.prepareToPlay()
            audioPlayer = nextPlayer
            currentFileID = file.id
            currentTime = 0
            duration = nextPlayer.duration
            errorMessage = nil
        } catch {
            errorMessage = "录音打开失败：\(error.localizedDescription)"
        }
    }

    private func pause() {
        audioPlayer?.pause()
        isPlaying = false
        syncProgress()
        stopTimer()
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncProgress()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func syncProgress() {
        guard let audioPlayer else {
            return
        }
        currentTime = audioPlayer.currentTime
        duration = audioPlayer.duration
        if isPlaying && !audioPlayer.isPlaying {
            isPlaying = false
            currentTime = min(audioPlayer.duration, audioPlayer.currentTime)
            stopTimer()
        }
    }
}
