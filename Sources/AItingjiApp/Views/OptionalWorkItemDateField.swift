import AItingjiCore
import SwiftUI

/// 空值只显示设置入口；打开选择器、浏览日期和取消均不写入任务。
struct OptionalWorkItemDateField: View {
    let title: String
    @Binding var date: Date?
    var suggestedDate: Date?
    @State private var showsDateSelection = false
    @State private var proposedDate = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if date != nil {
                    Button("清除") { date = nil }
                        .buttonStyle(.link)
                        .font(.caption2)
                        .accessibilityLabel("清除\(title)日期")
                }
            }
            if let selectedDate = date {
                DatePicker(title, selection: Binding(
                    get: { date ?? selectedDate },
                    set: { date = WorkItemDate.normalized($0) }
                ), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.field)
                .accessibilityLabel("\(title)日期")
            } else {
                Button {
                    proposedDate = WorkItemDate.normalized(suggestedDate ?? Date())
                    showsDateSelection = true
                } label: {
                    Label("设置日期", systemImage: "calendar.badge.plus")
                }
                .buttonStyle(.link)
                .accessibilityLabel("设置\(title)日期")
                .accessibilityValue("未设置")
                .popover(isPresented: $showsDateSelection) {
                    VStack(alignment: .leading, spacing: 12) {
                        DatePicker("选择\(title)日期", selection: $proposedDate, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                        HStack {
                            Button("取消") { showsDateSelection = false }
                            Spacer()
                            Button("设置日期") {
                                date = WorkItemDate.normalized(proposedDate)
                                showsDateSelection = false
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(16)
                    .frame(width: 300)
                }
            }
        }
    }
}
