import AItingjiCore
import SwiftUI

struct SettingsSidebarView: View {
    @Binding var selection: WorkspaceDestination
    let onReturn: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onReturn) {
                SidebarNavigationLabel(title: "返回应用", systemImage: "arrow.left")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .frame(height: AppLayoutMetrics.Sidebar.navigationRowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .padding(.horizontal, 8)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Text("设置")
                .font(AppTypography.brand)
                .padding(.horizontal, 22)
                .padding(.top, 12)
                .padding(.bottom, 12)

            List(selection: $selection) {
                Section("配置") {
                    ForEach([WorkspaceDestination.models]) { destination in
                        settingsRow(destination)
                    }
                }
                Section("会议资料") {
                    ForEach([WorkspaceDestination.archive]) { destination in
                        settingsRow(destination)
                    }
                }
                DisclosureGroup {
                    ForEach([WorkspaceDestination.people, .vocabulary, .debugLog]) { destination in
                        settingsRow(destination)
                    }
                } label: {
                    Text("高级设置")
                        .font(AppTypography.section)
                        .foregroundStyle(.secondary)
                }

            }
            .listStyle(.sidebar)
            .controlSize(.regular)
            .environment(\.defaultMinListRowHeight, AppLayoutMetrics.Sidebar.navigationRowHeight)
        }

    }

    private func settingsRow(_ destination: WorkspaceDestination) -> some View {
        Button {
            selection = destination
        } label: {
            SidebarNavigationLabel(title: destination.title, systemImage: destination.systemImage)
                .frame(height: AppLayoutMetrics.Sidebar.navigationRowHeight)
        }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == destination ? .isSelected : [])
            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
            .tag(destination)
    }
}
