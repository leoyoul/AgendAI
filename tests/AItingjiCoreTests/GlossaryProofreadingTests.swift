import Foundation
import Testing
@testable import AItingjiCore

@Test func bundledGlossaryStartsEmpty() throws {
    let database = try Database(path: ":memory:")
    try database.migrate()
    try GlossarySeed.apply(to: database)
    #expect(try TerminologyRepository(database: database).list().isEmpty)
}

@Test func legacyGlossaryMigrationPreservesEditsAndSeedsOnlyOnce() throws {
    let database = try Database(path: ":memory:")
    try database.execute("""
        CREATE TABLE terminology_entries (
            id TEXT PRIMARY KEY, canonical_name TEXT NOT NULL, aliases TEXT NOT NULL DEFAULT '[]',
            category TEXT NOT NULL DEFAULT '', notes TEXT NOT NULL DEFAULT '', is_active INTEGER NOT NULL DEFAULT 1,
            created_at TEXT, updated_at TEXT
        );
        INSERT INTO terminology_entries (id, canonical_name, aliases, notes, is_active)
        VALUES ('legacy', 'jira', '["用户称呼"]', '保留我的备注', 0);
        """)
    try database.migrate()
    let repository = TerminologyRepository(database: database)
    let original = try #require(try repository.list().first)
    #expect(original.misheardHints.isEmpty && !original.asrHotword)
    let fixture = Data(#"{"entries":[{"canonical_name":"Jira","category":"terms","misheard_hints":["吉拉"],"asr_hotword":true}]}"#.utf8)
    try GlossarySeed.apply(to: database, data: fixture)

    let seeded = try repository.list()
    let merged = try #require(seeded.first(where: { $0.id == "legacy" }))
    #expect(merged.canonicalName == "jira" && merged.aliases == ["用户称呼"])
    #expect(merged.notes == "保留我的备注" && !merged.isActive)
    #expect(merged.category == "terms" && merged.asrHotword)
    #expect(merged.misheardHints.contains("吉拉"))
    #expect(seeded.count == 1)
    #expect(GlossaryCategory(storedValue: "产品") == .products)
    #expect(GlossaryCategory(storedValue: "旧类别") == .terms)
    let settings = AppSettingRepository(database: database)
    #expect(try settings.get("asr_hotwords_enabled") == "false")
    #expect(try settings.get("asr_hotwords_max_chars") == "120")
    try settings.set("asr_hotwords_enabled", value: "true")

    try repository.delete(id: merged.id)
    try database.migrate()
    try GlossarySeed.apply(to: database, data: fixture)
    #expect(try repository.list().count == seeded.count - 1)
    #expect(try settings.get("asr_hotwords_enabled") == "true")
}

@Test func asrPromptKeepsWholeApprovedWordsWithinLimits() {
    let entries = [
        TerminologyEntry(id: "first", canonicalName: String(repeating: "甲", count: 118), asrHotword: true),
        TerminologyEntry(id: "skipped", canonicalName: "测试长词", asrHotword: true),
        TerminologyEntry(id: "fits", canonicalName: "乙", asrHotword: true),
        TerminologyEntry(id: "inactive", canonicalName: "停用", isActive: false, asrHotword: true)
    ]
    let prompt = ASRHotwordPromptBuilder.build(entries: entries)
    #expect(prompt.unicodeScalars.count == 120)
    #expect(prompt.hasSuffix("、乙"))
    #expect(!prompt.contains("测试长词"))
    #expect(ASRHotwordPromptBuilder.limit(9_999) == 256)
    #expect(ASRHotwordPromptBuilder.isEcho("Jira、会小纪，DemoCloud。", of: "Jira、会小纪、DemoCloud"))
    #expect(ASRHotwordPromptBuilder.isEcho("Jira、DemoCloud、Jira", of: "Jira、会小纪、DemoCloud"))
    #expect(!ASRHotwordPromptBuilder.isEcho("在 Jira 里登记缺陷，然后用会小纪转写。", of: "Jira、会小纪、DemoCloud"))
}

@Test func wavHotwordsSkipSilenceAndRetryEchoWithoutPrompt() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let silence = directory.appendingPathComponent("silence.wav")
    let signal = directory.appendingPathComponent("signal.wav")
    try WAVEncoder.wrapPCM16Mono(Data(repeating: 0, count: 32_000), sampleRate: 16_000).write(to: silence)
    try WAVEncoder.wrapPCM16Mono(Data(repeating: 0x22, count: 32_000), sampleRate: 16_000).write(to: signal)
    let uploader = HotwordTestUploader(responses: ["", "Jira、DemoCloud。", "登记 Jira 缺陷。"])
    let client = OpenAICompatibleASRClient(
        source: ModelSource(id: "asr", type: .asr, name: "ASR", baseURL: "https://asr.example.test/v1", selectedModel: "Qwen"),
        uploader: uploader, hotwordPrompt: "Jira、DemoCloud"
    )
    #expect(try await client.transcribeAudioFile(at: silence).isEmpty)
    #expect(try await client.transcribeAudioFile(at: signal).map(\.text) == ["登记 Jira 缺陷。"])
    #expect(await uploader.hasPrompt == [false, true, false])
}

private actor HotwordTestUploader: HTTPDataUploading {
    var responses: [String]
    var hasPrompt: [Bool] = []

    init(responses: [String]) { self.responses = responses }

    func upload(request: HTTPUploadRequest) throws -> HTTPUploadResponse {
        hasPrompt.append(request.body.range(of: Data("name=\"prompt\"\r\n\r\nJira、DemoCloud".utf8)) != nil)
        return HTTPUploadResponse(data: try JSONEncoder().encode(["text": responses.removeFirst()]), statusCode: 200)
    }
}

@Test func proofreaderWindowsRejoinExactlyAndRetriesBadIDWithOriginalFallback() async throws {
    let long = String(repeating: "甲乙丙丁。\n", count: 3_110)
    let parts = TranscriptProofreader.windows(id: "long", text: long)
    #expect(parts.count >= 7 && parts.allSatisfy { $0.text.count <= 3_000 })
    #expect(parts.map(\.text).joined() == long)
    let request = ProofreadingTestResponder()
    let engine = TranscriptProofreader { _, input in try await request.respond(to: input) }
    let segment = correctionFixture(id: "long", raw: long)
    let manual = correctionFixture(id: "manual", raw: "自动文本", final: "保留人工编辑", manual: true)
    let result = try await engine.correct(segments: [segment, manual], title: "会议", terminology: [], people: [])
    #expect(result.fallbackBatchCount == 1)
    #expect(result.segments.first { $0.segmentID == "long" }?.correctedText == long)
    #expect(result.segments.first { $0.segmentID == "manual" }?.correctedText == "保留人工编辑")
    #expect(await request.badWindowAttempts == 2)
    #expect(await !request.sawManualText)
}

private actor ProofreadingTestResponder {
    var badWindowAttempts = 0
    var sawManualText = false

    func respond(to input: String) throws -> String {
        let payload = try #require(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        let windows = try #require(payload["segments"] as? [[String: String]])
        sawManualText = sawManualText || input.contains("保留人工编辑")
        if windows.contains(where: { $0["id"] == "long#0" }) {
            badWindowAttempts += 1
            return #"{"segments":[{"id":"wrong","changes":[]}]}"#
        }
        let response: [String: Any] = ["segments": windows.map { ["id": $0["id"]!, "changes": []] as [String: Any] }]
        return String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
    }
}

@Test func proofreaderGuardsIDsLengthAndNumericFacts() throws {
    let part = TranscriptProofreader.Window(id: "id#0", text: "预算 5.2 万元，会议从 10:30 开始，使用五Y分析。")
    let pair = TranscriptChange(from: "五y", to: "5why")
    let corrected = try TranscriptProofreader.apply(
        response: #"{"segments":[{"id":"id#0","changes":[{"from":"5.2","to":"8.2"},{"from":"10:30","to":"10:40"},{"from":".","to":"，"},{"from":"五Y","to":"5Why"}]}]}"#,
        to: [part], knownChanges: [pair]
    )
    #expect(corrected["id#0"]?.0 == "预算 5.2 万元，会议从 10:30 开始，使用5Why分析。")
    #expect(throws: TranscriptProofreader.Failure.self) {
        _ = try TranscriptProofreader.apply(
            response: #"{"segments":[{"id":"id#0","changes":[]},{"id":"id#0","changes":[]}]}"#, to: [part]
        )
    }
    #expect(throws: TranscriptProofreader.Failure.self) {
        _ = try TranscriptProofreader.apply(
            response: #"{"segments":[{"id":"tiny#0","changes":[{"from":"原文","to":"会话文字被模型任意扩写"}]}]}"#,
            to: [.init(id: "tiny#0", text: "原文")],
            knownChanges: [.init(from: "原文", to: "会话文字被模型任意扩写")]
        )
    }
}

@Test func proofreadingRejectsTranslationAndConfusionBetweenKnownPeople() throws {
    let text = "林主管说用 Cursor 看 Task。我们的目标是完成验收，步骤已经写好，随后用 Demo Cloud Server 演示。"
    let response = #"{"segments":[{"id":"part","changes":[{"from":"Task","to":"工单"},{"from":"Cursor","to":"Codex"},{"from":"林主管","to":"李主管"},{"from":"目标","to":"DemoCloud"},{"from":"步骤","to":"Bot"},{"from":"Demo Cloud Server","to":"DemoCloud Server"}]}]}"#
    let pairs: Set<TranscriptChange> = [.init(from: "目标", to: "democloud"), .init(from: "demo cloud", to: "democloud"), .init(from: "步骤", to: "bot")]
    let revised = try TranscriptProofreader.apply(
        response: response, to: [.init(id: "part", text: text)],
        knownChanges: pairs, canonicalNames: ["李主管", "codex", "democloud"]
    )
    #expect(revised["part"]?.0 == "林主管说用 Cursor 看 Task。我们的目标是完成验收，步骤已经写好，随后用 DemoCloud Server 演示。")
}

@Test func correctionPublishesSeparatelyAndRejectsUpdatedOrRetranscribedSources() async throws {
    let database = try Database(path: ":memory:")
    try database.migrate()
    try MeetingRepository(database: database).upsert(Meeting(id: "meeting", title: "验收", createdAt: Date()))
    let source = [
        correctionFixture(id: "raw", raw: "用 Girra 追踪缺陷。"),
        correctionFixture(id: "manual", raw: "自动文本", final: "人工稿", manual: true)
    ]
    let segments = SegmentRepository(database: database)
    for segment in source { try segments.create(segment) }
    let engine = TranscriptProofreader { _, _ in
        #"{"segments":[{"id":"raw#0","changes":[{"from":"Girra","to":"Jira"}]}]}"#
    }
    let result = try await engine.correct(segments: source, title: "验收",
                                          terminology: [.init(id: "jira", canonicalName: "Jira", aliases: ["Girra"])], people: [])
    let repository = TranscriptCorrectionRepository(database: database)
    let fingerprint = TranscriptCorrectionSource.fingerprint(source)
    let version = try repository.publish(meetingID: "meeting", fingerprint: fingerprint, modelName: "model", result: result, startedAt: .now)
    #expect(try segments.list(meetingID: "meeting") == source)
    #expect(try repository.latest(meetingID: "meeting", fingerprint: fingerprint) == version)
    let projected = version.applying(to: source)
    #expect(projected[0].finalText == "用 Jira 追踪缺陷。")
    #expect(projected[0].rawText == source[0].rawText)
    #expect(projected[1] == source[1])
    let meeting = try #require(try MeetingRepository(database: database).list().first)
    #expect(MarkdownExporter().export(meeting: meeting, segments: projected).contains("用 Jira"))
    #expect(MarkdownExporter().export(meeting: meeting, segments: projected, version: .original).contains("用 Girra"))

    try segments.delete(id: "raw")
    try segments.create(correctionFixture(id: "replacement", raw: "新转写"))
    let current = try segments.list(meetingID: "meeting")
    let currentHash = TranscriptCorrectionSource.fingerprint(current)
    #expect(try repository.latest(meetingID: "meeting", fingerprint: currentHash) == nil)
    #expect(try database.query("SELECT status FROM transcript_correction_runs").first?["status"] == .text("stale"))
    #expect(version.applying(to: current) == current)
    #expect(throws: TranscriptCorrectionError.self) {
        try repository.publish(meetingID: "meeting", fingerprint: fingerprint, modelName: "model", result: result, startedAt: .now)
    }
    #expect(try database.query("SELECT * FROM transcript_correction_runs").count == 1)
}

private func correctionFixture(id: String, raw: String, final: String = "", manual: Bool = false) -> TranscriptSegment {
    TranscriptSegment(id: id, meetingID: "meeting", startMs: manual ? 1000 : 0, endMs: manual ? 2000 : 1000,
                      speakerLabel: "未分配发言人", rawText: raw, finalText: final, isManual: manual)
}


@Test func organizationUsesGroundedParagraphsAndPreservesNumbersAndRawText() async throws {
    let sentences = [
        "Girra用于缺陷跟踪。", "计划在12月4日发布。", "预算为32,500元。", "先核对资料。", "再核对状态。",
        "结论：10:30前保留原稿。", "第一步记录结果。", "最后同步发现的问题。"
    ]
    let raw = sentences.joined()
    let segment = TranscriptSegment(id: "raw", meetingID: "meeting", startMs: 0, endMs: 60_000,
                                    speakerLabel: "发言人", rawText: raw)
    let proofreader = TranscriptProofreader { _, input in
        #expect(!input.contains("不应发送的模拟会议名"))
        return #"{"topic":"缺陷跟踪","paragraphStarts":["先核对资料。"],"segments":[{"id":"raw#0","changes":[{"from":"Girra","to":"Jira"},{"from":"32,500","to":"99,100"},{"from":"10:30","to":"10:40"}]}]}"#
    }
    let result = try await proofreader.correct(
        segments: [segment], title: "不应发送的模拟会议名", organize: true,
        terminology: [.init(id: "jira", canonicalName: "Jira", aliases: ["Girra"])], people: []
    )
    let markdown = try #require(result.markdown)
    #expect(markdown.hasPrefix("### 缺陷跟踪（00:00–01:00）\n\n"))
    #expect(markdown.contains("Jira用于缺陷跟踪。计划在12月4日发布。预算为32,500元。\n\n先核对资料。"))
    #expect(markdown.contains("**结论：10:30前保留原稿。**"))
    #expect(markdown.contains("- 第一步记录结果。"))
    #expect(result.segments.first?.originalText == raw)
    #expect(result.segments.first?.changes == [.init(from: "Girra", to: "Jira")])
}
