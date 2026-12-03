import AItingjiCore
import AppKit
import Carbon
import SwiftUI

@MainActor
final class RecordingHotkeyController {
  private var hotkey: EventHotKeyRef?
  private var handler: EventHandlerRef?
  var onToggle: (() -> Void)?

  func register() -> String {
    unregister()
    var event = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let installed = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, _, context in
        guard let context else { return OSStatus(eventNotHandledErr) }
        let controller = Unmanaged<RecordingHotkeyController>.fromOpaque(context)
          .takeUnretainedValue()
        MainActor.assumeIsolated { controller.onToggle?() }
        return noErr
      }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
    guard installed == noErr else { return "快捷键监听未启用（\(installed)），可通过菜单栏控制录音。" }
    let status = RegisterEventHotKey(
      UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey), EventHotKeyID(signature: 0x484A_5243, id: 1),
      GetApplicationEventTarget(), 0, &hotkey)
    guard status == noErr else {
      unregister()
      return "⌥⌘R 无法注册，可能已被占用（\(status)）。可通过菜单栏控制录音，或释放快捷键后重试。"
    }
    return "⌥⌘R：全局开始或停止录音。"
  }

  func unregister() {
    if let hotkey { UnregisterEventHotKey(hotkey) }
    if let handler { RemoveEventHandler(handler) }
    hotkey = nil
    handler = nil
  }
}

@MainActor
final class RecordingAppDelegate: NSObject, NSApplicationDelegate {
  private weak var state: AppState?
  private let hotkey = RecordingHotkeyController()

  func configure(state: AppState) {
    guard self.state == nil else { return }
    self.state = state
    hotkey.onToggle = { [weak state] in state?.toggleGlobalRecording() }
    state.recordingShortcutMessage = hotkey.register()
    state.retryRecordingShortcut = { [weak self, weak state] in
      guard let self else { return }
      state?.recordingShortcutMessage = self.hotkey.register()
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let state, state.hasActiveRecording || state.isCaptureTransitioning else {
      return .terminateNow
    }
    let alert = NSAlert()
    alert.messageText = "停止录音并退出会小纪？"
    alert.informativeText = "录音保存后再退出。转写中未完成的片段会保留；退出后不继续采集声音。"
    alert.addButton(withTitle: "停止并退出")
    alert.addButton(withTitle: "继续录音")
    guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
    Task { @MainActor in
      await state.stopRecordingForApplicationExit()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  func applicationWillTerminate(_ notification: Notification) { hotkey.unregister() }
}

struct RecordingMenuView: View {
  @Environment(AppState.self) private var state
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    if let title = state.activeRecordingTitle {
      Text(String(title.prefix(26)))
      Text(state.recordingStartupState == .paused ? "录音已暂停" : "正在录音")
      if state.recordingStartupState == .paused {
        Button("继续录音") { state.resumeRecordingPreview() }
      } else if state.recordingStartupState == .recording {
        Button("暂停录音") { state.pauseRecordingPreview() }
      }
      Button("停止并保存") { state.stopRecordingPreview() }
        .disabled(state.isCaptureTransitioning)
    } else {
      Button("开始录音（⌥⌘R）") { state.toggleGlobalRecording() }
        .disabled(!state.isPersistenceAvailable || state.isCaptureTransitioning)
    }
    if let error = state.recordingStartupError {
      Text(String(error.prefix(80)))
    }
    Divider()
    Button("打开会小纪") {
      openWindow(id: "main")
      state.requestedMeetingID = state.activeRecordingID
    }
    Button("退出会小纪") { NSApplication.shared.terminate(nil) }
  }
}
