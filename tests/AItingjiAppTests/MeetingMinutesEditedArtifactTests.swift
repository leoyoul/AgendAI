import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@Suite("Edited meeting minutes artifacts")
struct MeetingMinutesEditedArtifactTests {
    @Test("editing and reloading retains original note images and exports all task fields")
    func editingRetainsAppendix() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let generator = MeetingMinutesGenerator(storageDirectory: directory)
        let meeting = Meeting(id: "edit-appendix", title: "附件会议", status: .done, createdAt: Date())
        let note = MeetingNote(id: "note", meetingID: meeting.id, body: "保留原笔记")
        let image = MeetingNoteImage(id: "image", noteID: note.id, filename: "附件.png", mimeType: "image/png",
                                    originalData: Data([1, 2, 3]), sha256: String(repeating: "a", count: 64))
        let source = ModelSource(id: "mock", type: .agent, name: "mock", baseURL: "mock://minutes", selectedModel: "mock")
        let artifact = try await generator.generate(meeting: meeting, segments: [], source: source,
                                                   notes: [MeetingNoteContent(note: note, images: [image])])
        var document = artifact.document
        document.actions[0].action = "修改后的待办"
        document.actions[0].owners = ["李明"]
        document.actions[0].deliverable = "新的交付文件"
        document.actions[0].dependencies = ["审批后执行"]
        document.actions[0].acceptanceCriteria = "核对金额一致"
        document.actions[0].status = "待开始"
        document.actionsManuallyEdited = true
        let updated = generator.replacingDocument(document, in: artifact)
        for text in ["修改后的待办", "李明", "新的交付文件", "审批后执行", "核对金额一致", "待开始", "保留原笔记", "data:image/png;base64,AQID"] {
            #expect(updated.markdown.contains(text))
            #expect(updated.html.contains(text))
        }
        try generator.save(updated)
        #expect(try generator.load(meetingID: meeting.id) == updated)
    }

    @Test("regeneration preserves manual action list by default and resets only when explicitly requested")
    func regenerationProtection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let generator = MeetingMinutesGenerator(storageDirectory: directory)
        let meeting = Meeting(id: "manual-actions", title: "会议", status: .done, createdAt: Date())
        let source = ModelSource(id: "mock", type: .agent, name: "mock", baseURL: "mock://minutes", selectedModel: "mock")
        let original = try await generator.generate(meeting: meeting, segments: [], source: source)
        var document = original.document
        document.summary = "以前的摘要"
        document.actions = [MeetingMinutesAction(id: "manual-id", action: "人工确认任务", owners: ["李明"], deadline: "2026-10-20", status: "待开始")]
        document.actionsManuallyEdited = true
        try generator.save(generator.replacingDocument(document, in: original))
        let kept = try await generator.generate(meeting: meeting, segments: [], source: source)
        #expect(kept.document.actions == document.actions)
        #expect(kept.document.actionsManuallyEdited == true)
        #expect(kept.document.summary != "以前的摘要")
        let reset = try await generator.generate(meeting: meeting, segments: [], source: source, preserveManualActions: false)
        #expect(reset.document.actions != document.actions)
        #expect(reset.document.actionsManuallyEdited != true)
        #expect(reset.document.actions.allSatisfy { $0.id != nil })
        #expect(try generator.load(meetingID: meeting.id) == reset)
    }

    @Test("regeneration reuses identities through owner and date changes, including legacy fingerprints")
    func regenerationReusesIdentity() {
        let old = MeetingMinutesAction(id: "existing-id", action: "提供方案", owners: ["李明"], deadline: "待确认", evidence: "01:00-02:00")
        var regenerated = old
        regenerated.id = nil
        regenerated.owners = ["王明"]
        regenerated.deadline = "2026-10-20"
        let result = MeetingMinutesGenerator.reusingActionIdentities([regenerated], previous: [old])
        #expect(result[0].id == old.id)
        #expect(result[0].sourceKey(meetingID: "meeting") == old.sourceKey(meetingID: "meeting"))
        var legacy = old
        legacy.id = nil
        let migrated = MeetingMinutesGenerator.reusingActionIdentities([regenerated], previous: [legacy])
        #expect(migrated[0].id != nil)
        #expect(migrated[0].sourceKey(meetingID: "meeting") == legacy.sourceKey(meetingID: "meeting"))
        regenerated.action = "改写后的方案任务"
        let rewritten = MeetingMinutesGenerator.reusingActionIdentities([regenerated], previous: [old])
        #expect(rewritten[0].id == old.id)
        let unrelated = MeetingMinutesAction(action: "安排培训", owners: [], deadline: "待确认")
        let fresh = MeetingMinutesGenerator.reusingActionIdentities([unrelated], previous: [old])
        #expect(fresh[0].id != old.id)
    }

    @Test("older JSON decodes without editing metadata")
    func legacyMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let generator = MeetingMinutesGenerator(storageDirectory: directory)
        let meeting = Meeting(id: "legacy-edit", title: "旧会议", status: .done, createdAt: Date())
        let source = ModelSource(id: "mock", type: .agent, name: "mock", baseURL: "mock://minutes", selectedModel: "mock")
        let original = try await generator.generate(meeting: meeting, segments: [], source: source)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original.document)) as? [String: Any])
        object.removeValue(forKey: "actionsManuallyEdited")
        var actions = try #require(object["actions"] as? [[String: Any]])
        for index in actions.indices { actions[index].removeValue(forKey: "id") }
        object["actions"] = actions
        let decoded = try JSONDecoder().decode(MeetingMinutesDocument.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.actionsManuallyEdited == nil)
        #expect(decoded.actions.allSatisfy { $0.id == nil })
        #expect(decoded.actions.map(\.action) == original.document.actions.map(\.action))
    }
}
