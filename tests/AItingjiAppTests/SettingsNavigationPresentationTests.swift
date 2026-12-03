import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@Suite("Settings navigation presentation")
struct SettingsNavigationPresentationTests {
    @Test("main sidebar keeps only calendar and settings categories are separate")
    func sidebarDestinations() {
        #expect(WorkspaceDestination.sidebarDestinations == [.calendar])
        #expect(WorkspaceDestination.settingsDestinations == [
            .models, .vocabulary, .people, .archive, .debugLog
        ])
        #expect(Set(WorkspaceDestination.settingsDestinations).count == 5)
    }

    @Test("opening model settings from a meeting preserves the meeting return destination")
    func modelSettingsReturnToMeeting() {
        var navigation = MeetingWorkspaceNavigation(displayedWeekDate: Date(timeIntervalSince1970: 0))
        navigation.openMeeting("meeting-1")
        navigation.enterSettings()
        #expect(navigation.destination == .settings)
        #expect(navigation.settingsReturnDestination == .meeting("meeting-1"))
        navigation.leaveSettings()
        #expect(navigation.detailMeetingID == "meeting-1")
    }
}
