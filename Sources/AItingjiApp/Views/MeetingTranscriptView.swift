import AItingjiCore
import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct MeetingTranscriptView: View {
    @Environment(AppState.self) private var appState
    let meeting: Meeting
    let onOpenOrganization: () -> Void
    let onOpenMeeting: (Meeting.ID) -> Void

    var body: some View {
        let originals = appState.selectedOriginalSegments
        let groups = TranscriptDisplayGrouper.group(originals)
        LazyVStack(alignment: .leading, spacing: 0) {
            if !FinalTrackTranscriptionPlan.inputs(for: meeting).isEmpty {
                TranscriptMiniPlayer(meeting: meeting)
                    .padding(.bottom, 12)
            }
            ViewThatFits(in: .horizontal) {
                HStack { transcriptionAction; Spacer(); transcriptActions }
                VStack(alignment: .leading, spacing: 8) {
                    transcriptionAction
                    HStack { transcriptActions }
                }
            }
            .padding(.bottom, 12)
            if case .failed(let reason) = appState.meetingAIQueue.status(for: meeting.id, stage: .transcription) {
                Label("转写失败：\(reason)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.bottom, 12)
            }

            if groups.isEmpty {
                ContentUnavailableView(
                    "还没有转写记录", systemImage: "text.quote",
                    description: Text("保存录音后点击「开始转写」，也可以导入已有的文字底稿。")
                )
                .frame(maxWidth: .infinity, minHeight: 170)
            } else {
                ForEach(groups) { group in
                    TranscriptDisplayGroupRow(group: group, canEdit: true)
                }
            }
        }
        .panelStyle()
    }

    @ViewBuilder
    private var transcriptionAction: some View {
        if appState.isTranscribingSelectedMeeting {
            Text(appState.transcriptionActivityLabel(for: meeting.id) ?? "正在准备转写…")
                .foregroundStyle(.secondary)
        } else {
            let isFirst = appState.selectedSegments.isEmpty
            let action = Button(isFirst ? "开始转写" : "重新转写") {
                appState.retranscribeSelectedMeetingFromRecording()
            }
            .disabled(FinalTrackTranscriptionPlan.inputs(for: meeting).isEmpty || appState.isSelectedMeetingContentLocked
                      || appState.activeRecordingMeetingID == meeting.id)
            if isFirst { action.appPrimaryAction() } else { action.buttonStyle(.bordered) }
        }
    }

    private var transcriptActions: some View {
        Group {
            Button("导入转写") { appState.chooseTranscriptFileForImport(onImported: onOpenMeeting) }
                .disabled(appState.isSelectedMeetingContentLocked || !appState.isPersistenceAvailable)
            if !appState.selectedSegments.isEmpty {
                Button("复制原稿") { MeetingTranscriptExport.copy(originalMarkdown) }
                Button("导出原始 .md") { MeetingTranscriptExport.save(originalMarkdown, name: "\(meeting.title)-原始转写") }
                Button("前往整理内容 →", action: onOpenOrganization)
            }
        }
        .controlSize(.small)
    }

    private var originalMarkdown: String {
        MarkdownExporter().export(meeting: meeting, segments: appState.selectedOriginalSegments, version: .original)
    }
}

private struct TranscriptMiniPlayer: View {
    @Environment(MeetingAudioPlaybackController.self) private var player
    let meeting: Meeting
    @State private var file: MeetingAudioFile?

    var body: some View {
        HStack {
            if let file, file.exists {
                HStack(spacing: 10) {
                    Button {
                        player.toggle(file)
                    } label: {
                        Image(systemName: player.actionIcon(for: file))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(player.actionTitle(for: file))
                    Slider(value: Binding(
                        get: { player.currentFileID == file.id ? player.currentTime : 0 },
                        set: { player.seek(to: $0) }
                    ), in: 0...max(1, file.duration ?? 0))
                    .disabled(player.currentFileID != file.id)
                    .accessibilityLabel("录音进度")
                    Text(durationText(file.duration ?? 0))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .task(id: meeting) {
            let current = meeting
            file = await Task.detached { MeetingAudioPlaybackView.audioFiles(for: current).first }.value
        }
    }

    private func durationText(_ duration: TimeInterval) -> String {
        let seconds = Int(duration)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

@MainActor
enum MeetingTranscriptExport {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func save(_ text: String, name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = name.replacingOccurrences(of: "/", with: "-") + ".md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private struct TranscriptPlaybackIndicator: View {
    @Environment(MeetingAudioPlaybackController.self) private var player
    let startMs: Int
    let endMs: Int

    var body: some View {
        if player.currentFileID != nil,
           player.currentTime * 1000 >= Double(startMs),
           player.currentTime * 1000 < Double(endMs) {
            Label("播放到此处", systemImage: "speaker.wave.2")
                .font(.caption).foregroundStyle(.tint)
        }
    }
}

private struct TranscriptDisplayGroupRow: View {
    @Environment(AppState.self) private var appState
    @Environment(MeetingAudioPlaybackController.self) private var player
    @State private var isExpanded = false
    let group: TranscriptDisplayGroup
    let canEdit: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Button {
                    if let meeting = appState.selectedMeeting { player.play(meeting: meeting, at: TimeInterval(group.startMs) / 1000) }
                } label: {
                    HStack(spacing: 4) {
                        if appState.selectedMeeting?.audioFilePath != nil {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8))
                        }
                        Text(timeRange)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.secondary.opacity(0.08), in: Capsule())
                }
                    .buttonStyle(.plain)
                    .help("从此处播放录音")
                    .disabled(appState.selectedMeeting?.audioFilePath == nil)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                if let speakerName {
                    Text(speakerName)
                        .font(.headline)
                }

                TranscriptPlaybackIndicator(startMs: group.startMs, endMs: group.endMs)
                Spacer()

                if canEdit && !appState.isSelectedMeetingContentLocked {
                    Button(isExpanded ? "收起编辑" : "编辑 \(group.segments.count) 句") {
                        isExpanded.toggle()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            if !isExpanded || !canEdit {
                Text(group.text.isEmpty ? "（空白片段）" : group.text)
                    .font(.system(size: 15))
                    .lineSpacing(6)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if isExpanded && canEdit {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(group.segments) { segment in
                        TranscriptSegmentRow(segment: appState.selectedSegments.first(where: { $0.id == segment.id }) ?? segment)
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: 860, alignment: .leading)
        .padding(.vertical, 16)
        .overlay(alignment: .bottom) { Divider() }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var timeRange: String {
        "\(formatTime(group.startMs))-\(formatTime(group.endMs))"
    }

    private var speakerName: String? {
        let value = group.personName ?? group.speakerLabel
        return value == "未分配发言人" ? nil : value
    }

    private func formatTime(_ milliseconds: Int) -> String {
        let seconds = max(milliseconds, 0) / 1000
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

private struct TranscriptSegmentRow: View {
    @Environment(MeetingAudioPlaybackController.self) private var player
    @Environment(AppState.self) private var appState
    let segment: TranscriptSegment

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Button {
                    if let meeting = appState.selectedMeeting { player.play(meeting: meeting, at: TimeInterval(segment.startMs) / 1000) }
                } label: { Text(timeRange) }
                    .buttonStyle(.borderless)
                    .help("从此处播放录音")
                    .disabled(appState.selectedMeeting?.audioFilePath == nil)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 92, alignment: .leading)
                if let speakerName {
                    Text(speakerName)
                        .font(.headline)
                }
                Spacer()
            }

            TextField(
                "最终文本",
                text: Binding(
                    get: {
                        segment.finalText.isEmpty ? segment.rawText : segment.finalText
                    },
                    set: { newValue in
                        appState.updateSegmentText(segmentID: segment.id, text: newValue)
                    }
                ),
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .disabled(appState.isSelectedMeetingContentLocked)

            Text(appState.isSelectedMeetingContentLocked ? "当前会议暂不可编辑" : "逐句编辑")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var timeRange: String {
        "\(formatTime(segment.startMs))-\(formatTime(segment.endMs))"
    }

    private var speakerName: String? {
        let value = segment.personName ?? segment.speakerLabel
        return value == "未分配发言人" ? nil : value
    }

    private func formatTime(_ milliseconds: Int) -> String {
        let seconds = max(milliseconds, 0) / 1000
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
