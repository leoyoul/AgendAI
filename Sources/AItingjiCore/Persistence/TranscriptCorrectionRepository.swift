import Foundation

public enum TranscriptCorrectionError: LocalizedError {
    case sourceChanged

    public var errorDescription: String? {
        "这场会议的转写已更新，请根据最新转写重新纠错。"
    }
}

struct TranscriptCorrectionRepository {
    let database: Database

    func publish(
        meetingID: Meeting.ID,
        fingerprint: String,
        modelName: String,
        result: TranscriptProofreader.Result,
        startedAt: Date
    ) throws -> TranscriptCorrectionVersion {
        let version = TranscriptCorrectionVersion(
            id: UUID().uuidString,
            sourceFingerprint: fingerprint,
            modelName: modelName,
            segments: result.segments,
            markdown: result.markdown
        )
        try database.transaction {
            let source = try SegmentRepository(database: database).list(meetingID: meetingID)
            guard TranscriptCorrectionSource.fingerprint(source) == fingerprint,
                  source.count == result.segments.count,
                  Set(source.map(\.id)) == Set(result.segments.map(\.segmentID)) else {
                throw TranscriptCorrectionError.sourceChanged
            }
            try database.execute(
                """
                INSERT INTO transcript_correction_runs (
                    id, meeting_id, source_fingerprint, status, model_name, glossary_count,
                    changed_segment_count, total_segment_count, created_at, completed_at, organized_markdown
                ) VALUES (?, ?, ?, 'completed', ?, ?, ?, ?, ?, ?, ?)
                """,
                bindings: [.text(version.id), .text(meetingID), .text(fingerprint), .text(modelName),
                           .integer(Int64(result.glossaryCount)),
                           .integer(Int64(result.segments.filter { $0.originalText != $0.correctedText }.count)),
                           .integer(Int64(result.segments.count)),
                           .text(startedAt.ISO8601Format(.iso8601(timeZone: .gmt).year().month().day().time(includingFractionalSeconds: true))),
                           .text(timestamp()), result.markdown.map(SQLiteValue.text) ?? .null]
            )
            let encoder = JSONEncoder()
            for segment in version.segments {
                let summary = String(decoding: try encoder.encode(segment.changes), as: UTF8.self)
                try database.execute(
                    """
                    INSERT INTO transcript_correction_segments (
                        run_id, segment_id, corrected_text, original_text, changes_summary
                    ) VALUES (?, ?, ?, ?, ?)
                    """,
                    bindings: [.text(version.id), .text(segment.segmentID), .text(segment.correctedText),
                               .text(segment.originalText), .text(summary)]
                )
            }
        }
        return version
    }

    func latest(meetingID: Meeting.ID, fingerprint: String) throws -> TranscriptCorrectionVersion? {
        try database.transaction {
            try database.execute(
                """
                UPDATE transcript_correction_runs SET status = 'stale'
                WHERE meeting_id = ? AND status = 'completed' AND source_fingerprint != ?
                """,
                bindings: [.text(meetingID), .text(fingerprint)]
            )
            guard let row = try database.query(
                """
                SELECT id, model_name, organized_markdown FROM transcript_correction_runs
                WHERE meeting_id = ? AND source_fingerprint = ? AND status = 'completed'
                ORDER BY completed_at DESC, rowid DESC LIMIT 1
                """,
                bindings: [.text(meetingID), .text(fingerprint)]
            ).first, let id = row["id"]?.stringValue else { return nil }
            let segments = try database.query(
                """
                SELECT correction.* FROM transcript_correction_segments correction
                JOIN transcript_segments source ON source.id = correction.segment_id
                WHERE correction.run_id = ?
                ORDER BY source.start_ms, source.end_ms, source.id
                """,
                bindings: [.text(id)]
            ).map { row in
                TranscriptCorrectionSegment(
                    segmentID: row["segment_id"]?.stringValue ?? "",
                    correctedText: row["corrected_text"]?.stringValue ?? "",
                    originalText: row["original_text"]?.stringValue ?? "",
                    changes: try JSONDecoder().decode(
                        [TranscriptChange].self, from: Data((row["changes_summary"]?.stringValue ?? "[]").utf8)
                    )
                )
            }
            return TranscriptCorrectionVersion(id: id, sourceFingerprint: fingerprint,
                                               modelName: row["model_name"]?.stringValue ?? "", segments: segments,
                                               markdown: row["organized_markdown"]?.stringValue)
        }
    }

    func organizedFingerprints() throws -> [Meeting.ID: String] {
        let rows = try database.query(
            """
            SELECT meeting_id, source_fingerprint FROM transcript_correction_runs
            WHERE organized_markdown IS NOT NULL AND status IN ('completed', 'stale')
            ORDER BY completed_at ASC, rowid ASC
            """
        )
        return Dictionary(rows.compactMap { row in
            guard let id = row["meeting_id"]?.stringValue,
                  let fingerprint = row["source_fingerprint"]?.stringValue else { return nil }
            return (id, fingerprint)
        }, uniquingKeysWith: { _, latest in latest })
    }

    private func timestamp() -> String {
        Date.now.ISO8601Format(.iso8601(timeZone: .gmt).year().month().day().time(includingFractionalSeconds: true))
    }
}
