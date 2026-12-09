import AItingjiCore
import SwiftUI

struct ModelSettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var meetingMinutesPromptDraft = ""
    @State private var supplementaryKey = ""
    @State private var supplementaryEnabled = false
    @State private var supplementaryBaseURL = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                Toggle("电池供电时，运行本地 AI 前询问", isOn: Binding(
                    get: { appState.warnBeforeLocalAIOnBattery },
                    set: { appState.setWarnBeforeLocalAIOnBattery($0) }
                ))
                DisclosureGroup("录音与后台运行") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(appState.recordingShortcutMessage)
                        Button("重新注册快捷键") { appState.retryRecordingShortcut?() }
                        Text("关闭窗口后可在菜单栏查看并停止录音。退出会小纪会停止采集，先保存已有录音。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.top, 8)
                }
                ForEach(activeModelSourceTypes, id: \.self) { type in
                    modelSection(type: type)
                    if type == .asr { supplementaryASRSettings }
                }
                DisclosureGroup("数据与卸载") {
                    AppDataManagementView().padding(.top, 8)
                }

            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .navigationTitle("模型配置")
        .onAppear {
            meetingMinutesPromptDraft = appState.meetingMinutesPrompt
            supplementaryKey = appState.supplementaryASRSource.apiKey
            supplementaryBaseURL = appState.supplementaryASRSource.baseURL
            supplementaryEnabled = appState.supplementaryASRSource.enabled
        }
        .onChange(of: appState.meetingMinutesPrompt) { _, newValue in
            meetingMinutesPromptDraft = newValue
        }
        .disabled(!appState.isPersistenceAvailable)
        .overlay(alignment: .top) {
            if !appState.isPersistenceAvailable {
                Text("本地数据库不可用，模型配置已锁定。")
                    .font(.caption.bold())
                    .padding(8)
                    .background(.red.opacity(0.15), in: Capsule())
                    .padding(.top, 8)
            }
        }
    }

    private var supplementaryASRSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("补充转写", isOn: $supplementaryEnabled)
            TextField("服务地址，例如 https://asr.example.com/v1", text: $supplementaryBaseURL)
                .textFieldStyle(.roundedBorder)
            SecureField("API Key", text: $supplementaryKey)
                .textFieldStyle(.roundedBorder)
            Button("保存补充转写配置") {
                appState.saveSupplementaryASR(
                    enabled: supplementaryEnabled, baseURL: supplementaryBaseURL, apiKey: supplementaryKey
                )
            }
            .disabled(
                (supplementaryEnabled && SupplementaryASR.serviceURL(supplementaryBaseURL) == nil)
                    || (supplementaryEnabled == appState.supplementaryASRSource.enabled
                        && supplementaryBaseURL == appState.supplementaryASRSource.baseURL
                        && supplementaryKey == appState.supplementaryASRSource.apiKey)
            )
        }
        .panelStyle()
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("模型配置")
                .font(AppTypography.settingsTitle)
            Text("配置转写与会议纪要使用的本地或兼容模型。")
                .foregroundStyle(.secondary)
        }
    }

    private var activeModelSourceTypes: [ModelSourceType] {
        [.asr, .agent]
    }



    private func modelSection(type: ModelSourceType) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(type.displayName)
                    .font(.headline)
                Spacer()
                Button("新增\(type.displayName)服务") {
                    appState.addModelSource(type: type)
                }
            }
            if type == .asr {
                Text("录音保存后，可在「转写记录」手动运行本机转写。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if type == .meetingMinutes {
                Text("录音结束后自动生成，也可手动重新生成；输出按固定模板渲染为 MD 和 HTML，原始转写保持不变。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if type == .agent {
                Text("默认不自动生成会议纪要；核对转写记录后手动点击即可生成或继续整理纪要，理解图片笔记需要模型支持视觉。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("会议结束后整理口水词和可读性；未启用时保留转写原文。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            let sources = appState.modelSources.filter { $0.type == type }
            if sources.isEmpty {
                ContentUnavailableView(
                    unavailableTitle(for: type),
                    systemImage: "server.rack",
                    description: Text(unavailableDescription(for: type))
                )
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ForEach(sources) { source in
                    ModelSourceCard(source: source)
                }
            }
            if type == .agent {
                Divider()
                meetingMinutesPromptEditor
            }
        }
        .panelStyle()
    }

    private var meetingMinutesPromptEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
            Label("会议纪要提示词", systemImage: "text.quote")
                    .font(.headline)
                Spacer()
                Text("\(meetingMinutesPromptDraft.count) 字")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $meetingMinutesPromptDraft)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 360, maxHeight: 480)
                .padding(8)
                .background(.background)
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                }

            HStack {
                Button {
                    appState.updateMeetingMinutesPrompt(meetingMinutesPromptDraft)
                } label: {
                    Label("保存提示词", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    meetingMinutesPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || meetingMinutesPromptDraft == appState.meetingMinutesPrompt
                )

                Button {
                    meetingMinutesPromptDraft = PostprocessPrompt.meetingMinutes
                    appState.updateMeetingMinutesPrompt(PostprocessPrompt.meetingMinutes)
                } label: {
                    Label("恢复默认", systemImage: "arrow.counterclockwise")
                }
                .disabled(appState.meetingMinutesPrompt == PostprocessPrompt.meetingMinutes)

                Spacer()
            }
        }
    }

    private func unavailableTitle(for type: ModelSourceType) -> String {
        switch type {
        case .supplementaryASR:
            return "补充转写"
        case .asr:
            return "未配置转写模型"
        case .postprocess:
            return "未配置后处理模型"
        case .meetingMinutes:
            return "未配置会议纪要模型"
        case .voiceprint:
            return "未配置声纹模型"
        case .agent:
            return "未配置纪要模型"
        }
    }

    private func unavailableDescription(for type: ModelSourceType) -> String {
        switch type {
        case .supplementaryASR:
            return "补充转写"
        case .asr:
            return "请配置 OpenAI 兼容 ASR 服务，例如本地 OMLX 转写服务。"
        case .postprocess:
            return "请新增 OpenAI 兼容服务；未配置时会保留转写原文。"
        case .meetingMinutes:
            return "请新增 OpenAI 兼容文本模型，用于生成正式会议纪要。"
        case .voiceprint:
            return "声纹模型由会小纪内置服务管理。"
        case .agent:
            return "请新增本地或 OpenAI 兼容文本模型，用于生成和继续整理会议纪要。"
        }
    }
}

private struct ModelSourceCard: View {
    @Environment(AppState.self) private var appState
    let source: ModelSource
    @State private var draft: ModelSource
    @State private var showingDeleteConfirmation = false

    init(source: ModelSource) {
        self.source = source
        _draft = State(initialValue: source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("配置名称", text: $draft.name)
                    .font(.headline)
                    .textFieldStyle(.roundedBorder)
                if source.isDefault {
                    Text("默认")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.blue.opacity(0.14), in: Capsule())
                }
                Spacer()
                Text(source.enabled ? "启用" : "停用")
                    .font(.caption)
                    .foregroundStyle(source.enabled ? .green : .secondary)
            }

            TextField("Base URL", text: $draft.baseURL)
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .disabled(isBundledVoiceprint)

            if usesInsecureRemoteHTTP {
                Label(
                    "此 HTTP 地址会明文传输 API Key、会议转写和纪要，请优先改用 HTTPS。",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption.bold())
                .foregroundStyle(.orange)
            }

            if supportsTextAPIProtocol {
                Picker("API 协议", selection: $draft.apiProtocol) {
                    ForEach(ModelAPIProtocol.allCases, id: \.self) { apiProtocol in
                        Text(apiProtocol.displayName).tag(apiProtocol)
                    }
                }
                .pickerStyle(.segmented)
                Text(apiProtocolDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SecureField(apiKeyPlaceholder, text: $draft.apiKey)
                .textFieldStyle(.roundedBorder)
            if !isBundledVoiceprint {
                Text("API Key 仅明文保存在本机会小纪数据库，不再使用 macOS 钥匙串。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Picker("模型", selection: selectedModelBinding) {
                    Text("未选择").tag("")
                    ForEach(modelOptions, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                .frame(maxWidth: 320)

                Toggle("启用", isOn: $draft.enabled)
                    .toggleStyle(.switch)

                Toggle("默认", isOn: defaultBinding)
                    .toggleStyle(.switch)

                if draft.type == .agent || draft.type == .meetingMinutes {
                    Toggle("支持视觉输入", isOn: $draft.supportsVision)
                        .toggleStyle(.checkbox)
                }

                Spacer()
            }

            if (draft.type == .agent || draft.type == .meetingMinutes) && !draft.supportsVision {
                Label(
                    "包含图片笔记的会议不能使用此模型生成纪要，请确认模型支持图片理解。",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

            HStack {
                Button("保存") {
                    appState.updateModelSource(draft)
                }
                .buttonStyle(.borderedProminent)

                Button(testButtonTitle) {
                    appState.updateModelSource(draft)
                    appState.testModelSource(draft.id)
                }
                .disabled(!canTestDraft)

                Spacer()

                if let message = source.lastTestMessage {
                    Text("\(source.lastTestOK == true ? "成功" : "失败")：\(message)")
                        .font(.caption)
                        .foregroundStyle(source.lastTestOK == true ? .green : .red)
                } else {
                    Text("未测试")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if draft.type == .meetingMinutes {
                HStack(spacing: 12) {
                    Label("最大并发", systemImage: "arrow.triangle.2.circlepath")
                    Toggle("不限制", isOn: unlimitedMeetingMinutesConcurrencyBinding)
                        .toggleStyle(.switch)
                    if let limit = draft.meetingMinutesMaximumConcurrency {
                        Stepper("最多 \(limit) 路", value: meetingMinutesConcurrencyBinding, in: 1...64)
                            .fixedSize()
                    }
                    Spacer()
                }
                .font(.callout)
                Text("只控制会议纪要生成请求；由你根据当前模型服务选择限制或不限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !isBundledVoiceprint {
                Divider()

                HStack {
                    Text(source.isDefault ? "删除默认服务后，会自动选择同类型剩余启用服务作为默认。" : "删除后不会影响已有会议记录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(role: .destructive) {
                        showingDeleteConfirmation = true
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        }
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: source) { _, newValue in
            draft = newValue
        }
        .confirmationDialog(
            "删除\(source.type.displayName)模型服务？",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("删除“\(source.name)”", role: .destructive) {
                appState.deleteModelSource(source.id)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这只会删除模型配置，不会删除会议录音或转写记录。")
        }
    }

    private var modelOptions: [String] {
        let combined = draft.availableModels + [draft.selectedModel].compactMap { $0 }
        return Array(Set(combined)).sorted()
    }

    private var apiKeyPlaceholder: String {
        isBundledVoiceprint ? "Hugging Face token（可选）" : "API key"
    }

    private var supportsTextAPIProtocol: Bool {
        draft.type == .postprocess || draft.type == .meetingMinutes || draft.type == .agent
    }

    private var usesInsecureRemoteHTTP: Bool {
        guard let components = URLComponents(string: draft.baseURL),
              components.scheme?.lowercased() == "http",
              let host = components.host?.lowercased()
        else {
            return false
        }
        return host != "localhost" && host != "::1" && !host.hasPrefix("127.")
    }

    private var apiProtocolDescription: String {
        switch draft.apiProtocol {
        case .chatCompletions:
            return "请求会发送到 Base URL 下的 /chat/completions。"
        case .responses:
            return "请求会发送到 Base URL 下的 /responses，适用于 GPT Responses API。"
        }
    }

    private var testButtonTitle: String {
        isBundledVoiceprint ? "加载并测试模型" : "拉取模型并测试"
    }

    private var canTestDraft: Bool {
        isBundledVoiceprint || draft.baseURL.hasPrefix("http://") || draft.baseURL.hasPrefix("https://")
    }

    private var isBundledVoiceprint: Bool {
        draft.type == .voiceprint && draft.baseURL == "sidecar://diarization"
    }

    private var selectedModelBinding: Binding<String> {
        Binding(
            get: { draft.selectedModel ?? "" },
            set: { draft.selectedModel = $0.isEmpty ? nil : $0 }
        )
    }

    private var unlimitedMeetingMinutesConcurrencyBinding: Binding<Bool> {
        Binding(
            get: { draft.meetingMinutesMaximumConcurrency == nil },
            set: { isUnlimited in
                draft.meetingMinutesMaximumConcurrency = isUnlimited
                    ? nil
                    : max(1, draft.meetingMinutesMaximumConcurrency ?? 1)
            }
        )
    }

    private var meetingMinutesConcurrencyBinding: Binding<Int> {
        Binding(
            get: { draft.meetingMinutesMaximumConcurrency ?? 1 },
            set: { draft.meetingMinutesMaximumConcurrency = max(1, $0) }
        )
    }

    private var defaultBinding: Binding<Bool> {
        Binding(
            get: { draft.isDefault },
            set: { isDefault in
                draft.isDefault = isDefault
                if isDefault {
                    draft.enabled = true
                    appState.updateModelSource(draft)
                    appState.setDefaultModelSource(draft.id)
                }
            }
        )
    }
}
