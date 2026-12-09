import Foundation
import Testing
@testable import AItingjiCore

@Suite("DingTalk CLI client")
struct DingTalkCLIClientTests {
    @Test("discovers and fetches todo pages with the selected profile")
    func paginatedTodoFetch() async throws {
        let capture = ArgumentCapture()
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            await capture.add(arguments)
            if arguments.contains("--help") {
                return "Usage: dws todo task list\nFlags: --page --size --format --status --role-types"
            }
            let page = Int(arguments.firstIndex(of: "--page").map { arguments[$0 + 1] } ?? "1") ?? 1
            let status = arguments.firstIndex(of: "--status").map { arguments[$0 + 1] } ?? "false"
            let count = status == "false" ? (page == 1 ? 20 : 1) : 1
            let tasks = (0..<count).map { index in
                ["taskId": "\(status)-t\(page)-\(index)", "title": "Review \(page)-\(index)", "due": "2026-10-18T10:00:00+08:00"]
            }
            return try JSONSerialization.data(withJSONObject: ["data": ["tasks": tasks]], options: [.fragmentsAllowed]).utf8String
        })

        let result = await client.fetch(source: .todo, profile: "corp-1:user-2")
        #expect(result.error == nil)
        #expect(result.items.count == 22)
        #expect(result.items.first?.profile == "corp-1:user-2")
        #expect(result.items.first?.deadline != nil)
        #expect(result.items.last?.isCompleted == true)
        let calls = await capture.values()
        #expect(calls.count == 4)
        #expect(calls[1].prefix(2).elementsEqual(["--profile", "corp-1:user-2"]))
        #expect(calls[2].drop(while: { $0 != "--page" }).dropFirst().first == "2")
    }

    @Test("keeps source failures isolated and reports yida as unsupported")
    func sourceFailures() async {
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            if arguments.contains("yida") { throw DingTalkCLIError.processFailed(3, "unknown subcommand yida") }
            if arguments.contains("--help") {
                return "Usage: dws oa approval list-pending\nFlags: --page --limit --format"
            }
            throw DingTalkCLIError.processFailed(7, "request failed")
        })

        let approval = await client.fetch(source: .approval, profile: "c:u")
        let yida = await client.fetch(source: .yida, profile: "c:u")
        #expect(approval.items.isEmpty)
        #expect(approval.error?.contains("执行失败") == true)
        #expect(yida.error?.contains("宜搭") == true)
        #expect(yida.unsupported)
        let capabilities = await client.capabilities(profile: "c:u")
        #expect(capabilities.supportedSources == [.approval])
    }

    @Test("Yida adapts to a CLI that exposes its own paginated read command")
    func discoversYidaCommand() async {
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            if arguments.contains("--help") { return "Usage: dws yida task list --page-number --page-size --format" }
            #expect(arguments.contains("--page-number"))
            #expect(arguments.contains("--page-size"))
            return #"{"success":true,"result":[{"taskId":"yida-1","title":"处理宜搭事项"}]}"#
        })
        let result = await client.fetch(source: .yida, profile: "c:u")
        #expect(result.error == nil)
        #expect(result.items.first?.source == .yida)
    }

    @Test("rejects a profile that is not a stable corpId:userId selector")
    func rejectsAmbiguousProfile() async {
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { _, _, _ in "{}" })
        let result = await client.fetch(source: .todo, profile: "Sales")
        #expect(result.error?.contains("corpId:userId") == true)
    }

    @Test("accepts real CLI result envelopes, done flags and nested source links")
    func realCLIEnvelopes() async {
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            if arguments.contains("--help") { return "Usage: todo list --page --size --format --status --role-types" }
            let complete = arguments.firstIndex(of: "--status").map { arguments[$0 + 1] == "true" } ?? false
            if complete { return #"{"success":true,"result":[]}"# }
            return #"{"success":true,"result":{"todoCards":[{"id":"real-one","subject":"审批资料","isDone":true,"dueTime":1792303200000,"detailUrl":{"pcUrl":"https://example.test/task"}}]}}"#
        })
        let result = await client.fetch(source: .todo, profile: "c:u")
        #expect(result.error == nil)
        #expect(result.items.count == 1)
        #expect(result.items.first?.isCompleted == true)
        #expect(result.items.first?.url?.absoluteString == "https://example.test/task")
        #expect(result.items.first?.deadline == Date(timeIntervalSince1970: 1_792_303_200))
    }

    @Test("failed service envelopes do not count as successful empty lists")
    func serviceErrorIsFailure() async {
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            if arguments.contains("--help") { return "Usage: todo list --page --size --format" }
            return #"{"success":false,"message":"permission denied","result":[]}"#
        })
        let result = await client.fetch(source: .todo, profile: "c:u")
        #expect(result.items.isEmpty)
        #expect(result.error?.contains("permission denied") == true)
    }

    @Test("reads real approval values pages, deduplicates records, and accepts an empty final page")
    func approvalValuesPagination() async {
        let capture = ArgumentCapture()
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            await capture.add(arguments)
            if arguments.contains("--help") { return "Usage: oa approval list-pending --page --limit --format" }
            let page = Int(arguments[arguments.firstIndex(of: "--page")! + 1])!
            #expect(arguments[arguments.firstIndex(of: "--limit")! + 1] == "20")
            if page == 1 {
                return #"{"success":true,"result":{"hasMore":true,"values":[{"taskId":"a1","processInstanceId":"p1","url":"https://example.test/a1","title":"审批一","status":"RUNNING"},{"taskId":"a2","processInstanceId":"p2","url":"https://example.test/a2","title":"审批二","status":"PENDING"}]}}"#
            }
            if page == 2 {
                return #"{"success":true,"result":{"hasMore":true,"values":[{"taskId":"a2","processInstanceId":"p2","url":"https://example.test/a2","title":"审批二","status":"PENDING"}]}}"#
            }
            return #"{"success":true,"result":{"hasMore":false,"values":[]}}"#
        })
        let result = await client.fetch(source: .approval, profile: "c:u")
        #expect(result.error == nil)
        #expect(result.items.map(\.id) == ["a1", "a2"])
        #expect(result.items.first?.businessIdentity == "p1")
        #expect(result.items.first?.url?.absoluteString == "https://example.test/a1")
        #expect(result.items.first?.status == "RUNNING")
        let calls = await capture.values()
        #expect(calls.count == 4)
        #expect(calls[1].drop(while: { $0 != "--page" }).dropFirst().first == "1")
        #expect(calls[2].drop(while: { $0 != "--page" }).dropFirst().first == "2")
        #expect(calls[3].drop(while: { $0 != "--page" }).dropFirst().first == "3")
    }

    @Test("approval service errors expose a concise code and sanitized diagnostic")
    func approvalErrorDiagnostic() async {
        let nestedError = DingTalkCLIError.processFailed(1, #"{"error":{"code":1,"message":"[MCP_TOOL_ERROR] {\"errorCode\":400002,\"error_message\":\"参数错误\"}"}}"#)
        #expect(nestedError.errorDescription == "钉钉服务返回错误（400002）。")
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            if arguments.contains("--help") { return "Usage: oa approval list-pending --page --limit --format" }
            return #"{"success":false,"errcode":400002,"errmsg":"invalid query","result":{"values":[]}}"#
        })
        let result = await client.fetch(source: .approval, profile: "c:u")
        #expect(result.items.isEmpty)
        #expect(result.error == "钉钉服务返回错误（400002）。")
        #expect(result.diagnostic?.contains("invalid query") == true)
    }

    @Test("a failed later approval page discards earlier page results")
    func approvalLaterPageFailure() async {
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            if arguments.contains("--help") { return "Usage: oa approval list-pending --page --limit --format" }
            let page = arguments[arguments.firstIndex(of: "--page")! + 1]
            if page == "1" {
                return #"{"success":true,"result":{"hasMore":true,"values":[{"taskId":"a1","title":"审批一"}]}}"#
            }
            throw DingTalkCLIError.processFailed(7, "request failed")
        })
        let result = await client.fetch(source: .approval, profile: "c:u")
        #expect(result.items.isEmpty)
        #expect(result.error?.contains("退出码 7") == true)
        #expect(result.diagnostic?.contains("request failed") == true)
    }

    @Test("does not treat an unknown response shape as an empty successful sync")
    func rejectsUnknownResponseShape() async {
        let client = DingTalkCLIClient(executablePath: "/fixture/dws", processRunner: { arguments, _, _ in
            if arguments.contains("--help") { return "Usage: todo list --page --size --format" }
            return "{\"success\":true,\"data\":{\"message\":\"unexpected envelope\"}}"
        })
        let result = await client.fetch(source: .todo, profile: "c:u")
        #expect(result.items.isEmpty)
        #expect(result.error?.contains("缺少任务列表字段") == true)
    }

    @Test("bounds process output")
    func boundsProcessOutput() async throws {
        let script = try makeScript("#!/bin/sh\nyes 1234567890 | head -c 10000\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let client = DingTalkCLIClient(executablePath: script.path, outputLimit: 4096)
        await #expect(throws: DingTalkCLIError.outputLimitExceeded) {
            _ = try await client.runProcessForTesting([])
        }
    }

    @Test("terminates a stalled process on timeout")
    func terminatesStalledProcess() async throws {
        let script = try makeScript("#!/bin/sh\nsleep 5\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let client = DingTalkCLIClient(executablePath: script.path, timeout: .milliseconds(50))
        await #expect(throws: DingTalkCLIError.timedOut) {
            _ = try await client.runProcessForTesting([])
        }
    }

    @Test("terminates a process when the task is cancelled")
    func terminatesCancelledProcess() async throws {
        let script = try makeScript("#!/bin/sh\nsleep 5\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let client = DingTalkCLIClient(executablePath: script.path, timeout: .seconds(10))
        let task = Task { try await client.runProcessForTesting([]) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: DingTalkCLIError.cancelled) { _ = try await task.value }
    }

    @Test("keeps stderr diagnostics separate from successful JSON stdout")
    func separatesStandardError() async throws {
        let script = try makeScript("#!/bin/sh\nprintf '%s' '{\"data\":[]}'\nprintf '%s' 'warning: harmless' >&2\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let client = DingTalkCLIClient(executablePath: script.path)
        let output = try await client.runProcessForTesting([])
        #expect(output == "{\"data\":[]}")
    }

    @Test("bounds the wait when a process ignores termination")
    func killsStubbornProcess() async throws {
        let script = try makeScript("#!/bin/sh\ntrap '' TERM\nsleep 5\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let client = DingTalkCLIClient(executablePath: script.path, timeout: .milliseconds(50))
        let start = ContinuousClock.now
        await #expect(throws: DingTalkCLIError.timedOut) { _ = try await client.runProcessForTesting([]) }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    private func makeScript(_ contents: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("fake-dws")
        try Data(contents.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
}

private actor ArgumentCapture {
    private var storage: [[String]] = []
    func add(_ arguments: [String]) { storage.append(arguments) }
    func values() -> [[String]] { storage }
}

private extension Data {
    var utf8String: String { String(decoding: self, as: UTF8.self) }
}
