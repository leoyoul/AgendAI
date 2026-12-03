import AItingjiCore
import AppKit
import SwiftUI

enum AppDataRemovalError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): message }
    }
}

struct AppDataManagementView: View {
  @Environment(AppState.self) private var state
  @State private var showsUninstall = false
  @State private var includesData = false
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("会议、录音、笔记和模型配置保存在这台 Mac 上。")
      Button("打开资料位置") {
        NSWorkspace.shared.selectFile(
          nil, inFileViewerRootedAtPath: ApplicationDataDirectory.rootURL.path)
      }
      Text("卸载时可以保留资料，重新安装后继续使用；也可以将资料一并移入废纸篓。")
        .font(.caption).foregroundStyle(.secondary)
      Button("卸载会小纪…", role: .destructive) {
        includesData = false
        showsUninstall = true
      }
      .disabled(state.hasActiveMeetingWork)
      if state.hasActiveMeetingWork {
        Text("请先完成录音、导入和纪要整理，再卸载应用。")
          .font(.caption).foregroundStyle(.secondary)
      }
      if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
    }
    .sheet(isPresented: $showsUninstall) {
      VStack(alignment: .leading, spacing: 18) {
        Text("卸载会小纪").font(.title2.bold())
        Picker("会议资料", selection: $includesData) {
          Text("保留会议、录音和配置").tag(false)
          Text("将会议资料也移入废纸篓").tag(true)
        }
        .pickerStyle(.radioGroup)
        Text(includesData ? "应用及本机资料会移入废纸篓，不清空废纸篓。已导出到其他位置的文件会保留。" : "只把当前应用移入废纸篓。会议资料和配置保持原位置。")
          .font(.callout).foregroundStyle(.secondary)
        HStack {
          Spacer()
          Button("取消") { showsUninstall = false }.keyboardShortcut(.cancelAction)
          Button("移入废纸篓并退出", role: .destructive) {
            do { try state.uninstallApplication(includingData: includesData) } catch {
              self.error = error.localizedDescription
              showsUninstall = false
            }
          }
        }
      }
      .padding(24).frame(width: 500)
    }
  }
}
