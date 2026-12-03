import AItingjiCore
import SwiftUI

struct MeetingMinutesActionEditor: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let meetingID: String
    let actionIndex: Int
    let expectedDocument: MeetingMinutesDocument
    let action: MeetingMinutesAction

    @State private var title: String
    @State private var deadline: String
    @State private var deliverable: String
    @State private var dependencies: String
    @State private var acceptanceCriteria: String
    @State private var ownerText: String
    @State private var selectedStatus: WorkItemStatus
    @State private var statusChanged = false
    @State private var saveError: String?


    init(
        meetingID: String,
        actionIndex: Int,
        expectedDocument: MeetingMinutesDocument,
        action: MeetingMinutesAction
    ) {
        self.meetingID = meetingID
        self.actionIndex = actionIndex
        self.expectedDocument = expectedDocument
        self.action = action
        _title = State(initialValue: action.action)
        _ownerText = State(initialValue: action.owners.filter { $0 != "待确认" }.joined(separator: "、"))
        _deadline = State(initialValue: action.deadline == "待确认" ? "" : action.deadline)
        _deliverable = State(initialValue: action.deliverable ?? "")
        _dependencies = State(initialValue: (action.dependencies ?? []).joined(separator: "\n"))
        _acceptanceCriteria = State(initialValue: action.acceptanceCriteria ?? "")
        _selectedStatus = State(initialValue: Self.status(for: action.status))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("编辑会议待办")
                .font(.title2.weight(.semibold))

            Form {
                TextField("任务标题", text: $title, axis: .vertical)
                    .lineLimit(1...3)

                TextField("负责人（未明确可留空）", text: $ownerText)

                VStack(alignment: .leading, spacing: 5) {
                    Text("截止日期")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("未明确（留空）", text: $deadline)
                        .textFieldStyle(.roundedBorder)
                    Text("可填写日期或原始截止说明；清空表示未明确。")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Picker("状态", selection: Binding(
                    get: { selectedStatus },
                    set: { selectedStatus = $0; statusChanged = true }
                )) {
                    ForEach(WorkItemStatus.allCases, id: \.self) { status in
                        Text(status.displayName).tag(status)
                    }
                }
                if let originalStatus = action.status,
                   WorkItemStatus(rawValue: originalStatus) == nil,
                   !WorkItemStatus.allCases.contains(where: { $0.displayName == originalStatus }) {
                    Text("原状态：\(originalStatus)；未重新选择时保留原值。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                TextField("交付物", text: $deliverable, axis: .vertical)
                    .lineLimit(2...5)
                TextField("依赖（每行一项）", text: $dependencies, axis: .vertical)
                    .lineLimit(2...5)
                TextField("验收标准", text: $acceptanceCriteria, axis: .vertical)
                    .lineLimit(2...5)

                LabeledContent("原始依据") {
                    Text(action.evidence ?? "待确认")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: 360, alignment: .leading)
                }
            }
            .formStyle(.grouped)

            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(minWidth: 520, idealWidth: 600, minHeight: 560, idealHeight: 650)
    }

    private func save() {
        var editedAction = action
        editedAction.action = title.trimmingCharacters(in: .whitespacesAndNewlines)
        editedAction.deadline = deadline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "待确认"
            : deadline.trimmingCharacters(in: .whitespacesAndNewlines)
        editedAction.deliverable = deliverable
        editedAction.dependencies = dependencies
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        editedAction.acceptanceCriteria = acceptanceCriteria

        editedAction.owners = ownerText.components(separatedBy: CharacterSet(charactersIn: "、，,"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        if statusChanged {
            editedAction.status = selectedStatus.displayName
        }

        do {
            try appState.saveMeetingMinutesAction(
                meetingID: meetingID,
                actionIndex: actionIndex,
                expectedDocument: expectedDocument,
                editedAction: editedAction,
                ownerPersonID: nil,
                statusChanged: statusChanged
            )
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }

    private static func status(for value: String?) -> WorkItemStatus {
        guard let value else { return .pendingConfirmation }
        if let status = WorkItemStatus(rawValue: value) { return status }
        return WorkItemStatus.allCases.first { $0.displayName == value } ?? .pendingConfirmation
    }
}
