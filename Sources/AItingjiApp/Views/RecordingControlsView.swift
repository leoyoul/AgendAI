import AItingjiCore
import AppKit
import SwiftUI

struct RecordingControlsView: View {
    @Environment(AppState.self) private var appState
    let meetingID: Meeting.ID
    let onImportAudio: () -> Void

    var body: some View {
        @Bindable var appState = appState
        let isCurrentRecording = appState.isMeetingRecording(meetingID)
        let isAnotherMeetingRecording = appState.hasActiveRecording && !isCurrentRecording
        let control = RecordingControlPresentation(
            state: isAnotherMeetingRecording ? .idle : appState.recordingStartupState
        )
        let isContentLocked = appState.isMeetingContentLocked(meetingID)
        let hasSavedRecording = appState.meetings.first(where: { $0.id == meetingID })
            .map { !FinalTrackTranscriptionPlan.inputs(for: $0).isEmpty } ?? false
        let statusText = control.state == .idle && hasSavedRecording ? "录音已保存" : control.statusText

        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label("录音控制", systemImage: "waveform")
                        .font(.headline)
                    Text(statusText)
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(statusColor(for: control.state).opacity(0.12), in: Capsule())
                        .foregroundStyle(.primary)
                    Spacer()
                }

            }

            if let error = appState.recordingStartupError {
                RecordingStartupErrorCard(
                    message: error,
                    canSwitchToMicrophone: appState.canSwitchFailedStartToMicrophone,
                    onCopy: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(error, forType: .string)
                    },
                    onSwitchToMicrophone: {
                        appState.switchFailedStartToMicrophone()
                    }
                )
            }

            if isAnotherMeetingRecording {
                Label("另一场会议正在录音；可继续查看和导出当前会议。", systemImage: "record.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("采集来源", selection: $appState.selectedCaptureSource) {
                        ForEach(CaptureSource.recordingPickerSources, id: \.self) { source in
                            Text(source.displayName).tag(source)
                        }
                    }
                    .onChange(of: appState.selectedCaptureSource) { _, newValue in
                        appState.updateSelectedCaptureSource(newValue)
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(isContentLocked || !appState.isPersistenceAvailable || appState.hasActiveRecording)

                    if selectedSourceIncludesMicrophone {
                        HStack(spacing: 8) {
                            Picker("麦克风", selection: $appState.selectedMicrophoneDeviceID) {
                                ForEach(appState.microphoneDevices) { device in
                                    Text(device.name).tag(device.id)
                                }
                            }
                            .onChange(of: appState.selectedMicrophoneDeviceID) { _, newValue in
                                appState.updateSelectedMicrophoneDevice(newValue)
                            }
                            .frame(maxWidth: .infinity)
                            .disabled(
                                appState.microphoneDevices.isEmpty
                                    || isContentLocked
                                    || !appState.isPersistenceAvailable
                                    || appState.hasActiveRecording
                            )

                            Button {
                                appState.refreshMicrophoneDevices()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .help("刷新麦克风设备")
                            .disabled(isContentLocked || appState.hasActiveRecording)
                        }
                    }
                }

                if selectedSourceIncludesMicrophone,
                   appState.selectedMicrophoneDevice?.isBluetooth == true {
                    Label("蓝牙麦克风可能让耳机切换到通话模式；建议选择 Mac 内置麦克风。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 8) {
                    if isCurrentRecording && control.state == .starting {
                        Button {} label: {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("启动中…")
                            }
                        }
                        .appPrimaryAction()
                        .controlSize(.large)
                        .disabled(true)

                        if control.canCancelStartup {
                            Button("取消", systemImage: "xmark.circle") {
                                appState.cancelRecordingStartup()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .help("取消本次启动，保留已有录音")
                        }
                    } else if isCurrentRecording && control.state == .recording {
                        Button {
                            appState.pauseRecordingPreview()
                        } label: {
                            Label("暂停", systemImage: "pause.circle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(
                            !control.canPause
                                || isContentLocked
                                || !appState.isPersistenceAvailable
                                || appState.isCaptureTransitioning
                        )

                        Button {
                            appState.stopRecordingPreview()
                        } label: {
                            Label("停止录音", systemImage: "stop.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                        .disabled(
                            !control.canStop
                                || isContentLocked
                                || !appState.isPersistenceAvailable
                                || appState.isCaptureTransitioning
                        )
                    } else if isCurrentRecording && control.state == .paused {
                        Button {
                            appState.startRecordingPreview()
                        } label: {
                            Label("继续录音", systemImage: control.primaryActionSystemImage)
                        }
                        .appPrimaryAction()
                        .controlSize(.large)
                        .disabled(
                            !control.canStartOrResume
                                || isContentLocked
                                || !appState.isPersistenceAvailable
                                || appState.isCaptureTransitioning
                        )

                        Button {
                            appState.stopRecordingPreview()
                        } label: {
                            Label("停止录音", systemImage: "stop.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                        .disabled(
                            !control.canStop
                                || isContentLocked
                                || !appState.isPersistenceAvailable
                                || appState.isCaptureTransitioning
                        )
                    } else {
                        Button {
                            appState.startRecordingPreview()
                        } label: {
                            Label("开始录音", systemImage: control.primaryActionSystemImage)
                        }
                        .appPrimaryAction()
                        .controlSize(.large)
                        .disabled(
                            !control.canStartOrResume
                                || isAnotherMeetingRecording
                                || isContentLocked
                                || !appState.isPersistenceAvailable
                                || appState.isCaptureTransitioning
                        )

                        if let meeting = appState.meetings.first(where: { $0.id == meetingID }),
                           meeting.status == .draft,
                           !meeting.isArchived,
                           meeting.audioFilePath == nil,
                           appState.segmentsByMeeting[meetingID, default: []].isEmpty,
                           !appState.hasActiveAudioImport {
                            Button(action: onImportAudio) {
                                Label("导入录音", systemImage: "waveform.badge.plus")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .disabled(!appState.isPersistenceAvailable || appState.hasActiveRecording)
                        }
                    }

                    Spacer()

                    if !isCurrentRecording {
                        Menu {
                            Button {
                                appState.transcribeMockAudioWithDefaultASR()
                            } label: {
                                Label("模拟转写一次", systemImage: "text.badge.plus")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel("调试")
                        .help("调试录音后的转写流程")
                        .disabled(
                            isContentLocked
                                || appState.hasActiveRecording
                                || !appState.isPersistenceAvailable
                                || appState.isCaptureTransitioning
                        )
                    }
                }
            }

            if isCurrentRecording || !hasSavedRecording {
                RecordingInputMeter()
            }

            if appState.transcriptionActivityLabel(for: meetingID) == nil, !appState.statusMessage.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                    Text(appState.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }

        }
        .panelStyle()
    }

    private var selectedSourceIncludesMicrophone: Bool {
        appState.selectedCaptureSource == .microphone || appState.selectedCaptureSource == .mixed
    }

    private func statusColor(for state: RecordingStartupState) -> Color {
        switch state {
        case .idle:
            return .secondary
        case .starting:
            return .orange
        case .recording:
            return .green
        case .paused:
            return .blue
        case .failed:
            return .red
        }
    }

}

private struct RecordingInputMeter: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let level = appState.inputLevel.isFinite ? min(max(appState.inputLevel, 0), 1) : 0
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("输入音量")
                Spacer()
                Text("\(Int(level * 100))%").monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
            ProgressView(value: level).tint(.green)
        }
    }
}

private struct RecordingStartupErrorCard: View {
    let message: String
    let canSwitchToMicrophone: Bool
    let onCopy: () -> Void
    let onSwitchToMicrophone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text("录音未开始")
                        .font(.headline)
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.callout)
                        .textSelection(.enabled)
                }
                Spacer()
            }

            HStack(spacing: 10) {
                Button("复制报错", action: onCopy)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                if canSwitchToMicrophone {
                    Button("改用麦克风录制", action: onSwitchToMicrophone)
                }
            }
        }
        .padding(12)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.red.opacity(0.35), lineWidth: 1)
        )
    }
}
