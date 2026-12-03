import AItingjiCore
import AppKit
import SwiftUI

struct MeetingTranscriptView: View {
    @Environment(AppState.self) private var appState
    @State private var copiedFeedback = false
    var onGenerateMinutes: (() -> Void)? = nil
    var onOpenMinutes: (() -> Void)? = nil

    var body: some View {
        let groups = TranscriptDisplayGrouper.group(appState.selectedSegments)
        let hasAudioForRetranscription = appState.selectedMeeting.map {
            !FinalTrackTranscriptionPlan.inputs(for: $0).isEmpty
        } ?? false

        LazyVStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Label("转写记录", systemImage: "text.bubble").font(.headline)
                if !appState.selectedSegments.isEmpty {
                    Text("\(appState.selectedSegments.count) 段")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.secondary.opacity(0.1), in: Capsule())
                }
                Spacer()

                if !appState.selectedSegments.isEmpty {
                    Button {
                        copyTranscriptText(groups: groups)
                    } label: {
                        Label(copiedFeedback ? "已复制" : "复制全文", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if appState.isGeneratingSelectedMeetingMinutes {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("纪要生成中…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if appState.selectedMeetingMinutesArtifact != nil, let onOpenMinutes {
                        Button {
                            onOpenMinutes()
                        } label: {
                            Label("查看会议纪要", systemImage: "doc.text")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if let onGenerateMinutes {
                        Button {
                            onGenerateMinutes()
                        } label: {
                            Label("生成会议纪要", systemImage: "sparkles")
                        }
                        .appPrimaryAction()
                        .controlSize(.small)
                        .disabled(!appState.canGenerateSelectedMeetingMinutes)
                        .help(appState.hasEnabledMeetingMinutesModel ? "根据当前转写记录生成会议纪要" : "请先在模型配置中启用纪要模型")
                    }
                }
            }
            .padding(.bottom, 10)

            if groups.isEmpty {
                if let selectedMeetingID = appState.selectedMeetingID,
                   appState.isMeetingRecording(selectedMeetingID) {
                    ContentUnavailableView(
                        "录音进行中",
                        systemImage: "waveform",
                        description: Text("停止录音后将自动一次性转写完整录音；会议纪要需核对后手动生成。")
                    )
                    .frame(maxWidth: .infinity, minHeight: 180)
                } else if appState.isTranscribingSelectedMeeting {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("正在一次性转写完整录音")
                            .font(.headline)
                        Text("转写完成后结果会显示在这里，不会自动覆盖或生成会议纪要。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 180)
                } else if hasAudioForRetranscription {
                    ContentUnavailableView {
                        Label("尚未生成转写记录", systemImage: "waveform.badge.magnifyingglass")
                    } description: {
                        Text("录音文件已保存，可随时手动点击下方按钮执行一次性转写。")
                    } actions: {
                        Button {
                            appState.retranscribeSelectedMeetingFromRecording()
                        } label: {
                            Label("立即转写录音", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .appPrimaryAction()
                        .disabled(
                            appState.isPostprocessingSelectedMeeting
                                || appState.hasActiveRecording
                                || !appState.isPersistenceAvailable
                                || appState.isCaptureTransitioning
                        )
                    }
                    .frame(maxWidth: .infinity, minHeight: 190)
                } else {
                    ContentUnavailableView(
                        "还没有转写记录",
                        systemImage: "text.quote",
                        description: Text("开始录音或导入音频后，转写结果会展示在这里。")
                    )
                    .frame(maxWidth: .infinity, minHeight: 180)
                }
            } else {
                ForEach(groups) { group in
                    TranscriptDisplayGroupRow(group: group)
                }
            }
        }
        .panelStyle()
    }

    private func copyTranscriptText(groups: [TranscriptDisplayGroup]) {
        let text = groups
            .map { group -> String in
                let speaker = group.personName ?? group.speakerLabel
                if speaker.isEmpty || speaker == "未分配发言人" {
                    return group.text
                }
                return "\(speaker)：\(group.text)"
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_500))
            copiedFeedback = false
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

                if !appState.isSelectedMeetingContentLocked {
                    Button(isExpanded ? "收起编辑" : "编辑 \(group.segments.count) 句") {
                        isExpanded.toggle()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            if !isExpanded {
                Text(group.text.isEmpty ? "（空白片段）" : group.text)
                    .font(.system(size: 15))
                    .lineSpacing(6)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if isExpanded {
                LazyVStack(spacing: 8) {
                    ForEach(group.segments) { segment in
                        TranscriptSegmentRow(segment: segment)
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

