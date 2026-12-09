import AItingjiCore
import SwiftUI
import UniformTypeIdentifiers

struct VocabularyView: View {
    @Environment(AppState.self) private var appState
    @State private var category: String = ""
    @State private var search = ""
    @State private var editing: TerminologyEntry?
    @State private var deleting: TerminologyEntry?
    @State private var showsImport = false
    @State private var showsExport = false
    @State private var exportedDocument = GlossaryFile()
    @State private var fileMessage = ""

    var body: some View {
        GeometryReader { proxy in
            content
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        .navigationTitle("专属词库")
        .sheet(item: $editing) { entry in
            VocabularyEditorView(entry: entry) { updated in
                if appState.saveTerminologyEntry(updated) { editing = nil }
            }
        }
        .alert("删除词条？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { entry in
            Button("删除", role: .destructive) { _ = appState.deleteTerminologyEntry(entry.id) }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text("“\(entry.canonicalName)”将从专属词库中移除。")
        }
        .fileImporter(isPresented: $showsImport, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let accessible = url.startAccessingSecurityScopedResource()
                defer { if accessible { url.stopAccessingSecurityScopedResource() } }
                fileMessage = ""
                appState.importGlossary(try Data(contentsOf: url))
            } catch {
                fileMessage = "读取 JSON 失败：\(error.localizedDescription)"
            }
        }
        .fileExporter(isPresented: $showsExport, document: exportedDocument, contentType: .json, defaultFilename: "会小纪专属词库") { result in
            switch result {
            case .success: fileMessage = "已导出专属词库。"
            case let .failure(error): fileMessage = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if filteredEntries.isEmpty {
                ContentUnavailableView(
                    search.isEmpty ? "暂无词条" : "未找到匹配的词条",
                    systemImage: "character.book.closed",
                    description: Text(search.isEmpty ? "可新增词条或导入 JSON。" : "可搜索标准写法、别名或常见易错词。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredEntries) { entry in
                            row(entry)
                                .padding(.vertical, 6)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
                }
                .frame(minHeight: 0, maxHeight: .infinity)
            }

            let message = fileMessage.isEmpty ? appState.libraryStatusMessage : fileMessage
            if !message.isEmpty {
                Divider()
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack { summary; Spacer(minLength: 18); fileActions }
                VStack(alignment: .leading, spacing: 10) { summary; fileActions }
            }
            Toggle("转写时启用热词提示", isOn: Binding(
                get: { appState.asrHotwordsEnabled }, set: { appState.setASRHotwordsEnabled($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!appState.isPersistenceAvailable)
            Text("建议先转写，再点「一键纠错」，让 AI 结合上下文和专属词库判断。开启热词后，转写会带上精选词，静音段会自动跳过热词。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if exceedsHotwordBudget {
                Label("已达到热词字符上限，部分勾选词暂不会发送。", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { filters; searchField.frame(minWidth: 170, idealWidth: 210, maxWidth: 270) }
                VStack(alignment: .leading, spacing: 8) { filters; searchField }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("专属词库").font(AppTypography.settingsTitle)
            Text("共 \(appState.terminologyEntries.count) 条 · 已选 \(activeHotwords.count) 个热词 · \(appState.selectedASRHotwordPrompt.unicodeScalars.count) / \(appState.asrHotwordLimit) 字符")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var fileActions: some View {
        HStack(spacing: 8) {
            Button("导入 JSON") { showsImport = true }
            Button("导出 JSON") {
                do {
                    exportedDocument = GlossaryFile(data: try GlossaryDocument.encode(appState.terminologyEntries))
                    showsExport = true
                } catch {
                    fileMessage = "导出失败：\(error.localizedDescription)"
                }
            }
            Button {
                fileMessage = ""
                editing = TerminologyEntry(id: UUID().uuidString, canonicalName: "",
                                           category: category.isEmpty ? GlossaryCategory.terms.rawValue : category)
            } label: {
                Label("新增词条", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .fixedSize(horizontal: true, vertical: false)
        .disabled(!appState.isPersistenceAvailable)
    }

    private var filters: some View {
        Picker("分类", selection: $category) {
            Text("全部").tag("")
            ForEach(GlossaryCategory.allCases) { value in Text(value.label).tag(value.rawValue) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
    }

    private var searchField: some View {
        TextField("搜索标准写法、别名或易错词", text: $search)
            .textFieldStyle(.roundedBorder)
    }

    private func row(_ entry: TerminologyEntry) -> some View {
        let classification = GlossaryCategory(storedValue: entry.category)
        let inPrompt = appState.selectedASRHotwordPrompt.split(separator: "、").contains {
            $0.caseInsensitiveCompare(entry.canonicalName) == .orderedSame
        }
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(entry.canonicalName).font(.body.weight(.semibold))
                    Text(classification.label)
                        .font(.caption)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(classification.tint.opacity(0.16), in: Capsule())
                }
                if !entry.aliases.isEmpty {
                    Text("别名  \(entry.aliases.joined(separator: "、"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !entry.misheardHints.isEmpty {
                    Text("易错词  \(entry.misheardHints.joined(separator: "、"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("转写热词", isOn: editToggle(entry, \.asrHotword))
                .toggleStyle(.checkbox)
                .help(entry.isActive && entry.asrHotword && !inPrompt ? "此词未进入当前字符预算。" : "加入精选转写热词")
            Toggle("启用", isOn: editToggle(entry, \.isActive))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .fixedSize()
            Button { fileMessage = ""; editing = entry } label: { Image(systemName: "pencil") }
                .help("编辑").accessibilityLabel("编辑 \(entry.canonicalName)")
            Button(role: .destructive) { fileMessage = ""; deleting = entry } label: { Image(systemName: "trash") }
                .help("删除").accessibilityLabel("删除 \(entry.canonicalName)")
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 5)
    }

    private func editToggle(_ entry: TerminologyEntry, _ key: WritableKeyPath<TerminologyEntry, Bool>) -> Binding<Bool> {
        Binding(get: { entry[keyPath: key] }, set: {
            var updated = entry
            updated[keyPath: key] = $0
            fileMessage = ""
            _ = appState.saveTerminologyEntry(updated)
        })
    }

    private var activeHotwords: [TerminologyEntry] { appState.terminologyEntries.filter { $0.isActive && $0.asrHotword } }

    private var exceedsHotwordBudget: Bool {
        activeHotwords.map(\.canonicalName).joined(separator: "、").unicodeScalars.count > appState.asrHotwordLimit
    }

    private var filteredEntries: [TerminologyEntry] {
        let filter = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.terminologyEntries.filter { entry in
            (category.isEmpty || GlossaryCategory(storedValue: entry.category).rawValue == category)
            && (filter.isEmpty || ([entry.canonicalName] + entry.aliases + entry.misheardHints).contains {
                $0.localizedCaseInsensitiveContains(filter)
            })
        }
    }
}

private struct VocabularyEditorView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TerminologyEntry
    @State private var aliasesText: String
    @State private var hintsText: String
    @State private var attemptedSave = false
    private let title: String
    private let onSave: (TerminologyEntry) -> Void

    init(entry: TerminologyEntry, onSave: @escaping (TerminologyEntry) -> Void) {
        var normalized = entry
        normalized.category = GlossaryCategory(storedValue: entry.category).rawValue
        _draft = State(initialValue: normalized)
        _aliasesText = State(initialValue: entry.aliases.joined(separator: "、"))
        _hintsText = State(initialValue: entry.misheardHints.joined(separator: "、"))
        title = entry.canonicalName.isEmpty ? "新增词条" : "编辑词条"
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.title2.weight(.semibold)).padding(18)
            Form {
                Section("标准写法") {
                    TextField("标准写法", text: $draft.canonicalName)
                    Picker("所属分类", selection: $draft.category) {
                        ForEach(GlossaryCategory.allCases) { item in Text(item.label).tag(item.rawValue) }
                    }
                    Toggle("启用词条", isOn: $draft.isActive)
                    Toggle("加入转写热词", isOn: $draft.asrHotword)
                }
                Section("别名和易错词") {
                    TextField("确定别名", text: $aliasesText, prompt: Text("用逗号或顿号分隔"))
                    TextField("常见同音错写", text: $hintsText, prompt: Text("用逗号或顿号分隔"))
                    Text("同音错写只在一键纠错时由 AI 按上下文判断。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("备注") {
                    TextField("备注", text: $draft.notes, axis: .vertical).lineLimit(2...4)
                }
            }
            .formStyle(.grouped)
            if attemptedSave {
                Text(appState.libraryStatusMessage)
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    attemptedSave = true
                    draft.aliases = Self.parse(aliasesText)
                    draft.misheardHints = Self.parse(hintsText)
                    onSave(draft)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(18)
        }
        .frame(width: 510, height: 500)
    }

    private static func parse(_ value: String) -> [String] {
        value.components(separatedBy: CharacterSet(charactersIn: "、,，;；\n"))
    }
}

private extension GlossaryCategory {
    var tint: Color {
        switch self {
        case .people: .indigo
        case .projects: .blue
        case .terms: .gray
        case .products: .purple
        case .devices: .teal
        case .locations: .green
        case .customers: .orange
        }
    }
}

private struct GlossaryFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data

    init(data: Data = Data()) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
