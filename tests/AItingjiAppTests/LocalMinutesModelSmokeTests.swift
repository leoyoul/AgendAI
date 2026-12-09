import AItingjiCore
import Foundation
import Testing

@testable import AItingjiApp

@Suite("Local minutes model integration")
struct LocalMinutesModelSmokeTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["AGEND_AI_LOCAL_MODEL_SMOKE"] == "1"))
  func localModelGeneratesSavedMinutes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "local-minutes-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = ModelSource(
      id: "local-model-smoke", type: .agent, name: "本地纪要模型",
      baseURL: ProcessInfo.processInfo.environment["AGEND_AI_LOCAL_MODEL_URL"]
        ?? "http://127.0.0.1:18001/v1",
      apiKey: ProcessInfo.processInfo.environment["AGEND_AI_LOCAL_MODEL_KEY"] ?? "",
      selectedModel: ProcessInfo.processInfo.environment["AGEND_AI_LOCAL_MODEL_NAME"]
        ?? "Qwen3.6-35B-A3B-oQ4e")
    let meeting = Meeting(
      id: "local-model-smoke", title: "功能验收示例会议", status: .done, createdAt: Date())
    let segments = [
      TranscriptSegment(
        id: "example", meetingID: meeting.id, startMs: 0, endMs: 10000, speakerLabel: "测试发言人",
        rawText: "这是功能验收使用的示例内容。今天确定先完成会议录音与纪要整理，负责人小张将在十一月二十日提交功能清单。预算金额尚未决定，不应写成已确认。")
    ]
    let generator = MeetingMinutesGenerator(storageDirectory: directory)
    let artifact = try await generator.generate(
      meeting: meeting, segments: segments, source: source)
    #expect(!artifact.document.summary.isEmpty)
    #expect(!artifact.markdown.isEmpty && !artifact.html.isEmpty)
    #expect(artifact.document.meetingID == meeting.id)
    #expect(try generator.load(meetingID: meeting.id)?.document == artifact.document)
    if let reportDirectory = ProcessInfo.processInfo.environment["AGEND_AI_SMOKE_REPORT"] {
      let report = URL(fileURLWithPath: reportDirectory)
      try FileManager.default.createDirectory(at: report, withIntermediateDirectories: true)
      try artifact.markdown.write(
        to: report.appendingPathComponent("local-model-example.md"), atomically: true,
        encoding: .utf8)
      try artifact.html.write(
        to: report.appendingPathComponent("local-model-example.html"), atomically: true,
        encoding: .utf8)
      try FileManager.default.copyItem(
        at: directory.appendingPathComponent("local-model-smoke.json"),
        to: report.appendingPathComponent("local-model-example.json"))
    }
  }
}
