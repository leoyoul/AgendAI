import AItingjiCore
import SwiftUI

struct MeetingTranscriptView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let groups = TranscriptDisplayGrouper.group(appState.selectedSegments)
        LazyVStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("转写记录", systemImage: "text.bubble").font(.headline)
                Spacer()
                Text("\(appState.selectedSegments.count) 句")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.bottom, 8)

            if groups.isEmpty {
                if let selectedMeetingID = appState.selectedMeetingID,
                   appState.isMeetingRecording(selectedMeetingID) {
                    ContentUnavailableView(
                        "录音进行中",
                        systemImage: "waveform",
                        description: Text("停止录音后将自动一次性转写完整录音。")
                    )
                    .frame(maxWidth: .infinity, minHeight: 180)
                } else if appState.selectedMeetingPostprocessingPhase == .transcribing
                            || appState.isRecordingRetranscriptionSelectedMeeting {
                    ContentUnavailableView(
                        "正在一次性转写完整录音",
                        systemImage: "waveform.badge.magnifyingglass",
                        description: Text("转写完成后内容会显示在这里。")
                    )
                    .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    ContentUnavailableView("还没有转写片段", systemImage: "text.quote")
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

