import AItingjiCore
import Testing

@Test
func transcriptDisplayGroupingMergesConsecutiveSegmentsFromSameSpeaker() {
    let segments = [
        TranscriptSegment(id: "s1", meetingID: "m1", startMs: 0, endMs: 1_000, speakerLabel: "张三", rawText: "第一句"),
        TranscriptSegment(id: "s2", meetingID: "m1", startMs: 1_000, endMs: 2_000, speakerLabel: "张三", rawText: "第二句")
    ]

    let groups = TranscriptDisplayGrouper.group(segments)

    #expect(groups.count == 1)
    #expect(groups[0].speakerLabel == "张三")
    #expect(groups[0].startMs == 0)
    #expect(groups[0].endMs == 2_000)
    #expect(groups[0].text == "第一句 第二句")
    #expect(groups[0].segments.map(\.id) == ["s1", "s2"])
}

@Test
func transcriptDisplayGroupingSplitsWhenSpeakerChanges() {
    let segments = [
        TranscriptSegment(id: "s1", meetingID: "m1", startMs: 0, endMs: 1_000, speakerLabel: "张三", rawText: "第一句"),
        TranscriptSegment(id: "s2", meetingID: "m1", startMs: 1_000, endMs: 2_000, speakerLabel: "李四", rawText: "第二句"),
        TranscriptSegment(id: "s3", meetingID: "m1", startMs: 2_000, endMs: 3_000, speakerLabel: "李四", finalText: "第三句")
    ]

    let groups = TranscriptDisplayGrouper.group(segments)

    #expect(groups.count == 2)
    #expect(groups[0].speakerLabel == "张三")
    #expect(groups[0].text == "第一句")
    #expect(groups[1].speakerLabel == "李四")
    #expect(groups[1].startMs == 1_000)
    #expect(groups[1].endMs == 3_000)
    #expect(groups[1].text == "第二句 第三句")
}

@Test
func transcriptDisplayGroupingKeepsLongUnassignedMeetingsReadableWithoutLosingSentences() {
    let segments = (0..<1_000).map { index in
        TranscriptSegment(id: "s\(index)", meetingID: "m", startMs: index * 10_000,
                          endMs: (index + 1) * 10_000, speakerLabel: "未分配发言人",
                          rawText: String(repeating: "会议记录", count: 20))
    }
    let groups = TranscriptDisplayGrouper.group(segments.reversed())
    #expect(groups.count > 100)
    #expect(groups.allSatisfy { $0.text.count < 650 })
    #expect(groups.flatMap(\.segments) == segments)
}

@Test
func transcriptDisplayGroupingSeparatesDistantSentencesFromSameSpeaker() {
    let segments = [
        TranscriptSegment(id: "a", meetingID: "m", startMs: 0, endMs: 1_000, speakerLabel: "张三", rawText: "暂停前"),
        TranscriptSegment(id: "b", meetingID: "m", startMs: 60_000, endMs: 61_000, speakerLabel: "张三", rawText: "恢复后")
    ]
    #expect(TranscriptDisplayGrouper.group(segments).count == 2)
}

@Test
func transcriptDisplayGroupingPreservesIdentityWhileAppendingAndEditing() {
    let first = TranscriptSegment(id: "a", meetingID: "m", startMs: 0, endMs: 1_000, speakerLabel: "张三", rawText: "第一句")
    var second = TranscriptSegment(id: "b", meetingID: "m", startMs: 1_000, endMs: 2_000, speakerLabel: "张三", rawText: "原文")
    let originalID = TranscriptDisplayGrouper.group([first])[0].id
    second.finalText = "人工修正"; second.isManual = true
    let updated = TranscriptDisplayGrouper.group([first, second])[0]
    #expect(updated.id == originalID)
    #expect(updated.text == "第一句 人工修正")
    #expect(updated.isManual)
}
