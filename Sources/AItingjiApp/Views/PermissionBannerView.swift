import AItingjiCore
import SwiftUI

struct PermissionBannerView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let guidance = appState.permissionGuidance()
        Group {
            if guidance.canStartCapture {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .foregroundStyle(.green)
                    Text(guidance.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("刷新") {
                        appState.refreshPermissionStatus()
                    }
                    .buttonStyle(.borderless)
                    .help("刷新录音权限状态")
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
            } else {
                permissionWarning
            }
        }
        .onAppear {
            appState.refreshPermissionStatus()
        }
    }

    private var permissionWarning: some View {
        let guidance = appState.permissionGuidance()
        let requirement = guidance.requirement
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield")
                .font(.title2)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("权限状态")
                        .font(.headline)
                    Spacer()
                    Button("刷新") {
                        appState.refreshPermissionStatus()
                    }
                    .buttonStyle(.borderless)
                }

                HStack(spacing: 8) {
                    if requirement.requiresMicrophone {
                        PermissionStatusPill(title: "麦克风", status: appState.permissionSnapshot.microphone)
                    }
                    if requirement.requiresScreenRecording {
                        PermissionStatusPill(title: "屏幕录制", status: appState.permissionSnapshot.screenRecording)
                    }
                }

                Text(guidance.summary)
                    .font(.subheadline)
                    .foregroundStyle(.primary)

                if requirement.requiresScreenRecording, appState.permissionSnapshot.screenRecording == .unknown {
                    Text("尚未取得屏幕录制授权；系统未提供“未决定”与“已拒绝”的独立查询结果，可请求授权或到系统设置核对。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(guidance.actions, id: \.self) { action in
                    Text(action)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !guidance.canStartCapture {
                    HStack(spacing: 10) {
                        if requirement.requiresMicrophone, guidance.missingPermissions.contains(.microphone) {
                            if appState.permissionSnapshot.microphone == .notDetermined {
                                Button("请求麦克风权限") {
                                    appState.requestMicrophonePermission()
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button("打开系统设置 -> 麦克风") {
                                    appState.openPermissionSettings(for: .microphone)
                                }
                            }
                        }

                        if requirement.requiresScreenRecording, guidance.missingPermissions.contains(.screenRecording) {
                            Button("请求屏幕录制权限") {
                                appState.requestScreenRecordingPermission()
                            }
                            .buttonStyle(.borderedProminent)

                            Button("打开系统设置 -> 屏幕录制") {
                                appState.openPermissionSettings(for: .screenRecording)
                            }
                        }
                    }
                }
            }
        }
        .padding()
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct PermissionStatusPill: View {
    let title: String
    let status: CapturePermissionStatus

    var body: some View {
        Text("\(title)：\(status.displayName)")
            .font(.caption.bold())
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(status.tint.opacity(0.14), in: Capsule())
            .foregroundStyle(.primary)
    }
}

private extension CapturePermissionStatus {
    var displayName: String {
        switch self {
        case .authorized:
            return "已授权"
        case .denied:
            return "未授权"
        case .notDetermined:
            return "未询问"
        case .unknown:
            return "尚未确认"
        }
    }

    var tint: Color {
        switch self {
        case .authorized:
            return .green
        case .denied:
            return .red
        case .notDetermined:
            return .orange
        case .unknown:
            return .secondary
        }
    }
}
