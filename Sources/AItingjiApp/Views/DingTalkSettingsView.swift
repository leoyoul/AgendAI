import AItingjiCore
import SwiftUI

struct DingTalkSettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var draft = DingTalkConfiguration()
    @State private var sourceSelectionMessage = ""

    private var hasUnsavedChanges: Bool { draft != appState.dingTalk.configuration }

    var body: some View {
        Section {
            Toggle("启用钉钉同步", isOn: $draft.enabled)
            TextField("dws 可执行文件路径", text: $draft.executablePath)
            Text("填写 dws 的绝对路径。登录会打开终端和浏览器，由你选择授权范围；凭证由 CLI 管理。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("组织与账号", selection: Binding(
                get: { draft.profile ?? "" },
                set: { draft.profile = $0.isEmpty ? nil : $0 }
            )) {
                Text("请选择账号").tag("")
                ForEach(appState.dingTalk.profiles, id: \.id) { profile in
                    Text(profile.displayName).tag(profile.id)
                }
                if let profile = draft.profile,
                   !appState.dingTalk.profiles.contains(where: { $0.id == profile }) {
                    Text("已保存账号：\(profile)").tag(profile)
                }
            }
            ForEach(DingTalkTaskSource.allCases, id: \.self) { source in
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(source.displayName, isOn: Binding(
                        get: { draft.allowedSources.contains(source) },
                        set: { enabled in
                            if enabled { draft.allowedSources.insert(source) }
                            else { draft.allowedSources.remove(source) }
                        }
                    ))
                    .disabled(appState.dingTalk.isVerifiedConnection(draft)
                        && appState.dingTalk.sourceStates[source] == .unsupported)
                    if appState.dingTalk.isVerifiedConnection(draft),
                       let message = appState.dingTalk.messages[source] {
                        Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        Text("尚未验证当前账号的读取能力。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let date = appState.dingTalk.lastSuccess[source] {
                        Text("上次成功同步：\(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if appState.dingTalk.isVerifiedConnection(draft),
                       let diagnostic = appState.dingTalk.diagnostics[source] {
                        DisclosureGroup("查看诊断详情") {
                            Text(diagnostic).font(.caption2).textSelection(.enabled)
                        }
                    }
                }
            }
            HStack {
                Button("登录 / 重新授权") {
                    appState.dingTalk.login(executablePath: draft.executablePath)
                }
                Button("检查连接与读取权限") {
                    appState.dingTalk.check(executablePath: draft.executablePath, profile: draft.profile)
                }
                Button("保存并同步") {
                    if appState.dingTalk.save(draft, synchronizeNow: true) {
                        draft = appState.dingTalk.configuration
                        sourceSelectionMessage = ""
                    }
                }
                Button("立即同步") { appState.dingTalk.synchronize() }
                    .disabled(!appState.dingTalk.configuration.enabled || hasUnsavedChanges)
                if appState.dingTalk.isRunning { ProgressView().controlSize(.small) }
            }
            .disabled(appState.dingTalk.isRunning)
            if hasUnsavedChanges {
                Text("配置尚未保存，请点击“保存并同步”；立即同步使用已保存的配置。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !sourceSelectionMessage.isEmpty {
                Text(sourceSelectionMessage).font(.caption).foregroundStyle(.secondary)
            }
            Text(appState.dingTalk.message)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text("先检查并选择账号，再验证各来源后启用。应用运行期间每 15 分钟刷新；确认导入工作台后，同一事项不会重复入池。审批和宜搭事项通过原文链接处理。")
                .font(.caption).foregroundStyle(.secondary)
        } header: {
            Label("钉钉", systemImage: "tray.and.arrow.down")
        }
        .onAppear { draft = appState.dingTalk.configuration }
        .onChange(of: appState.dingTalk.verificationRevision) { _, _ in
            let available = appState.dingTalk.availableDraft(draft)
            let removed = draft.allowedSources.subtracting(available.allowedSources)
            draft = available
            let names = DingTalkTaskSource.allCases.filter { removed.contains($0) }.map(\.displayName)
            sourceSelectionMessage = names.isEmpty ? "" : "已从待保存配置移除不可用来源：\(names.joined(separator: "、"))。"
        }
    }
}
