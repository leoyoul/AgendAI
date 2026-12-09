import AItingjiCore
import SwiftUI

struct PendingLocalAIView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var stage: PendingLocalAIStage = .transcription
    @State private var selectedIDs: Set<Meeting.ID> = []

    var body: some View {
        let candidates = appState.pendingLocalAIMeetings(for: stage)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("待处理会议").font(.title2.weight(.semibold))
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("处理阶段", selection: $stage) {
                ForEach(PendingLocalAIStage.allCases) { item in
                    Text("待\(item.action) \(appState.pendingLocalAIMeetings(for: item).count)").tag(item)
                }
            }
            .pickerStyle(.segmented)
            .disabled(appState.isLocalAIBatchRunning)
            .onChange(of: stage) { _, _ in selectedIDs.removeAll() }

            if candidates.isEmpty {
                ContentUnavailableView("没有待\(stage.action)的会议", systemImage: "checkmark.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(candidates) { meeting in
                    Toggle(isOn: Binding(
                        get: { selectedIDs.contains(meeting.id) },
                        set: { if $0 { selectedIDs.insert(meeting.id) } else { selectedIDs.remove(meeting.id) } }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(meeting.title).lineLimit(2)
                            Text((meeting.startedAt ?? meeting.createdAt).formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .disabled(appState.isLocalAIBatchRunning)
            }

            if let progress = appState.localAIBatchProgress {
                HStack(spacing: 8) {
                    if appState.isLocalAIBatchRunning { ProgressView().controlSize(.small) }
                    Text(progress).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            HStack {
                if appState.isLocalAIBatchRunning {
                    Spacer()
                    Button("取消批量任务") { appState.cancelLocalAIBatch() }
                } else {
                    Button("全选") { selectedIDs = Set(candidates.map(\.id)) }.disabled(candidates.isEmpty)
                    Button("清空选择") { selectedIDs.removeAll() }.disabled(selectedIDs.isEmpty)
                    Spacer()
                    Button("批量\(stage.action)") {
                        appState.startLocalAIBatch(stage: stage, selectedIDs: selectedIDs)
                    }
                    .appPrimaryAction()
                    .disabled(!candidates.contains { selectedIDs.contains($0.id) })
                }
            }
        }
        .padding(22)
        .frame(width: 560, height: 450)
        .modifier(LocalAIBatteryAlert())
    }
}

struct LocalAIBatteryAlert: ViewModifier {
    @Environment(AppState.self) private var appState

    func body(content: Content) -> some View {
        @Bindable var state = appState
        content.alert("当前笔记本未插电", isPresented: $state.showsBatteryConfirmation) {
            Button("取消", role: .cancel) { appState.resolveBatteryConfirmation(continueRunning: false) }
                .keyboardShortcut(.defaultAction)
            Button("继续执行") { appState.resolveBatteryConfirmation(continueRunning: true) }
        } message: {
            if let label = appState.batteryConfirmationLabel {
                Text("\(label)\n运行本地 AI 任务会增加电池耗电。")
            }
        }
    }
}
