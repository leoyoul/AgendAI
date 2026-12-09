import AppKit
import SwiftUI
import Testing
@testable import AItingjiApp

@Suite("Meeting minutes layout")
struct MeetingMinutesLayoutTests {
    @Test("short and long expanded agenda bodies start at the same inset", arguments: [CGFloat(420), 860])
    @MainActor
    func expandedAgendaBodiesAlign(width: CGFloat) throws {
        var item = MeetingMinutesPresentationModel.AgendaItem(
            id: "agenda", index: 1, topic: "讨论主题", timeRange: "00:00–01:00",
            question: "确认方案", process: "已讨论", viewpoints: [], outcome: "通过",
            status: "已确认", evidence: "会议记录"
        )
        let short = try leadingEdges(of: item, width: width)
        item.process = String(repeating: "会议进一步讨论实施范围和验收条件。", count: 8)
        let long = try leadingEdges(of: item, width: width)

        // The first two ink bands are the header and the shared discussion-question label.
        #expect(short.count >= 2)
        #expect(long.count >= 2)
        #expect(short.dropFirst().first == long.dropFirst().first)
        #expect((short.dropFirst().first ?? Int.max) <= 14)
    }

    @MainActor
    private func leadingEdges(of item: MeetingMinutesPresentationModel.AgendaItem, width: CGFloat) throws -> [Int] {
        let renderer = ImageRenderer(content: MeetingMinutesAgendaRow(item: item)
            .frame(width: width)
            .background(.white)
            .environment(\.colorScheme, .light))
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        var leadingEdges: [Int] = []
        var currentEdge: Int?
        for y in 0..<bitmap.pixelsHigh {
            let firstInk = (0..<bitmap.pixelsWide).first { x in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return min(color.redComponent, color.greenComponent, color.blueComponent) < 0.65
            }
            if let firstInk {
                currentEdge = min(currentEdge ?? firstInk, firstInk)
            } else if let edge = currentEdge {
                leadingEdges.append(edge)
                currentEdge = nil
                if leadingEdges.count == 2 { break }
            }
        }
        return leadingEdges
    }
}
