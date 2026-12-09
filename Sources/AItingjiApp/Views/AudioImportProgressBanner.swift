import AItingjiCore
import SwiftUI

struct AudioImportProgressBanner: View {
    let meetingID: Meeting.ID
    let job: AudioImportJob?
    let mergeProgress: AudioImportMergeProgress?
    let damagedJobError: String?
    let onReselectAudio: () -> Void

    @Environment(AppState.self) private var appState
    @State private var showsStopConfirmation = false

    var body: some View {
        Group {
            if let damagedJobError, job == nil {
                content(for: .damagedJob(error: damagedJobError), isActive: false)
            } else if let job, job.stage != .completed {
                content(for: .make(job: job, mergeProgress: mergeProgress), isActive: job.stage != .failed)
            }
        }
        .confirmationDialog("停止音频导入？", isPresented: $showsStopConfirmation, titleVisibility: .visible) {
            Button("停止导入", role: .destructive) { appState.cancelAudioImport(meetingID: meetingID) }
            Button("继续导入", role: .cancel) {}
        } message: {
            Text("已合并的录音和已保存的转写会保留。停止后可从失败阶段继续处理。")
        }
    }

    @ViewBuilder
    private func content(for presentation: AudioImportPresentation, isActive: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                if isActive {
                    ProgressView().controlSize(.small).padding(.top, 2)
                } else {
                    Image(systemName: presentation.errorText == nil ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(.red)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(presentation.stageText).font(.headline)
                    if let detail = presentation.detailText {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                    if let warning = presentation.warningText {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let error = presentation.errorText {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if isActive {
                    Button("停止导入", role: .destructive) { showsStopConfirmation = true }
                        .buttonStyle(.bordered)
                } else if let action = presentation.failureAction {
                    switch action {
                    case .reselectAudio:
                        Button("重新选择音频", systemImage: "arrow.clockwise") { onReselectAudio() }
                            .buttonStyle(.borderedProminent)
                    case .continueProcessing:
                        Button("继续处理", systemImage: "play.fill") {
                            _ = appState.retryAudioImport(meetingID: meetingID)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            if isActive, let progress = presentation.progress {
                ProgressView(value: progress)
                    .tint(.accentColor)
            }
        }
        .padding(14)
        .background((isActive ? Color.accentColor : Color.red).opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke((isActive ? Color.accentColor : Color.red).opacity(0.2), lineWidth: 1))
    }
}
