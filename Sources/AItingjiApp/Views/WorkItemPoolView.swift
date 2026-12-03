import AItingjiCore
import SwiftUI

struct WorkItemPoolView: View {
    @Environment(AppState.self) private var appState
    let onSelectMeeting: (Meeting.ID) -> Void

    @State private var editingItem: WorkItem?
    @State private var selectedWorkItemIDs: Set<WorkItem.ID> = []
    @State private var deletionConfirmation = WorkItemDeletionConfirmation()
    @State private var searchQuery = ""
    @State private var selectedSource: WorkItemSource?
    @State private var selectedOwnerID = ""
    @State private var showsIgnoredItems = false
    @State private var batchMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            Divider()

            if visibleWorkItems.isEmpty {
                ContentUnavailableView {
                    Label(showsIgnoredItems ? "没有匹配的任务" : "待办任务池为空", systemImage: "checkmark.circle")
                } description: {
                    Text("新生成的会议任务和外部来源任务会显示在这里，导入后进入工作台。")
                } actions: {
                    Button("新建任务") {
                        beginNewTask()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(visibleWorkItems) { item in
                            WorkItemPoolRow(
                                item: item,
                                people: appState.people,
                                sourceSummary: appState.sourceSummary(for: item.id),
                                externalSourceURLs: appState.externalSourceURLs(for: item.id),
                                isIgnored: item.inboxState == .ignored,
                                isSelected: selectedWorkItemIDs.contains(item.id),
                                onSelectionChange: { isSelected in
                                    if isSelected {
                                        selectedWorkItemIDs.insert(item.id)
                                    } else {
                                        selectedWorkItemIDs.remove(item.id)
                                    }
                                },
                                onUpdate: { updated in
                                    appState.updateWorkItem(updated)
                                },
                                onImport: { itemID in
                                    appState.confirmWorkItem(itemID)
                                },
                                onIgnore: { itemID in
                                    appState.ignoreWorkItem(itemID)
                                },
                                onRestore: { itemID in
                                    appState.returnWorkItemToInbox(itemID)
                                },
                                onDelete: { itemID in
                                    deletionConfirmation.request([itemID])
                                },
                                onOpenDetails: { editingItem = $0 },
                                onOpenSourceMeeting: onSelectMeeting
                            )
                        }
                    }
                    .padding(20)
                }
            }
        }
        .background(AppSurface.canvas)
        .sheet(item: $editingItem) { item in
            let isNew = !appState.workItems.contains(where: { $0.id == item.id })
            WorkItemEditorView(
                item: item,
                people: appState.people,
                isNew: isNew,
                onSave: { updated in
                    if isNew {
                        guard appState.saveNewManualWorkItem(updated) != nil else { return appState.statusMessage }
                        searchQuery = ""
                        selectedSource = nil
                        selectedOwnerID = ""
                        showsIgnoredItems = false
                        return nil
                    }
                    return appState.updateWorkItem(updated) ? nil : appState.statusMessage
                },
                onDelete: {
                    if appState.deleteWorkItem(item.id) {
                        selectedWorkItemIDs.remove(item.id)
                    }
                    editingItem = nil
                },
                onOpenSourceMeeting: { meetingID in
                    editingItem = nil
                    onSelectMeeting(meetingID)
                },
                onCancel: { editingItem = nil }
            )
        }
        .onChange(of: visibleWorkItemIDs) { _, ids in
            let visibleIDs = Set(ids)
            selectedWorkItemIDs.formIntersection(visibleIDs)
            deletionConfirmation.ids.formIntersection(visibleIDs)
        }
        .alert("删除任务？", isPresented: $deletionConfirmation.isPresented) {
            Button("删除 \(deletionConfirmation.ids.count) 项", role: .destructive) {
                _ = deletionConfirmation.confirm { ids in
                    guard appState.deleteWorkItems(Array(ids)) else { return false }
                    selectedWorkItemIDs.subtract(ids)
                    return true
                }
            }
            Button("取消", role: .cancel) {
                deletionConfirmation.cancel()
            }
        } message: {
            Text("删除后无法恢复这些任务及其关联来源记录；刷新来源不会重新导入已删除的任务。")
        }
        .alert("导入结果", isPresented: Binding(
            get: { !batchMessage.isEmpty },
            set: { if !$0 { batchMessage = "" } }
        )) {
            Button("好") { batchMessage = "" }
        } message: {
            Text(batchMessage)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("待办任务池")
                        .font(AppTypography.pageTitle)
                    Text("确认来源与任务信息后，选择导入工作台或忽略")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Text("待导入 \(appState.workItems.filter { $0.inboxState == .pending }.count) 项")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.orange.opacity(0.12), in: Capsule())
                    .accessibilityLabel("待导入任务 \(appState.workItems.filter { $0.inboxState == .pending }.count) 项")
                if !visibleWorkItemIDs.isEmpty {
                    Toggle(
                        allWorkItemsSelected ? "取消全选" : "全选",
                        isOn: allWorkItemsSelectionBinding
                    )
                    .toggleStyle(.checkbox)
                    .accessibilityLabel(allWorkItemsSelected ? "取消全选待确认任务" : "全选待确认任务")
                }
                Button {
                    beginNewTask()
                } label: {
                    Label("新建任务", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appState.isPersistenceAvailable)
            }

            if pendingSelectedCount > 0 || !selectedWorkItemIDs.isEmpty {
                HStack(spacing: 10) {
                    if pendingSelectedCount > 0 {
                        Button("导入所选 (\(pendingSelectedCount))") {
                            let ids = Array(selectedWorkItemIDs.intersection(visiblePendingIDs))
                            let failures = appState.importWorkItems(ids: ids)
                            batchMessage = failures.joined(separator: "\n")
                            selectedWorkItemIDs.subtract(visiblePendingIDs)
                        }
                        .buttonStyle(.borderedProminent)
                        Button("忽略所选 (\(pendingSelectedCount))", role: .destructive) {
                            let ids = selectedWorkItemIDs.intersection(visiblePendingIDs)
                            for id in ids { _ = appState.ignoreWorkItem(id) }
                            selectedWorkItemIDs.subtract(ids)
                        }
                        .buttonStyle(.bordered)
                    }
                    if !selectedWorkItemIDs.isEmpty {
                        Button("删除所选 (\(selectedWorkItemIDs.count))", role: .destructive) {
                            requestBatchDeletion()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            HStack(spacing: 14) {
                TextField("搜索任务、负责人或来源", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                Picker("来源", selection: $selectedSource) {
                    Text("所有来源").tag(nil as WorkItemSource?)
                    ForEach(WorkItemSource.allCases, id: \.self) { source in
                        Text(source.displayName).tag(source as WorkItemSource?)
                    }
                }
                .frame(maxWidth: 210)
                Picker("负责人", selection: $selectedOwnerID) {
                    Text("所有负责人").tag("")
                    Text("未分配").tag("__unassigned__")
                    ForEach(appState.people.filter(\.isActive)) { person in
                        Text(person.displayName).tag(person.id)
                    }
                }
                .frame(maxWidth: 180)
                Toggle("显示已忽略", isOn: $showsIgnoredItems)
                    .toggleStyle(.checkbox)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background(.bar.opacity(0.72))
    }

    private func beginNewTask() {
        editingItem = appState.makeManualWorkItemDraft()
    }

    private var visibleWorkItemIDs: [WorkItem.ID] {
        visibleWorkItems.map(\.id)
    }

    private var visiblePendingIDs: [WorkItem.ID] {
        visibleWorkItems.filter { $0.inboxState == .pending }.map(\.id)
    }

    private var pendingSelectedCount: Int {
        selectedWorkItemIDs.intersection(visiblePendingIDs).count
    }

    private var visibleWorkItems: [WorkItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.workItems
            .filter { $0.inboxState == .pending || (showsIgnoredItems && $0.inboxState == .ignored) }
            .filter { selectedSource == nil || $0.source == selectedSource }
            .filter { item in
                guard !selectedOwnerID.isEmpty else { return true }
                if selectedOwnerID == "__unassigned__" { return item.ownerPersonIDs.isEmpty }
                return item.ownerPersonIDs.contains(selectedOwnerID)
            }
            .filter { item in
                guard !query.isEmpty else { return true }
                let names = appState.people.filter { item.ownerPersonIDs.contains($0.id) }.map(\.displayName).joined(separator: " ")
                return [item.title, item.detail, item.source.displayName, appState.sourceSummary(for: item.id),
                        item.ownerNameHints.joined(separator: " "), names]
                    .joined(separator: " ").localizedCaseInsensitiveContains(query)
            }
            .sorted { $0.updatedAt < $1.updatedAt }
    }

    private var allWorkItemsSelected: Bool {
        !visibleWorkItemIDs.isEmpty
            && selectedWorkItemIDs.isSuperset(of: visibleWorkItemIDs)
    }

    private var allWorkItemsSelectionBinding: Binding<Bool> {
        Binding(
            get: { allWorkItemsSelected },
            set: { shouldSelectAll in
                if shouldSelectAll {
                    selectedWorkItemIDs.formUnion(visibleWorkItemIDs)
                } else {
                    selectedWorkItemIDs.subtract(visibleWorkItemIDs)
                }
            }
        )
    }

    private func requestBatchDeletion() {
        let visibleIDs = Set(visibleWorkItemIDs)
        let ids = selectedWorkItemIDs.intersection(visibleIDs)
        guard !ids.isEmpty else { return }
        deletionConfirmation.request(ids)
    }
}

private struct WorkItemPoolRow: View {
    let item: WorkItem
    @State private var draft: WorkItem
    @State private var persistedTitle: String
    @State private var validationMessage = ""
    @FocusState private var isTitleFocused: Bool

    let people: [VoiceprintPerson]
    let sourceSummary: String
    let externalSourceURLs: [URL]
    let isIgnored: Bool
    let isSelected: Bool
    let onSelectionChange: (Bool) -> Void
    let onUpdate: (WorkItem) -> Bool
    let onImport: (WorkItem.ID) -> Bool
    let onIgnore: (WorkItem.ID) -> Bool
    let onRestore: (WorkItem.ID) -> Bool
    let onDelete: (WorkItem.ID) -> Void
    let onOpenDetails: (WorkItem) -> Void
    let onOpenSourceMeeting: (Meeting.ID) -> Void

    init(
        item: WorkItem,
        people: [VoiceprintPerson],
        sourceSummary: String,
        externalSourceURLs: [URL],
        isIgnored: Bool,
        isSelected: Bool,
        onSelectionChange: @escaping (Bool) -> Void,
        onUpdate: @escaping (WorkItem) -> Bool,
        onImport: @escaping (WorkItem.ID) -> Bool,
        onIgnore: @escaping (WorkItem.ID) -> Bool,
        onRestore: @escaping (WorkItem.ID) -> Bool,
        onDelete: @escaping (WorkItem.ID) -> Void,
        onOpenDetails: @escaping (WorkItem) -> Void,
        onOpenSourceMeeting: @escaping (Meeting.ID) -> Void
    ) {
        self.item = item
        _draft = State(initialValue: item)
        _persistedTitle = State(initialValue: item.title)
        self.people = people.filter(\.isActive)
        self.sourceSummary = sourceSummary
        self.externalSourceURLs = externalSourceURLs
        self.isIgnored = isIgnored
        self.isSelected = isSelected
        self.onSelectionChange = onSelectionChange
        self.onUpdate = onUpdate
        self.onImport = onImport
        self.onIgnore = onIgnore
        self.onRestore = onRestore
        self.onDelete = onDelete
        self.onOpenDetails = onOpenDetails
        self.onOpenSourceMeeting = onOpenSourceMeeting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    selectionToggle
                    taskSummary
                        .frame(minWidth: 250, maxWidth: .infinity, alignment: .leading)
                    Divider()
                    ownerEditor
                        .frame(width: 190, alignment: .leading)
                    dateEditor
                        .frame(width: 290, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 7) {
                        actionControls
                    }
                    .frame(width: 150, alignment: .trailing)
                }

                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 14) {
                        selectionToggle
                        taskSummary
                    }
                    Divider()
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 14) {
                            ownerEditor
                                .frame(width: 190, alignment: .leading)
                            dateEditor
                                .frame(width: 290, alignment: .leading)
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            ownerEditor
                            dateEditor
                        }
                    }
                    HStack(spacing: 14) {
                        actionControls
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            DisclosureGroup("查看详情") {
                VStack(alignment: .leading, spacing: 6) {
                    detailLine("详情", draft.detail)
                    detailLine("交付物", draft.deliverable)
                    detailLine("验收标准", draft.acceptanceCriteria)
                    if !draft.tags.isEmpty {
                        detailLine("标签", draft.tags.joined(separator: "、"))
                    }
                }
                .padding(.top, 8)
            }
            .font(.caption)

            if !validationMessage.isEmpty {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .background(AppSurface.content, in: RoundedRectangle(cornerRadius: AppSurface.cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: AppSurface.cornerRadius)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(isIgnored ? "已忽略任务" : "待导入任务")：\(draft.title)，\(confirmationReason)")
        .onChange(of: item) { _, updated in
            draft = updated
            persistedTitle = updated.title
        }
    }

    private var selectionToggle: some View {
        Toggle("选择任务", isOn: selectionBinding)
            .labelsHidden()
            .toggleStyle(.checkbox)
            .accessibilityLabel("选择任务：\(draft.title)")
    }

    private var taskSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(isIgnored ? Color.secondary : Color.orange).frame(width: 8, height: 8)
                TextField("任务标题", text: $draft.title)
                    .textFieldStyle(.plain)
                    .font(.headline)
                    .lineLimit(1)
                    .focused($isTitleFocused)
                    .onSubmit { saveTitle() }
                    .onChange(of: isTitleFocused) { _, isFocused in
                        if !isFocused { saveTitle() }
                    }
                    .accessibilityLabel("任务标题")
                Text(draft.source.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            if let meetingTitle = draft.sourceMeetingTitle {
                HStack(spacing: 4) {
                    Image(systemName: "calendar")
                    Text("来源会议：\(meetingTitle)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if !draft.ownerNameHints.isEmpty {
                Text("原始负责人：\(draft.ownerNameHints.joined(separator: "、"))")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let sourceDeadlineText = draft.sourceDeadlineText, !sourceDeadlineText.isEmpty {
                Text("原始截止日期：\(sourceDeadlineText)")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Text(confirmationReason)
                .font(.caption)
                .foregroundStyle(.orange)
            if !sourceSummary.isEmpty {
                Text(sourceSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !externalSourceURLs.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(externalSourceURLs.enumerated()), id: \.offset) { index, url in
                        Link("原始来源 \(index + 1)", destination: url)
                            .font(.caption)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var actionControls: some View {
        Button(isIgnored ? "恢复到任务池" : "导入工作台") {
            guard saveDraft() else { return }
            if isIgnored {
                if !onRestore(draft.id) { validationMessage = "恢复失败。" }
            } else if !onImport(draft.id) {
                validationMessage = "导入失败，请检查负责人和计划日期。"
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!isIgnored && !canConfirm)

        Button("详情") {
            onOpenDetails(draft)
        }
        .buttonStyle(.link)

        HStack(spacing: 10) {
            Menu {
                if let meetingID = draft.sourceMeetingID {
                    Button("打开来源会议") {
                        onOpenSourceMeeting(meetingID)
                    }
                }
                if !isIgnored {
                    Button("忽略任务", role: .destructive) {
                        if !onIgnore(draft.id) {
                            validationMessage = "忽略失败。"
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
            }
            .menuStyle(.borderlessButton)

            Button(role: .destructive) {
                onDelete(draft.id)
            } label: {
                Image(systemName: "trash")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .help("删除任务")
            .accessibilityLabel("删除任务：\(draft.title)")
        }
    }

    private var ownerEditor: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("负责人")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if people.isEmpty {
                Text("暂无启用人员")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                Picker("负责人", selection: ownerBinding) {
                    Text("请选择负责人").tag("")
                    ForEach(people) { person in
                        Text(person.displayName).tag(person.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var dateEditor: some View {
        HStack(spacing: 12) {
            OptionalWorkItemDateField(title: "开始", date: startDateBinding, suggestedDate: draft.plannedEndDate)
            OptionalWorkItemDateField(title: "截止", date: endDateBinding, suggestedDate: draft.plannedStartDate)
        }
    }

    private var ownerBinding: Binding<String> {
        Binding(
            get: { draft.ownerPersonIDs.first ?? "" },
            set: { value in
                var candidate = draft
                candidate.ownerPersonIDs = value.isEmpty ? [] : [value]
                if !value.isEmpty { candidate.ownerNameHints = [] }
                save(candidate)
            }
        )
    }

    private var selectionBinding: Binding<Bool> {
        Binding(
            get: { isSelected },
            set: { newValue in
                onSelectionChange(newValue)
            }
        )
    }

    private var startDateBinding: Binding<Date?> {
        Binding(
            get: { draft.plannedStartDate },
            set: { value in
                var candidate = draft
                candidate.plannedStartDate = value.map { WorkItemDate.normalized($0) }
                save(candidate)
            }
        )
    }

    private var endDateBinding: Binding<Date?> {
        Binding(
            get: { draft.plannedEndDate },
            set: { value in
                var candidate = draft
                candidate.plannedEndDate = value.map { WorkItemDate.normalized($0) }
                save(candidate)
            }
        )
    }

    private var canConfirm: Bool {
        guard draft.ownerPersonIDs.count == 1,
              let ownerID = draft.ownerPersonIDs.first,
              people.contains(where: { $0.id == ownerID }),
              let end = draft.plannedEndDate else { return false }
        let start = draft.plannedStartDate ?? end
        return WorkItemDate.normalized(start) <= WorkItemDate.normalized(end)
    }

    private var confirmationReason: String {
        guard draft.ownerPersonIDs.count == 1,
              let ownerID = draft.ownerPersonIDs.first,
              people.contains(where: { $0.id == ownerID }) else {
            return "待确认负责人"
        }
        guard let end = draft.plannedEndDate else { return "待确认截止日期" }
        let start = draft.plannedStartDate ?? end
        guard WorkItemDate.normalized(start) <= WorkItemDate.normalized(end) else {
            return "日期范围错误"
        }
        return "信息已齐全，可以确认"
    }

    @discardableResult
    private func saveDraft() -> Bool {
        save(draft)
    }

    /// 行内标题：回车或失焦时提交。标题不允许为空，
    /// 提交失败时还原为上次成功保存的标题，避免列表中留下空标题。
    private func saveTitle() {
        var candidate = draft
        candidate.title = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.title.isEmpty else {
            draft.title = persistedTitle
            validationMessage = "任务标题不能为空，已还原。"
            return
        }
        guard candidate.title != persistedTitle else {
            draft.title = persistedTitle
            return
        }
        save(candidate)
    }

    @discardableResult
    private func save(_ candidate: WorkItem) -> Bool {
        guard onUpdate(candidate) else {
            validationMessage = "修改未保存，请检查日期范围。"
            return false
        }
        draft = candidate
        persistedTitle = candidate.title
        validationMessage = ""
        return true
    }

    @ViewBuilder
    private func detailLine(_ title: String, _ value: String) -> some View {
        if !value.isEmpty {
            Text("\(title)：\(value)")
                .foregroundStyle(.secondary)
        }
    }
}
