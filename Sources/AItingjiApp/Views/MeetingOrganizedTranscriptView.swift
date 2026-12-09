import AItingjiCore
import SwiftUI

struct MeetingOrganizedTranscriptView: View {
    @Environment(AppState.self) private var appState
    @State private var showsChanges = false
    let meeting: Meeting
    let onOpenTranscript: () -> Void
    let onOpenMinutes: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let progress = appState.selectedCorrectionProgress {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(progress)
                    Spacer()
                    Button("取消") { appState.cancelSelectedTranscriptCorrection() }
                }
            } else if let version = appState.selectedTranscriptCorrection, let markdown = version.markdown {
                ViewThatFits(in: .horizontal) {
                    HStack { organizeButton("重新整理"); Spacer(); actions(version, markdown: markdown) }
                    VStack(alignment: .leading, spacing: 8) {
                        organizeButton("重新整理")
                        HStack { actions(version, markdown: markdown) }
                    }
                }
            }

            if appState.selectedOrganizationIsStale {
                Label("原始转写已更新，建议点击重新整理。", systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(.orange)
            }
            if let message = appState.selectedCorrectionMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }

            if let markdown = appState.selectedOrganizedMarkdown {
                OrganizedMarkdownBody(markdown: markdown)
            } else if appState.selectedCorrectionProgress == nil {
                ContentUnavailableView {
                    Label(appState.selectedSegments.isEmpty ? "先获取转写记录" : "整理成易读的会议实录", systemImage: "text.alignleft")
                } description: {
                    Text(appState.selectedCorrectionBlocker ??
                         "结合 \(appState.terminologyEntries.filter(\.isActive).count) 条专属词库校对术语，按话题分段并添加小标题。会议笔记在生成纪要时使用。")
                } actions: {
                    if appState.selectedSegments.isEmpty {
                        Button("前往转写记录", action: onOpenTranscript)
                    } else {
                        organizeButton(appState.selectedOrganizationIsStale ? "重新整理" : "一键整理（纠错+排版）")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            }
        }
        .panelStyle()
        .sheet(isPresented: $showsChanges) {
            if let version = appState.selectedTranscriptCorrection {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("修改明细（\(version.changes.count) 处）").font(.headline)
                        Spacer()
                        Button("完成") { showsChanges = false }.keyboardShortcut(.cancelAction)
                    }
                    if version.changes.isEmpty {
                        Text("这次整理无需修正词句。").foregroundStyle(.secondary)
                    } else {
                        List(Array(version.changes.enumerated()), id: \.offset) { _, change in
                            HStack {
                                Text(change.from).foregroundStyle(.secondary)
                                Image(systemName: "arrow.right").accessibilityHidden(true)
                                Text(change.to).fontWeight(.medium)
                            }
                            .textSelection(.enabled)
                        }
                    }
                }
                .padding(20)
                .frame(width: 520, height: 400)
            }
        }
    }

    private func organizeButton(_ title: String) -> some View {
        Button(title) { appState.startSelectedTranscriptCorrection() }
            .appPrimaryAction()
            .disabled(appState.selectedCorrectionBlocker != nil)
    }

    private func actions(_ version: TranscriptCorrectionVersion, markdown: String) -> some View {
        Group {
            Button("修改明细（\(version.changes.count)处）") { showsChanges = true }
            Button("复制整理稿") { MeetingTranscriptExport.copy(markdown) }
            Button("导出 .md") { MeetingTranscriptExport.save(markdown, name: "\(meeting.title)-整理内容") }
            Button("前往生成纪要 →", action: onOpenMinutes)
        }
        .controlSize(.small)
    }
}

private struct OrganizedMarkdownBody: View {
    let markdown: String

    var body: some View {
        let blocks = markdown.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        LazyVStack(alignment: .leading, spacing: 15) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                if block.hasPrefix("### ") {
                    Text(String(block.dropFirst(4)))
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 8)
                } else {
                    ForEach(Array(block.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                        if line.hasPrefix("- ") {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("•").accessibilityHidden(true)
                                inlineText(String(line.dropFirst(2)))
                            }
                            .padding(.leading, 14)
                        } else {
                            inlineText(line)
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: 780, alignment: .leading)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func inlineText(_ line: String) -> some View {
        let formatted = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return Text(formatted ?? AttributedString(line)).font(.system(size: 15)).lineSpacing(6)
    }
}
