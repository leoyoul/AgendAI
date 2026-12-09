import AItingjiCore
import SwiftUI

struct MeetingWorkspaceView: View {
  @Environment(AppState.self) private var appState
  @Binding var navigation: MeetingWorkspaceNavigation
  let onSelectMeeting: (Meeting.ID) -> Void
  let onOpenModelSettings: () -> Void

  var body: some View {
    if let meetingID = navigation.detailMeetingID,
      let meeting = appState.meetings.first(where: { $0.id == meetingID })
    {
      MeetingDetailView(
        meeting: meeting, onOpenMeeting: onSelectMeeting, onOpenModelSettings: onOpenModelSettings
      )
      .id(meeting.id)
      .toolbar {
        ToolbarItem(placement: .navigation) {
          Button {
            navigation.returnToCalendar()
          } label: {
            Label("返回会议列表", systemImage: "chevron.left")
          }
        }
      }
    } else {
      MeetingLibraryView(onSelectMeeting: onSelectMeeting, onOpenModelSettings: onOpenModelSettings)
    }
  }
}

private struct MeetingLibraryView: View {
  @Environment(AppState.self) private var appState
  let onSelectMeeting: (Meeting.ID) -> Void
  let onOpenModelSettings: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      HStack {
        VStack(alignment: .leading, spacing: 6) {
          Text("会议").font(AppTypography.pageTitle)
          Text("录音、转写、笔记与纪要").foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          if let id = appState.createMeeting() { onSelectMeeting(id) }
        } label: {
          Label("新建会议", systemImage: "plus")
        }
        .appPrimaryAction()
        .disabled(!appState.isPersistenceAvailable)
      }
      if !appState.hasEnabledMeetingMinutesModel {
        HStack {
          Label("配置本地模型后即可整理会议纪要。", systemImage: "server.rack")
          Spacer()
          Button("配置模型", action: onOpenModelSettings)
        }
        .font(.callout)
      }
      if appState.unarchivedMeetingCount == 0 {
        ContentUnavailableView(
          "开始记录第一场会议", systemImage: "waveform", description: Text("新建会议后开始录音，或导入已有录音。")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List {
          ForEach(appState.visibleMeetings) { meeting in
            Button {
              onSelectMeeting(meeting.id)
            } label: {
              HStack(spacing: 14) {
                Image(
                  systemName: appState.isMeetingRecording(meeting.id) ? "record.circle" : "doc.text"
                )
                .foregroundStyle(
                  appState.isMeetingRecording(meeting.id) ? Color.red : Color.secondary)
                VStack(alignment: .leading, spacing: 5) {
                  Text(meeting.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                  Text(
                    (meeting.startedAt ?? meeting.createdAt).formatted(
                      .dateTime.year().month().day().hour().minute())
                  )
                  .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                MeetingStatusBadge(status: meeting.status)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
              }
              .padding(.vertical, 10)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
          if appState.visibleMeetings.count < appState.unarchivedMeetingCount {
            Button("加载更多") { appState.loadMoreMeetings() }
          }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
      }
    }
    .padding(28)
    .navigationTitle("会议")
  }
}
