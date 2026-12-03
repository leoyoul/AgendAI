import AItingjiCore
import Foundation
import Testing
@testable import AItingjiApp

@MainActor
@Suite("DingTalk inbox integration")
struct DingTalkIntegrationTests {
    @Test("interactive login treats executable paths as a single shell argument")
    func loginPathEscaping() {
        #expect(DingTalkIntegration.loginScript(executablePath: "/Users/test/O'Brien/dws")
            == "#!/bin/zsh\nexec '/Users/test/O'\\''Brien/dws' auth login\n")
    }

    @Test("only verified sources may synchronize; refresh keeps local execution fields")
    func verificationAndLocalEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AppPersistenceStore(path: directory.appendingPathComponent("test.sqlite").path)
        let fixture = DingTalkIntegrationFixture()
        let controller = DingTalkIntegration(clientFactory: { path in
            DingTalkCLIClient(executablePath: path, processRunner: { args, _, _ in try await fixture.run(args) })
        })
        controller.configure(store: store, onRefresh: {})
        var draft = DingTalkConfiguration(enabled: true, executablePath: "/fixture/dws", profile: "corp:owner", allowedSources: [.todo])
        #expect(!controller.save(draft))
        controller.check(executablePath: draft.executablePath, profile: draft.profile)
        try await waitUntilIdle(controller)
        #expect(controller.verifiedSources == [.todo])
        #expect(controller.sourceStates[.todo] == .available)
        #expect(controller.sourceStates[.approval] == .failed)
        #expect(controller.sourceStates[.yida] == .unsupported)
        draft.allowedSources.insert(.yida)
        #expect(controller.save(draft))
        #expect(controller.configuration.allowedSources == [.todo])
        try await waitUntilIdle(controller)
        draft.allowedSources = [.todo]
        var item = try #require(try store.loadWorkItems().first)
        #expect(item.inboxState == .pending)
        #expect(item.plannedEndDate == nil)
        #expect(item.ownerPersonIDs.isEmpty)
        item.title = "本地修改标题"
        item.ownerPersonIDs = ["local-owner"]
        item.plannedEndDate = WorkItemDate.date(from: "2026-10-25")
        item.inboxState = .imported
        item.status = .inProgress
        item.completionNote = "本地执行备注"
        try store.updateWorkItem(item)
        await fixture.complete()
        controller.synchronize()
        try await waitUntilIdle(controller)
        let refreshed = try #require(try store.loadWorkItem(id: item.id))
        #expect(try store.loadWorkItems().count == 1)
        #expect(refreshed.title == "本地修改标题")
        #expect(refreshed.inboxState == .imported)
        #expect(refreshed.status == .inProgress)
        #expect(refreshed.completionNote == "本地执行备注")
        #expect(try store.loadWorkItemOrigins(workItemID: item.id).first?.external?.sourceStatus == "completed")

        // A different account must be verified separately and sync immediately;
        // source IDs are scoped by that exact profile.
        controller.check(executablePath: draft.executablePath, profile: "corp:second")
        try await waitUntilIdle(controller)
        draft.profile = "corp:second"
        #expect(controller.save(draft))
        try await waitUntilIdle(controller)
        #expect(try store.loadWorkItems().count == 2)
        #expect(controller.lastSuccess[.todo] != nil)
    }

    private func waitUntilIdle(_ controller: DingTalkIntegration) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while controller.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!controller.isRunning)
    }
}

private actor DingTalkIntegrationFixture {
    private var completed = false
    func complete() { completed = true }

    func run(_ args: [String]) throws -> String {
        if args.contains("yida") { throw DingTalkCLIError.processFailed(3, "unknown subcommand yida") }
        if args.contains("profile") {
            return #"{"success":true,"profiles":[{"profile":"corp:owner","userName":"Owner"},{"profile":"corp:second","userName":"Second"}]}"#
        }
        if args.contains("auth") { return #"{"success":true,"authenticated":true}"# }
        if args.contains("--help") {
            if args.contains("approval") { return "Usage: oa approval list-pending --page --limit --format" }
            return "Usage: todo task list --page --size --status --role-types --format"
        }
        if args.contains("approval") { throw DingTalkCLIError.processFailed(4, "approval permission denied") }
        let asksCompleted = args.firstIndex(of: "--status").map { args[$0 + 1] == "true" } ?? false
        guard asksCompleted == completed else { return #"{"success":true,"result":[]}"# }
        let record: [String: Any] = ["id": "one", "subject": completed ? "来源标题已变更" : "来源任务", "isDone": completed, "dueTime": 0]
        let data = try JSONSerialization.data(withJSONObject: ["success": true, "result": [record]])
        return String(decoding: data, as: UTF8.self)
    }
}
