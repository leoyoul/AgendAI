import AItingjiCore
import SwiftUI

struct WorkItemEditorView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var draft: WorkItem
    @State private var deletionConfirmation = WorkItemDeletionConfirmation()
    @State private var tagText: String
    @State private var selectedOwnerID: String
    @State private var validationMessage = ""

    let people: [VoiceprintPerson]
    var isNew = false
    /// 返回 nil 表示保存成功，否则返回可直接展示的失败原因。
    let onSave: (WorkItem) -> String?
    let onDelete: () -> Void
    let onOpenSourceMeeting: (Meeting.ID) -> Void
    let onCancel: () -> Void
    var onDidSave: () -> Void = {}

    init(
        item: WorkItem,
        people: [VoiceprintPerson],
        isNew: Bool = false,
        onSave: @escaping (WorkItem) -> String?,
        onDelete: @escaping () -> Void,
        onOpenSourceMeeting: @escaping (Meeting.ID) -> Void,
        onCancel: @escaping () -> Void,
        onDidSave: @escaping () -> Void = {}
    ) {
        _draft = State(initialValue: item)
        self.isNew = isNew
        _tagText = State(initialValue: item.tags.joined(separator: ", "))
        _selectedOwnerID = State(initialValue: item.ownerPersonIDs.first ?? "")
        self.people = people.filter(\.isActive)
        self.onSave = onSave
        self.onDelete = onDelete
        self.onOpenSourceMeeting = onOpenSourceMeeting
        self.onCancel = onCancel
        self.onDidSave = onDidSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(isNew ? "新建任务" : (draft.source == .manual ? "编辑个人任务" : "编辑工作台任务"), systemImage: "checklist")
                .font(.title2.bold())

            Form {
                Section("基本信息") {
                    TextField("任务标题", text: $draft.title)
                    TextField("详情", text: $draft.detail, axis: .vertical)
                        .lineLimit(3...6)
                    TextField("交付物", text: $draft.deliverable)
                    TextField("验收标准", text: $draft.acceptanceCriteria, axis: .vertical)
                        .lineLimit(3...5)
                }

                Section("负责人") {
                    if people.isEmpty {
                        Text(isNew ? "可先保存到任务池，再补充负责人。" : "人员库暂无可用人员。")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("唯一负责人", selection: $selectedOwnerID) {
                            Text("请选择负责人").tag("")
                            ForEach(people) { person in
                                Text(person.displayName).tag(person.id)
                            }
                        }
                        .onChange(of: selectedOwnerID) { _, newValue in
                            draft.ownerPersonIDs = newValue.isEmpty ? [] : [newValue]
                        }
                    }
                    if !draft.ownerNameHints.isEmpty {
                        Text("待匹配：\(draft.ownerNameHints.joined(separator: "、"))")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text(isNew || draft.inboxState == .pending
                        ? "确认任务前可先保留负责人待确认。"
                        : "进入工作台的任务必须选择一名人员库中的唯一负责人。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("计划日期") {
                    OptionalWorkItemDateField(title: "计划开始", date: $draft.plannedStartDate, suggestedDate: draft.plannedEndDate)
                    OptionalWorkItemDateField(title: "计划截止", date: $draft.plannedEndDate, suggestedDate: draft.plannedStartDate)
                }

                Section("跟踪") {
                    if draft.inboxState == .imported {
                        Picker("状态", selection: $draft.status) {
                            ForEach(WorkItemStatus.allCases.filter { $0 != .pendingConfirmation }, id: \.self) { status in
                                Text(status.displayName).tag(status)
                            }
                        }
                    } else {
                        LabeledContent("工作阶段", value: "导入工作台后设置")
                    }
                    Picker("优先级", selection: $draft.priority) {
                        ForEach(WorkItemPriority.allCases, id: \.self) { priority in
                            Text(priority.displayName).tag(priority)
                        }
                    }
                    TextField("标签（用逗号分隔）", text: $tagText)
                    TextField("完成备注 / 成果说明", text: $draft.completionNote, axis: .vertical)
                        .lineLimit(2...5)
                }
            }
            .formStyle(.grouped)

            Section {
                HStack {
                    Label(inboxStateTitle, systemImage: inboxStateSymbol)
                    Spacer()
                    if let importedAt = draft.importedAt, draft.inboxState == .imported {
                        Text("导入于 \(importedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if draft.inboxState == .imported {
                        Button("退回任务池") {
                            if appState.returnWorkItemToInbox(draft.id) { dismiss() }
                            else { validationMessage = appState.statusMessage }
                        }
                        .buttonStyle(.bordered)
                    } else if draft.inboxState == .ignored {
                        Button("恢复到任务池") {
                            if appState.returnWorkItemToInbox(draft.id) { dismiss() }
                            else { validationMessage = appState.statusMessage }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(.horizontal, 4)

            if !appState.sourceSummary(for: draft.id).isEmpty {
                Text(appState.sourceSummary(for: draft.id))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !appState.externalSourceURLs(for: draft.id).isEmpty {
                HStack {
                    ForEach(Array(appState.externalSourceURLs(for: draft.id).enumerated()), id: \.offset) { index, url in
                        Link("打开原始来源 \(index + 1)", destination: url)
                            .font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let sourceTitle = draft.sourceMeetingTitle {
                Button {
                    if let meetingID = draft.sourceMeetingID {
                        onOpenSourceMeeting(meetingID)
                        dismiss()
                    }
                } label: {
                    Label("打开来源会议：\(sourceTitle)", systemImage: "arrow.turn.down.right")
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            HStack {
                if !isNew {
                    Button("删除任务", role: .destructive) {
                        deletionConfirmation.request([draft.id])
                    }
                }
                Spacer()
                Button("取消") {
                    onCancel()
                    dismiss()
                }
                Button(isNew ? "保存到任务池" : "保存") {
                    draft.plannedStartDate = draft.plannedStartDate.map { WorkItemDate.normalized($0) }
                    draft.plannedEndDate = draft.plannedEndDate.map { WorkItemDate.normalized($0) }
                    draft.tags = tagText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if !isNew && draft.inboxState == .imported && draft.status != .pendingConfirmation && draft.ownerPersonIDs.count != 1 {
                        validationMessage = "请选择唯一负责人后再保存。"
                        return
                    }
                    if let failureReason = onSave(draft) {
                        validationMessage = failureReason
                    } else {
                        onDidSave()
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            if !validationMessage.isEmpty {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(22)
        .frame(minWidth: 560, minHeight: 620)
        .alert("删除任务？", isPresented: $deletionConfirmation.isPresented) {
            Button("删除任务", role: .destructive) {
                if deletionConfirmation.confirm({ _ in onDelete(); return true }) {
                    dismiss()
                }
            }
            Button("取消", role: .cancel) { deletionConfirmation.cancel() }
        } message: {
            Text("删除后无法恢复这些任务及其关联来源记录；刷新来源不会重新导入已删除的任务。")
        }
    }

    private var inboxStateTitle: String {
        switch draft.inboxState {
        case .pending: "待导入任务池"
        case .imported: "已导入工作台"
        case .ignored: "已忽略"
        }
    }

    private var inboxStateSymbol: String {
        switch draft.inboxState {
        case .pending: "tray"
        case .imported: "checkmark.circle"
        case .ignored: "eye.slash"
        }
    }

}
