import AItingjiCore
import SwiftUI

struct WeekCalendarView: View {
    @Environment(AppState.self) private var appState
    let meetings: [Meeting]
    let activeMeetingID: Meeting.ID?
    @Binding var displayedWeekDate: Date
    let onSelectMeeting: (Meeting.ID) -> Void
    var onOpenWorkItemPool: () -> Void = {}

    @State private var editingWorkItem: WorkItem?
    @State private var todayScrollRequest = 0
    @State private var visibleWeekStartDate = Date()
    @State private var didSaveNewTask = false

    var body: some View {
        if activeMeetingID != nil {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                calendarContent(now: context.date)
            }
        } else {
            calendarContent(now: Date())
        }
    }

    private func calendarContent(now: Date) -> some View {
        let calendar = Calendar.current
        let quarter = MeetingCalendar.quarter(containing: displayedWeekDate, calendar: calendar)
        let calendarPeople = appState.workbenchCalendarPeople
        let scheduledMeetings = meetings.filter { meeting in
            MeetingCalendar.effectiveIntervals(
                for: meeting,
                now: now,
                isLive: meeting.id == activeMeetingID
            ).contains { $0.start < quarter.interval.end && $0.end > quarter.interval.start }
        }
        let visibleWorkItems = appState.calendarReadyWorkItems.filter { item in
            guard let start = item.plannedStartDate ?? item.plannedEndDate,
                  let end = item.plannedEndDate ?? item.plannedStartDate else { return false }
            return WorkItemDate.normalized(start, calendar: calendar) < quarter.interval.end
                && WorkItemDate.normalized(end, calendar: calendar) >= quarter.interval.start
        }

        return VStack(spacing: 0) {
            if didSaveNewTask {
                HStack {
                    Label("已保存到任务池", systemImage: "checkmark.circle.fill")
                    Button("打开任务池", action: onOpenWorkItemPool).buttonStyle(.link)
                    Spacer()
                    Button { didSaveNewTask = false } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(10)
                .background(.regularMaterial)
            }
            WeekCalendarToolbar(
                displayedQuarterDate: $displayedWeekDate,
                quarter: quarter,
                calendar: calendar,
                people: appState.people,
                visibleWeekStartDate: visibleWeekStartDate,
                laneMode: Binding(
                    get: { appState.workbenchLaneMode },
                    set: { appState.setWorkbenchLaneMode($0) }
                ),
                workItemFilter: Binding(
                    get: { appState.workItemFilter },
                    set: { appState.workItemFilter = $0 }
                ),
                onToday: {
                    displayedWeekDate = Date()
                    visibleWeekStartDate = Date()
                    todayScrollRequest &+= 1
                },
                onQuarterChange: { date in
                    visibleWeekStartDate = date
                    todayScrollRequest &+= 1
                },
                onCreateWorkItem: {
                    editingWorkItem = appState.makeManualWorkItemDraft()
                }
            )

            WeekTimelineGrid(
                quarter: quarter,
                meetings: scheduledMeetings,
                workItems: visibleWorkItems,
                people: appState.people,
                calendarPeople: calendarPeople,
                participantSnapshots: appState.workbenchMeetingParticipants,
                laneMode: appState.workbenchLaneMode,
                currentUserPersonID: appState.currentUserPersonID,
                visibleWeekStartDate: $visibleWeekStartDate,
                now: now,
                activeMeetingID: activeMeetingID,
                todayScrollRequest: todayScrollRequest,
                onSelectMeeting: onSelectMeeting,
                onSelectWorkItem: { editingWorkItem = $0 },
                onStatusChange: { item, status in
                    _ = appState.setWorkItemStatus(item.id, status: status)
                }
            )
            .background(AppSurface.content, in: RoundedRectangle(cornerRadius: AppSurface.cornerRadius))
            .clipShape(RoundedRectangle(cornerRadius: AppSurface.cornerRadius))
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 20)
        }
        .onChange(of: displayedWeekDate) { _, newDate in
            let targetQuarter = MeetingCalendar.quarter(containing: newDate, calendar: calendar)
            if !targetQuarter.dates.contains(where: { calendar.isDate($0, inSameDayAs: visibleWeekStartDate) }) {
                visibleWeekStartDate = targetQuarter.interval.start
            }
        }
        .popover(item: $editingWorkItem, arrowEdge: .top) { item in
            let isNew = !appState.workItems.contains(where: { $0.id == item.id })
            WorkItemEditorView(
                item: item,
                people: appState.people,
                isNew: isNew,
                onSave: { updated in
                    if appState.workItems.contains(where: { $0.id == updated.id }) {
                        return appState.updateWorkItem(updated) ? nil : appState.statusMessage
                    }
                    return appState.saveNewManualWorkItem(updated) == nil ? appState.statusMessage : nil
                },
                onDelete: {
                    _ = appState.deleteWorkItem(item.id)
                    editingWorkItem = nil
                },
                onOpenSourceMeeting: { meetingID in
                    editingWorkItem = nil
                    onSelectMeeting(meetingID)
                },
                onCancel: { editingWorkItem = nil },
                onDidSave: { if isNew { didSaveNewTask = true } }
            )
        }
    }
}
