import AItingjiCore
import SwiftUI
import AppKit

@main
struct AItingjiApp: App {
    @NSApplicationDelegateAdaptor(RecordingAppDelegate.self) private var appDelegate
    @State private var appState = AppState()
    @State private var updateCoordinator = AppUpdateCoordinator()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "AgendAI 会小纪", id: "main") {
            RootView(updateCoordinator: updateCoordinator)
                .environment(appState)
                .frame(minWidth: 980, minHeight: 680)
                .onAppear { appDelegate.configure(state: appState) }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        appState.refreshPermissionStatus()
                    }
                }
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(updateCoordinator.isChecking ? "正在检查更新…" : "检查更新…") {
                    updateCoordinator.checkForUpdatesManually(log: appState.recordUpdateLog)
                }
                .disabled(updateCoordinator.isChecking || updateCoordinator.installationPromptRequired || !updateCoordinator.updatesAreEnabled)
            }
        }
        MenuBarExtra {
            RecordingMenuView().environment(appState)
        } label: {
            Label(appState.hasActiveRecording ? "会小纪录音中" : "会小纪", systemImage: appState.hasActiveRecording ? "record.circle.fill" : "waveform")
        }
    }
}
