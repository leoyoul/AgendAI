import AItingjiCore
import SwiftUI

struct PeopleView: View {
    @Environment(AppState.self) private var appState
    @State private var selectedPersonID: VoiceprintPerson.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            libraryHeader
                .padding(.horizontal, 24)
                .padding(.vertical, 16)

            Divider()

            HSplitView {
                List(selection: $selectedPersonID) {
                    ForEach(appState.people) { person in
                        PersonLibraryRow(
                            person: person,
                            isCurrentUser: appState.currentUserPersonID == person.id
                        )
                            .tag(person.id)
                    }
                }
                .listStyle(.inset)
                .environment(\.defaultMinListRowHeight, 48)
                .frame(minWidth: 220, idealWidth: 260, maxWidth: 300)

                Group {
                    if let person = selectedPerson {
                        PersonEditorView(
                            person: person,
                            sampleCount: appState.voiceprintSamples.filter { $0.personID == person.id }.count,
                            onDelete: {
                                if appState.deletePerson(person.id) {
                                    selectedPersonID = appState.people.first?.id
                                }
                            }
                        )
                        .id(person.id)
                    } else {
                        ContentUnavailableView(
                            "暂无人员",
                            systemImage: "person.2",
                            description: Text("点击新增人员开始配置。")
                        )
                    }
                }
                .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            }

            if !appState.libraryStatusMessage.isEmpty {
                Divider()
                Text(appState.libraryStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
            }
        }
        .navigationTitle("人员配置")
        .onAppear {
            if selectedPerson == nil {
                selectedPersonID = appState.people.first?.id
            }
        }
    }

    private var libraryHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("人员配置")
                    .font(AppTypography.settingsTitle)
                Text("\(appState.people.filter(\.isActive).count) 名启用人员")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                selectedPersonID = appState.addPerson()
            } label: {
                Label("新增人员", systemImage: "person.badge.plus")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var selectedPerson: VoiceprintPerson? {
        appState.people.first { $0.id == selectedPersonID }
    }
}

private struct PersonLibraryRow: View {
    let person: VoiceprintPerson
    let isCurrentUser: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: person.isActive ? "person.crop.circle.fill" : "person.crop.circle")
                .font(AppTypography.sidebarIcon)
                .foregroundStyle(person.isActive ? Color.secondary : Color.secondary.opacity(0.5))
                .frame(width: AppLayoutMetrics.Sidebar.iconSlotWidth, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(person.displayName)
                    .font(.body.weight(.medium))
                Text(person.jobTitle.isEmpty ? "岗位未设置" : person.jobTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if isCurrentUser {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.tint)
                    .help("当前用户")
                    .accessibilityLabel("当前用户")
            }

        }
        .padding(.vertical, 6)
    }
}

private struct PersonEditorView: View {
    @Environment(AppState.self) private var appState
    @State private var draft: VoiceprintPerson
    @State private var aliasesText: String
    @State private var rolesText: String
    @State private var showsDeleteConfirmation = false

    let sampleCount: Int
    let onDelete: () -> Void

    init(person: VoiceprintPerson, sampleCount: Int, onDelete: @escaping () -> Void) {
        _draft = State(initialValue: person)
        _aliasesText = State(initialValue: person.aliases.joined(separator: "、"))
        _rolesText = State(initialValue: person.roleTags.joined(separator: "、"))
        self.sampleCount = sampleCount
        self.onDelete = onDelete
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("身份") {
                    personField("姓名", text: $draft.displayName)
                    personField("岗位", text: $draft.jobTitle)
                    personField("角色标签", text: $rolesText)
                    Toggle("启用", isOn: $draft.isActive)
                    Toggle("设为当前用户", isOn: Binding(
                        get: { appState.currentUserPersonID == draft.id },
                        set: { isCurrent in
                            _ = appState.setCurrentUserPerson(isCurrent ? draft.id : nil)
                        }
                    ))
                    .disabled(!draft.isActive)
                }

                Section("称呼") {
                    personField("简称与其他称呼", text: $aliasesText)
                }

                Section("职责") {
                    TextEditor(text: $draft.responsibilities)
                        .font(.body)
                        .frame(height: 88)
                        .scrollContentBackground(.hidden)
                        .overlay(alignment: .topLeading) {
                            if draft.responsibilities.isEmpty {
                                Text("描述此人负责的业务、项目或交付范围")
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.top, 8)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel("职责说明")
                }

                Section("本地资料") {
                    LabeledContent("声纹样本") {
                        Text("\(sampleCount) 个")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .formStyle(.grouped)
            .font(.body)
            .controlSize(.regular)
            .scrollContentBackground(.hidden)

            Divider()
            HStack {
                Button(role: .destructive) {
                    showsDeleteConfirmation = true
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                Spacer()
                Button {
                    draft.aliases = Self.parseList(aliasesText)
                    draft.roleTags = Self.parseList(rolesText)
                    if appState.savePerson(draft),
                       let persisted = appState.people.first(where: { $0.id == draft.id }) {
                        draft = persisted
                        aliasesText = persisted.aliases.joined(separator: "、")
                        rolesText = persisted.roleTags.joined(separator: "、")
                    }
                } label: {
                    Label("保存", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
            }
            .font(.body)
            .controlSize(.regular)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .alert("删除人员“\(draft.displayName)”？", isPresented: $showsDeleteConfirmation) {
            Button("删除", role: .destructive, action: onDelete)
            Button("取消", role: .cancel) {}
        } message: {
            Text("人员资料和声纹样本将被删除，已有会议转写不会改动。")
        }
    }

    private func personField(_ title: String, text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: 420)
        }
    }

    private static func parseList(_ value: String) -> [String] {
        value.components(separatedBy: CharacterSet(charactersIn: "、,，;；\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
