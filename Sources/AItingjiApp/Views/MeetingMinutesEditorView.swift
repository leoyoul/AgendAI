import AItingjiCore
import SwiftUI

struct MeetingMinutesEditorView: View {
  @Environment(AppState.self) private var appState
  let original: MeetingMinutesDocument
  let onClose: () -> Void
  @State private var draft: MeetingMinutesDocument
  @State private var topics: [MeetingMinutesMainTopic]
  @State private var error: String?
  @State private var confirmsDiscard = false

  init(document: MeetingMinutesDocument, onClose: @escaping () -> Void) {
    original = document
    self.onClose = onClose
    _draft = State(initialValue: document)
    _topics = State(initialValue: document.mainTopics ?? [])
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("编辑会议纪要").font(.title2.bold())
        Spacer()
        Button("取消") {
          if hasChanges { confirmsDiscard = true } else { onClose() }
        }
        .keyboardShortcut(.cancelAction)
        Button("保存") { save() }
          .appPrimaryAction()
          .keyboardShortcut("s", modifiers: .command)
          .disabled(!hasChanges)
      }
      .padding(20)
      Divider()
      if let error {
        Label(error, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.red).textSelection(.enabled).padding(16)
      }
      Form {
        Section("会议概览") {
          TextField("纪要标题", text: $draft.title)
          TextField("会议名称", text: $draft.meetingName)
          TextField("日期", text: $draft.meetingDate)
          TextField("时间", text: $draft.meetingTime)
          TextField("时长", text: $draft.duration)
          TextField("参会人员", text: listBinding(\.participants))
          TextField("会议类型", text: optionalBinding(\.meetingType))
        }
        Section("摘要与背景") {
          editor("会议摘要", text: $draft.summary)
          editor("背景与目的", text: optionalBinding(\.backgroundAndPurpose))
          editor("需要解决的问题", text: optionalBinding(\.expectedProblem))
        }
        Section("议程与讨论") {
          ForEach(topics.indices, id: \.self) { index in
            VStack(alignment: .leading, spacing: 8) {
              TextField("议题", text: $topics[index].topic)
              editor("讨论内容", text: $topics[index].details)
              TextField("讨论过程", text: topicBinding(index, \.discussionProcess), axis: .vertical)
              TextField("形成结果", text: topicBinding(index, \.outcome), axis: .vertical)
            }
          }
          Button("新增议题") { topics.append(MeetingMinutesMainTopic(topic: "", details: "")) }
        }
        Section("会议结论") {
          ForEach(draft.conclusions.indices, id: \.self) { index in
            TextField("主题", text: $draft.conclusions[index].topic)
            editor("结论", text: $draft.conclusions[index].conclusion)
          }
          Button("新增结论") {
            draft.conclusions.append(MeetingMinutesConclusion(topic: "", conclusion: ""))
          }
        }
        Section("未决事项") {
          ForEach(draft.risks.indices, id: \.self) { index in
            TextField("事项", text: $draft.risks[index].risk, axis: .vertical)
            TextField("影响", text: $draft.risks[index].impact, axis: .vertical)
            TextField("处理要求", text: $draft.risks[index].mitigation, axis: .vertical)
          }
          Button("新增未决事项") {
            draft.risks.append(MeetingMinutesRisk(risk: "", impact: "", mitigation: ""))
          }
        }
        Section("时间节点与归档") {
          ForEach(draft.milestones.indices, id: \.self) { index in
            TextField("时间", text: $draft.milestones[index].date)
            TextField("目标", text: $draft.milestones[index].target)
          }
          Button("新增时间节点") {
            draft.milestones.append(MeetingMinutesMilestone(date: "", target: ""))
          }
          TextField("归档资料", text: listBinding(\.archiveItems), axis: .vertical)
          TextField("说明", text: $draft.sensitiveNote, axis: .vertical)
        }
        Text("待办事项在纪要中的“已确定待办”区域单独编辑。")
          .font(.caption).foregroundStyle(.secondary)
      }
      .formStyle(.grouped)
    }
    .frame(width: 760, height: 660)
    .interactiveDismissDisabled(hasChanges)
    .confirmationDialog("放弃未保存的修改？", isPresented: $confirmsDiscard) {
      Button("放弃修改", role: .destructive, action: onClose)
      Button("继续编辑", role: .cancel) {}
    }
  }

  private var hasChanges: Bool { draft != original || topics != (original.mainTopics ?? []) }

  private func editor(_ title: String, text: Binding<String>) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).foregroundStyle(.secondary)
      TextEditor(text: text).font(.body).frame(minHeight: 90)
        .padding(6).background(.background, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
        .accessibilityLabel(title)
    }
  }

  private func optionalBinding(_ path: WritableKeyPath<MeetingMinutesDocument, String?>) -> Binding<
    String
  > {
    Binding(get: { draft[keyPath: path] ?? "" }, set: { draft[keyPath: path] = $0 })
  }

  private func listBinding(_ path: WritableKeyPath<MeetingMinutesDocument, [String]>) -> Binding<
    String
  > {
    Binding(
      get: { draft[keyPath: path].joined(separator: "、") },
      set: {
        draft[keyPath: path] = $0.components(separatedBy: CharacterSet(charactersIn: "、，,\n"))
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
      })
  }

  private func topicBinding(_ index: Int, _ path: WritableKeyPath<MeetingMinutesMainTopic, String?>)
    -> Binding<String>
  {
    Binding(get: { topics[index][keyPath: path] ?? "" }, set: { topics[index][keyPath: path] = $0 })
  }

  private func save() {
    var document = draft
    if document.participants != original.participants { document.participantDetails = nil }
    document.mainTopics = topics.filter { !$0.topic.isEmpty || !$0.details.isEmpty }
    document.conclusions.removeAll { $0.topic.isEmpty && $0.conclusion.isEmpty }
    document.risks.removeAll { $0.risk.isEmpty && $0.impact.isEmpty && $0.mitigation.isEmpty }
    document.milestones.removeAll { $0.date.isEmpty && $0.target.isEmpty }
    do {
      try appState.saveMeetingMinutesDocument(expected: original, edited: document)
      onClose()
    } catch { self.error = error.localizedDescription }
  }
}
