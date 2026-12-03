import AItingjiCore
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct MeetingDetailView: View {
    @Environment(AppState.self) private var appState
    @State private var playback = MeetingAudioPlaybackController()
    @State private var titleText = ""
    @State private var showsMinutesPromptSheet = false
    @State private var opensModelSettingsAfterAudioImportDismiss = false
    @State private var additionalMinutesPrompt = ""
    @State private var preservesManualActions = true
    @State private var replacesManualContent = false
    @State private var showsMinutesEditor = false
    @State private var selectedTab: MeetingDetailTab = .recording
    @State private var showingFollowUpDiagnostics = false
    @State private var showsExportPreview = false
    @State private var showsImageImporter = false
    @State private var showsAudioImportSheet = false
    @State private var imageImporterNoteID: MeetingNote.ID?
    @State private var editingWorkItem: WorkItem?
    let meeting: Meeting
    let onOpenMeeting: (Meeting.ID) -> Void
    let onOpenModelSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let bannerMode = activeProcessingBannerMode {
                    PostprocessingLockBanner(
                        mode: bannerMode,
                        onStopRetranscription: bannerMode == .manualRetranscribing
                            ? { appState.stopSelectedRecordingRetranscription() }
                            : nil
                    )
                } else if meeting.isArchived {
                    MeetingContentLockBanner(meeting: meeting)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 16)
            .padding(.bottom, 16)

            HStack(spacing: 4) {
                ForEach(MeetingDetailTab.allCases) { tab in
                    Button {
                        selectedTab = tab
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.systemImage)
                            Text(tab.title)
                            tabIndicator(for: tab)
                        }
                        .font(.system(size: 13, weight: selectedTab == tab ? .semibold : .medium))
                        .foregroundStyle(selectedTab == tab ? Color.primary : Color.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .frame(maxWidth: .infinity)
                        .background(selectedTab == tab ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .help(tab.title)
                    .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                }
            }
            .padding(5)
            .modifier(AppGlassSurface(cornerRadius: 14))
            .frame(maxWidth: 580)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.bottom, 16)

            tabContentContainer
        }
        .environment(playback)
        .onDisappear { playback.stop() }
        .onChange(of: appState.transcriptExportVersion) { _, _ in appState.refreshExportPreview() }
        .onAppear {
            titleText = meeting.title
            if meeting.captureSource == .imported {
                let hasImportStatus = appState.audioImportJobsByMeeting[meeting.id].map { $0.stage != .completed } == true
                    || appState.audioImportErrorsByMeeting[meeting.id] != nil
                selectedTab = hasImportStatus ? .recording : .transcript
            }
        }
        .sheet(isPresented: $showsMinutesPromptSheet) {
            MeetingMinutesPromptSheet(
                prompt: $additionalMinutesPrompt,
                preservesManualActions: $preservesManualActions,
                hasManualActions: appState.selectedMeetingMinutesArtifact?.document.actionsManuallyEdited == true,
                hasManualContent: appState.selectedMeetingMinutesArtifact?.document.manuallyEditedAt != nil,
                replacesManualContent: $replacesManualContent,
                onCancel: { showsMinutesPromptSheet = false },
                onGenerate: {
                    showsMinutesPromptSheet = false
                    appState.generateSelectedMeetingMinutes(additionalPrompt: additionalMinutesPrompt, preserveManualActions: preservesManualActions, replaceManualContent: replacesManualContent)
                }
            )
        }
        .sheet(isPresented: $showsMinutesEditor) {
            if let artifact = appState.selectedMeetingMinutesArtifact {
                MeetingMinutesEditorView(document: artifact.document, onClose: { showsMinutesEditor = false })
            }
        }
        .sheet(isPresented: $showsAudioImportSheet, onDismiss: {
            guard opensModelSettingsAfterAudioImportDismiss else { return }
            opensModelSettingsAfterAudioImportDismiss = false
            onOpenModelSettings()
        }) {
            AudioImportSheet(
                meetingID: meeting.id,
                onOpenModelSettings: {
                    opensModelSettingsAfterAudioImportDismiss = true
                    showsAudioImportSheet = false
                },
                onStarted: { selectedTab = .recording }
            )
        }
        .fileImporter(
            isPresented: $showsImageImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: true,
            onCompletion: handleImageImport
        )
        .popover(item: $editingWorkItem, arrowEdge: .top) { item in
            WorkItemEditorView(
                item: item,
                people: appState.people,
                onSave: { appState.updateWorkItem($0) ? nil : appState.statusMessage },
                onDelete: {
                    _ = appState.deleteWorkItem(item.id)
                    editingWorkItem = nil
                },
                onOpenSourceMeeting: { meetingID in
                    editingWorkItem = nil
                    _ = appState.selectMeeting(meetingID)
                },
                onCancel: { editingWorkItem = nil }
            )
        }
        .onChange(of: meeting.title) { _, newTitle in
            titleText = newTitle
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    appState.updateSelectedMeetingTitle(titleText)
                } label: {
                    Label("保存标题", systemImage: "checkmark")
                }
                .disabled(
                    titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || titleText == meeting.title
                        || appState.isSelectedMeetingContentLocked
                )
                .help("保存会议标题")
            }
        }
    }

    private var tabContentContainer: some View {
        ScrollView {
            selectedTabContent
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 8)
                .padding(.bottom, 28)
        }
        .id(selectedTab)
    }

    @ViewBuilder
    private var selectedTabContent: some View {
        switch selectedTab {
        case .recording:
            VStack(alignment: .leading, spacing: 20) {
                if appState.audioImportJobsByMeeting[meeting.id]?.stage != .completed,
                   appState.audioImportJobsByMeeting[meeting.id] != nil
                    || appState.audioImportErrorsByMeeting[meeting.id] != nil {
                    AudioImportProgressBanner(
                        meetingID: meeting.id,
                        job: appState.audioImportJobsByMeeting[meeting.id],
                        mergeProgress: appState.audioImportProgressByMeeting[meeting.id],
                        damagedJobError: appState.audioImportErrorsByMeeting[meeting.id],
                        onReselectAudio: { showsAudioImportSheet = true }
                    )
                }
                PermissionBannerView()
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 20) {
                        RecordingControlsView(meetingID: meeting.id, onImportAudio: { showsAudioImportSheet = true })
                            .frame(width: 400)
                        MeetingAudioPlaybackView(meeting: meeting)
                            .frame(minWidth: 360)
                    }
                    VStack(alignment: .leading, spacing: 20) {
                        RecordingControlsView(meetingID: meeting.id, onImportAudio: { showsAudioImportSheet = true })
                        MeetingAudioPlaybackView(meeting: meeting)
                    }
                }
                MeetingTranscriptView(
                    onGenerateMinutes: triggerManualMinutesGeneration,
                    onOpenMinutes: { selectedTab = .minutes }
                )
            }
        case .transcript:
            VStack(spacing: 20) {
                MeetingAudioPlaybackView(meeting: meeting)
                exportPanel
                MeetingTranscriptView(
                    onGenerateMinutes: triggerManualMinutesGeneration,
                    onOpenMinutes: { selectedTab = .minutes }
                )
            }
        case .minutes:
            meetingMinutesPanel
        case .notes:
            meetingNotesPanel
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 12) {
                TextField("会议标题", text: $titleText, axis: .vertical)
                    .font(.title.weight(.semibold))
                    .lineLimit(1...2)
                    .textFieldStyle(.plain)
                    .disabled(appState.isSelectedMeetingContentLocked)
                    .help("编辑标题后按回车，或点击工具栏的保存按钮")
                    .onSubmit {
                        appState.updateSelectedMeetingTitle(titleText)
                    }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        MeetingStatusBadge(status: meeting.status)
                        meetingMetadata
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        MeetingStatusBadge(status: meeting.status)
                        meetingMetadata
                    }
                }
                if appState.isSelectedMeetingContentLocked {
                    Text("当前会议暂不可编辑。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if appState.shouldShowSelectedMeetingRecordingTimer {
                recordingTimer
            }
        }
    }

    private var meetingMetadata: some View {
        HStack(spacing: 12) {
            Text(meeting.captureSource.displayName)
            Label(meeting.audioFilePath == nil ? "音频未保存" : "音频已保存", systemImage: "waveform")
            Text((meeting.startedAt ?? meeting.createdAt).formatted(.dateTime.month().day().hour().minute()))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var recordingTimer: some View {
        let isPaused = appState.recordingStartupState == .paused
        let isStarting = appState.recordingStartupState == .starting
        let accentColor: Color = isPaused ? .orange : .red
        let label = isPaused ? "录制已暂停" : (isStarting ? "准备录制" : "录制时间")
        let elapsedTime = RecordingControlPresentation.formattedElapsedTime(
            milliseconds: appState.recordingElapsedMs
        )

        return VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: isPaused ? "pause.circle.fill" : "record.circle.fill")
                    .font(.title2)
                    .foregroundStyle(accentColor)
                Text(elapsedTime)
                    .font(.system(size: 36, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            Text(label)
                .font(.caption.bold())
                .foregroundStyle(accentColor)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(accentColor.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label)，\(elapsedTime)")
    }

    private var exportPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("转写记录导出", systemImage: "doc.plaintext")
                    .font(.headline)
                Spacer()
                Button {
                    appState.chooseTranscriptFileForImport(onImported: onOpenMeeting)
                } label: {
                    Label("导入转写记录", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.bordered)
                .disabled(!appState.isPersistenceAvailable)
                .help("支持可直接读取的文本文件；文件排版不会改变标准会议纪要格式。")
                Picker("文字版本", selection: Binding(get: { appState.transcriptExportVersion }, set: { appState.transcriptExportVersion = $0 })) {
                    ForEach(TranscriptExportVersion.allCases, id: \.self) { version in
                        Text(version.displayName).tag(version)
                    }
                }
                .frame(width: 170)
                Button("刷新预览") {
                    appState.refreshExportPreview()
                }
                .disabled(appState.isPostprocessingSelectedMeeting)
                .help("刷新当前 Markdown 导出预览，不会生成会议纪要文件。")
                Button {
                    appState.exportSelectedMeetingMarkdown()
                } label: {
                    Label("导出 .md", systemImage: "square.and.arrow.down")
                }
                .disabled(appState.isPostprocessingSelectedMeeting)
            }

            DisclosureGroup("Markdown 预览", isExpanded: $showsExportPreview) {
                ScrollView {
                    Text(appState.exportPreview.isEmpty ? "暂无可导出的内容。" : appState.exportPreview)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .frame(height: 260)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .panelStyle()
    }

    private var meetingMinutesPanel: some View {
        let includedNoteCount = appState.notesByMeeting[meeting.id, default: []].filter(\.includeInMinutes).count

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("会议纪要", systemImage: "doc.text")
                    .font(.headline)
                Spacer()
                if appState.isGeneratingSelectedMeetingMinutes {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("生成中")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if appState.selectedMeetingMinutesArtifact != nil {
                    Button {
                        additionalMinutesPrompt = ""
                        preservesManualActions = true
                        replacesManualContent = false
                        showsMinutesPromptSheet = true
                    } label: {
                        Label("继续整理", systemImage: "sparkles")
                    }
                    .appPrimaryAction()
                    .disabled(!appState.canGenerateSelectedMeetingMinutes)
                }
            }

            if let visionWarning = appState.selectedMeetingMinutesVisionWarning {
                Label(visionWarning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            if let artifact = appState.selectedMeetingMinutesArtifact {
                if let message = appState.selectedMeetingMinutesGenerationError {
                    Label("\(message) 当前显示的是上一次成功生成的纪要。", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 8) {
                    Button { showsMinutesEditor = true } label: {
                        Label("编辑正文", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.isSelectedMeetingContentLocked || appState.isMeetingRecording(meeting.id))
                    Button {
                        appState.previewSelectedMeetingMinutesHTML()
                    } label: {
                        Label("预览 HTML", systemImage: "eye")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        appState.exportSelectedMeetingMinutes(.markdown)
                    } label: {
                        Label("导出 MD", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        appState.exportSelectedMeetingMinutes(.html)
                    } label: {
                        Label("导出 HTML", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Text("仅依据本场会议资料")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                MeetingMinutesDocumentView(
                    model: MeetingMinutesPresentationModel(document: artifact.document)
                )
                .padding(.vertical, 4)
            } else if appState.isGeneratingSelectedMeetingMinutes {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在生成会议纪要")
                        .font(.headline)
                    Text("将根据当前转写记录与会议笔记生成结构化纪要并更新标题；可以切换到其他会议，结果会保留在当前会议。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            } else if let error = appState.selectedMeetingMinutesGenerationError {
                ContentUnavailableView {
                    Label("标准会议纪要生成失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("\(error)\n\n原始转写已保留，可随时点击下方按钮重新生成。")
                } actions: {
                    Button {
                        appState.generateSelectedMeetingMinutes()
                    } label: {
                        Label("重新生成", systemImage: "sparkles")
                    }
                    .appPrimaryAction()
                    .controlSize(.large)
                    .disabled(!appState.canGenerateSelectedMeetingMinutes)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                ContentUnavailableView {
                    Label("按需生成会议纪要", systemImage: "sparkles")
                } description: {
                    VStack(spacing: 8) {
                        Text(emptyMinutesDescription)
                            .multilineTextAlignment(.center)
                        if !appState.selectedSegments.isEmpty {
                            HStack(spacing: 8) {
                                Label("\(appState.selectedSegments.count) 段转写记录", systemImage: "text.bubble")
                                if includedNoteCount > 0 {
                                    Text("·")
                                    Label("\(includedNoteCount) 条笔记", systemImage: "note.text")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.secondary.opacity(0.08), in: Capsule())
                        }
                    }
                } actions: {
                    if !appState.selectedSegments.isEmpty {
                        if appState.hasEnabledMeetingMinutesModel {
                            Button {
                                appState.generateSelectedMeetingMinutes()
                            } label: {
                                Label("根据转写生成会议纪要", systemImage: "sparkles")
                            }
                            .appPrimaryAction()
                            .controlSize(.large)
                            .disabled(!appState.canGenerateSelectedMeetingMinutes)
                        } else {
                            Button {
                                onOpenModelSettings()
                            } label: {
                                Label("前往配置纪要模型", systemImage: "slider.horizontal.3")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            }

        }
        .panelStyle()
    }

    private var meetingNotesPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("会议笔记", systemImage: "note.text")
                    .font(.headline)
                Spacer()
                Button {
                    _ = appState.addMeetingNote()
                } label: {
                    Label("新建笔记", systemImage: "square.and.pencil")
                }
                .appPrimaryAction()
                .disabled(appState.isSelectedMeetingContentLocked)
            }

            Text("记录会议中的补充信息、手写内容和图片资料。笔记默认参与会议纪要生成。")
                .font(.callout)
                .foregroundStyle(.secondary)

            if appState.selectedMeetingNotes.isEmpty {
                ContentUnavailableView(
                    "还没有会议笔记",
                    systemImage: "note.text.badge.plus",
                    description: Text("点击“新建笔记”开始记录文字或图片。")
                )
                .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(appState.selectedMeetingNotes) { content in
                        MeetingNoteCard(
                            content: content,
                            isLocked: appState.isSelectedMeetingContentLocked,
                            onBodyChanged: { body in
                                _ = appState.updateMeetingNote(noteID: content.note.id, body: body)
                            },
                            onIncludeChanged: { includeInMinutes in
                                _ = appState.setMeetingNoteIncluded(
                                    noteID: content.note.id,
                                    includeInMinutes: includeInMinutes
                                )
                            },
                            onAddImage: {
                                imageImporterNoteID = content.note.id
                                showsImageImporter = true
                            },
                            onDeleteImage: { imageID in
                                _ = appState.deleteMeetingNoteImage(imageID: imageID)
                            },
                            onDelete: {
                                _ = appState.deleteMeetingNote(noteID: content.note.id)
                            }
                        )
                    }
                }
            }
        }
        .panelStyle()
    }

    private func handleImageImport(_ result: Result<[URL], Error>) {
        guard let noteID = imageImporterNoteID else { return }
        imageImporterNoteID = nil
        switch result {
        case let .success(urls):
            for url in urls {
                do {
                    let secured = url.startAccessingSecurityScopedResource()
                    defer {
                        if secured { url.stopAccessingSecurityScopedResource() }
                    }
                    let data = try Data(contentsOf: url)
                    guard data.count <= 20 * 1024 * 1024 else {
                        appState.statusMessage = "图片过大，单张图片不能超过 20 MB。"
                        continue
                    }
                    let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/jpeg"
                    guard let thumbnailData = Self.makeThumbnail(from: data) else {
                        appState.statusMessage = "无法读取图片：(url.lastPathComponent)"
                        continue
                    }
                    _ = appState.addMeetingNoteImage(
                        noteID: noteID,
                        filename: url.lastPathComponent,
                        mimeType: mimeType,
                        originalData: data,
                        thumbnailData: thumbnailData
                    )
                } catch {
                    appState.statusMessage = "图片读取失败：" + error.localizedDescription
                }
            }
        case let .failure(error):
            if (error as NSError).code != NSUserCancelledError {
                appState.statusMessage = "图片选择失败：" + error.localizedDescription
            }
        }
    }

    private static func makeThumbnail(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(
                  source,
                  0,
                  [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 320,
                      kCGImageSourceCreateThumbnailWithTransform: true
                  ] as CFDictionary
              ) else {
            return nil
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private var activeProcessingBannerMode: ProcessingBannerMode? {
        if appState.isRecordingRetranscriptionSelectedMeeting {
            return .manualRetranscribing
        }
        if appState.selectedMeetingPostprocessingPhase == .transcribing {
            return .autoTranscribing
        }
        if appState.isGeneratingSelectedMeetingMinutes {
            return .generatingMinutes
        }
        return nil
    }

    private func triggerManualMinutesGeneration() {
        selectedTab = .minutes
        appState.generateSelectedMeetingMinutes()
    }

    @ViewBuilder
    private func tabIndicator(for tab: MeetingDetailTab) -> some View {
        switch tab {
        case .recording:
            if appState.isMeetingRecording(meeting.id) {
                Circle()
                    .fill(appState.recordingStartupState == .paused ? Color.orange : Color.red)
                    .frame(width: 6, height: 6)
            }
        case .transcript:
            if appState.isTranscribingSelectedMeeting {
                ProgressView()
                    .controlSize(.mini)
            } else if !appState.selectedSegments.isEmpty {
                Text("\(appState.selectedSegments.count)")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.secondary.opacity(0.14), in: Capsule())
            }
        case .notes:
            let noteCount = appState.notesByMeeting[meeting.id, default: []].count
            if noteCount > 0 {
                Text("\(noteCount)")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.secondary.opacity(0.14), in: Capsule())
            }
        case .minutes:
            if appState.isGeneratingSelectedMeetingMinutes {
                ProgressView()
                    .controlSize(.mini)
            } else if appState.selectedMeetingMinutesArtifact != nil {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
            } else if appState.selectedMeetingMinutesGenerationError != nil {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
            }
        }
    }

    private var emptyMinutesDescription: String {
        if appState.isTranscribingSelectedMeeting {
            return "正在一次性转写完整录音，完成后可核对转写并点击生成会议纪要。"
        }
        if appState.selectedSegments.isEmpty {
            return "完成录音转写或导入转写记录后，即可按需手动生成会议纪要。"
        }
        if !appState.hasEnabledMeetingMinutesModel {
            return "已获得转写内容；请先在模型配置中新增并启用纪要模型，再手动生成。"
        }
        return "默认不自动生成会议纪要；核对转写记录与笔记后，点击下方按钮生成并自动更新标题。"
    }

}

private enum MeetingDetailTab: String, CaseIterable, Identifiable {
    case recording
    case transcript
    case notes
    case minutes

    var id: Self { self }

    var title: String {
        switch self {
        case .recording: "录音"
        case .transcript: "转写记录"
        case .notes: "笔记"
        case .minutes: "会议纪要"
        }
    }

    var systemImage: String {
        switch self {
        case .recording: "waveform"
        case .transcript: "doc.plaintext"
        case .notes: "note.text"
        case .minutes: "doc.text"
        }
    }
}

private struct MeetingMinutesPromptSheet: View {
    @Binding var prompt: String
    @Binding var preservesManualActions: Bool
    let hasManualActions: Bool
    let hasManualContent: Bool
    @Binding var replacesManualContent: Bool
    let onCancel: () -> Void
    let onGenerate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("继续整理会议纪要")
                .font(.headline)
            Text("可补充本次生成的整理要求，不填写则使用内置提示词。")
                .font(.callout)
                .foregroundStyle(.secondary)

            if hasManualContent {
                Toggle("本次整理可替换我编辑过的正文", isOn: $replacesManualContent)
                Text("当前人工修改会保留，勾选后才会生成新的正文。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if hasManualActions {
                Picker("人工修改的待办", selection: $preservesManualActions) {
                    Text("保留待办并重新生成").tag(true)
                    Text("重置待办并重新生成").tag(false)
                }
                Text(preservesManualActions
                     ? "保留全部现有待办，只更新纪要其他部分。"
                     : "本次生成将替换全部现有待办，包括人工修改。")
                    .font(.caption)
                    .foregroundStyle(preservesManualActions ? Color.secondary : Color.orange)
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $prompt)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(.quaternary, lineWidth: 1)
                    )
                if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("例如：重点提取明确的行动项和风险")
                        .foregroundStyle(.tertiary)
                        .padding(.top, 16)
                        .padding(.leading, 14)
                        .allowsHitTesting(false)
                }
            }
            .frame(minHeight: 150)

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("开始生成", action: onGenerate)
                    .disabled(hasManualContent && !replacesManualContent)
                    .appPrimaryAction()
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560)
    }
}

private struct MeetingNoteCard: View {
    let content: MeetingNoteContent
    let isLocked: Bool
    let onBodyChanged: (String) -> Void
    let onIncludeChanged: (Bool) -> Void
    let onAddImage: () -> Void
    let onDeleteImage: (MeetingNoteImage.ID) -> Void
    let onDelete: () -> Void

    @State private var draftBody: String
    @State private var saveTask: Task<Void, Never>?
    @State private var showsDeleteConfirmation = false

    init(
        content: MeetingNoteContent,
        isLocked: Bool,
        onBodyChanged: @escaping (String) -> Void,
        onIncludeChanged: @escaping (Bool) -> Void,
        onAddImage: @escaping () -> Void,
        onDeleteImage: @escaping (MeetingNoteImage.ID) -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.content = content
        self.isLocked = isLocked
        self.onBodyChanged = onBodyChanged
        self.onIncludeChanged = onIncludeChanged
        self.onAddImage = onAddImage
        self.onDeleteImage = onDeleteImage
        self.onDelete = onDelete
        _draftBody = State(initialValue: content.note.body)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label(
                    content.note.createdAt.formatted(date: .abbreviated, time: .shortened),
                    systemImage: "clock"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                Spacer()

                Toggle(
                    "纳入纪要",
                    isOn: Binding(
                        get: { content.note.includeInMinutes },
                        set: { onIncludeChanged($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .disabled(isLocked)

                Button {
                    showsDeleteConfirmation = true
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .disabled(isLocked)
                .help("删除笔记")
            }

            TextEditor(text: $draftBody)
                .font(.body)
                .frame(minHeight: 100, maxHeight: 220)
                .padding(6)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                }
                .disabled(isLocked)
                .onChange(of: draftBody) { _, newValue in
                    saveTask?.cancel()
                    saveTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        guard !Task.isCancelled else { return }
                        onBodyChanged(newValue)
                    }
                }
                .onChange(of: content.note.body) { _, newValue in
                    guard newValue != draftBody else { return }
                    draftBody = newValue
                }

            if !content.images.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 10)], spacing: 10) {
                    ForEach(content.images) { image in
                        MeetingNoteImageThumbnail(
                            image: image,
                            isLocked: isLocked,
                            onDelete: { onDeleteImage(image.id) }
                        )
                    }
                }
            }

            HStack(spacing: 12) {
                Button {
                    onAddImage()
                } label: {
                    Label("添加图片", systemImage: "photo.badge.plus")
                }
                .disabled(isLocked)

                if content.note.includeInMinutes {
                    Label("本条会参与会议纪要", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Label("本条不会参与会议纪要", systemImage: "slash.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(.quaternary, lineWidth: 1)
        }
        .onDisappear {
            saveTask?.cancel()
            if draftBody != content.note.body {
                onBodyChanged(draftBody)
            }
        }
        .confirmationDialog(
            "删除这条笔记？",
            isPresented: $showsDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("删除笔记", role: .destructive, action: onDelete)
            Button("取消", role: .cancel) {}
        } message: {
            Text("笔记中的图片也会一并删除。")
        }
    }
}

private struct MeetingNoteImageThumbnail: View {
    let image: MeetingNoteImage
    let isLocked: Bool
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                if let nsImage = NSImage(data: image.thumbnailData) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(height: 150)
                        .background(Color.secondary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    ContentUnavailableView("无法预览", systemImage: "photo")
                        .frame(maxWidth: .infinity)
                        .frame(height: 150)
                }

                Button(action: onDelete) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.55))
                }
                .buttonStyle(.borderless)
                .padding(6)
                .disabled(isLocked)
                .help("删除图片")
            }

            Text(image.filename.isEmpty ? "图片" : image.filename)
                .font(.caption)
                .lineLimit(1)

            Label(image.visionStatus.displayName, systemImage: image.visionStatus.systemImage)
                .font(.caption2)
                .foregroundStyle(image.visionStatus == .failed ? .red : .secondary)

            if image.visionStatus == .failed,
               let reason = image.visionError?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private enum ProcessingBannerMode: Equatable {
    case autoTranscribing
    case manualRetranscribing
    case generatingMinutes
}

private struct PostprocessingLockBanner: View {
    let mode: ProcessingBannerMode
    let onStopRetranscription: (() -> Void)?

    private var title: String {
        switch mode {
        case .autoTranscribing:
            return "完整录音转写中"
        case .manualRetranscribing:
            return "正在重新转写完整录音"
        case .generatingMinutes:
            return "会议纪要生成中"
        }
    }

    private var subtitle: String {
        switch mode {
        case .autoTranscribing:
            return "正在一次性转写完整录音；完成后可核对转写并按需手动生成会议纪要。可切换其他会议或开始新录音。"
        case .manualRetranscribing:
            return "正在重新转写完整录音，不会自动覆盖已有会议纪要；停止后将保留原有转写记录。"
        case .generatingMinutes:
            return "正在根据当前转写记录与笔记生成正式纪要并更新标题；当前会议暂不可编辑或归档，可切换其他会议。"
        }
    }

    private var badgeText: String {
        switch mode {
        case .autoTranscribing, .manualRetranscribing:
            return "转写中"
        case .generatingMinutes:
            return "生成中"
        }
    }

    private var accentColor: Color {
        switch mode {
        case .autoTranscribing, .manualRetranscribing:
            return .blue
        case .generatingMinutes:
            return .orange
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(accentColor)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let onStopRetranscription {
                Button("停止转写", role: .destructive, action: onStopRetranscription)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Text(badgeText)
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(accentColor.opacity(0.14), in: Capsule())
                .foregroundStyle(accentColor)
        }
        .padding(14)
        .background(accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(accentColor.opacity(0.32), lineWidth: 1)
        )
    }
}

private struct MeetingContentLockBanner: View {
    let meeting: Meeting

    var body: some View {
        Label(
            "会议已归档，请先恢复后再编辑。",
            systemImage: "archivebox"
        )
        .font(.callout)
        .foregroundStyle(.orange)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

extension View {
    func panelStyle() -> some View {
        self
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppSurface.content, in: RoundedRectangle(cornerRadius: AppSurface.cornerRadius))
    }
}

private extension MeetingNoteVisionStatus {
    var displayName: String {
        switch self {
        case .pending: "待识别"
        case .processing: "识别中"
        case .completed: "已识别"
        case .failed: "识别失败"
        }
    }

    var systemImage: String {
        switch self {
        case .pending: "clock"
        case .processing: "hourglass"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }
}
