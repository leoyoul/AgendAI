import Foundation
import Testing
@testable import AItingjiApp

@MainActor
@Suite("Audio import draft")
struct AudioImportDraftTests {
    @Test("short row and total durations keep tenths of a second")
    func shortDurationFormattingKeepsTenths() {
        #expect(AudioImportPresentationDuration.format(800) == "00:00.8")
        #expect(AudioImportPresentationDuration.format(1_200) == "00:01.2")
        #expect(AudioImportPresentationDuration.format(2_000) == "00:02.0")
    }

    @Test("add deduplicates normalized paths and calculates duration and default start time")
    func addDeduplicatesAndCalculatesSummary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-draft-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.wav")
        let second = directory.appendingPathComponent("second.wav")
        try Data().write(to: first)
        try Data().write(to: second)
        let firstModified = Date(timeIntervalSince1970: 1_700_000_000)
        let secondModified = Date(timeIntervalSince1970: 1_700_000_100)
        let results = [
            first.path: AudioImportProbeResult(durationMs: 10_000, contentModificationDate: firstModified),
            second.path: AudioImportProbeResult(durationMs: 20_000, contentModificationDate: secondModified)
        ]
        let draft = AudioImportDraftModel(probe: { url in
            guard let result = results[url.path] else { throw CocoaError(.fileReadNoSuchFile) }
            return result
        })

        draft.add(urls: [first, directory.appendingPathComponent("subdir/../first.wav"), second])
        await draft.waitForProbes()

        #expect(draft.parts.map(\.displayName) == ["first.wav", "second.wav"])
        #expect(draft.totalDurationMs == 30_000)
        #expect(draft.meetingStartDate == firstModified.addingTimeInterval(-10))
        #expect(draft.canConfirm)
    }

    @Test("move and remove preserve user order and update the total")
    func moveAndRemoveUpdateOrderAndDuration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-draft-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = (0..<3).map { directory.appendingPathComponent("\($0).wav") }
        for url in urls { try Data().write(to: url) }
        let draft = AudioImportDraftModel(probe: { url in
            let duration = ((Int(url.deletingPathExtension().lastPathComponent) ?? 0) + 1) * 1_000
            return AudioImportProbeResult(durationMs: duration, contentModificationDate: nil)
        })
        draft.add(urls: urls)
        await draft.waitForProbes()

        draft.move(from: 2, to: 0)
        #expect(draft.parts.map(\.displayName) == ["2.wav", "0.wav", "1.wav"])
        #expect(draft.totalDurationMs == 6_000)
        draft.remove(at: 1)
        #expect(draft.parts.map(\.displayName) == ["2.wav", "1.wav"])
        #expect(draft.totalDurationMs == 5_000)
    }

    @Test("probe failure is shown and prevents confirmation")
    func failedProbeBlocksConfirmation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audio-import-draft-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("broken.wav")
        try Data("broken".utf8).write(to: url)
        let draft = AudioImportDraftModel(probe: { _ in throw CocoaError(.fileReadCorruptFile) })
        draft.add(urls: [url])
        await draft.waitForProbes()
        #expect(draft.parts.first?.errorMessage != nil)
        #expect(!draft.canConfirm)
    }
}
