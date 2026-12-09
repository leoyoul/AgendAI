import Foundation

enum TranscriptOrganization {
    static func section(
        topic: String?, startMs: Int, endMs: Int, estimatedTime: Bool, text: String, paragraphStarts: [String]
    ) -> String {
        let title = topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let safeTitle = title.isEmpty || title.contains(where: \.isNewline)
            ? "会议实录" : String(title.prefix(48))
        let sentences = pieces(text, pattern: #"[^。！？!?；;\n]+[。！？!?；;]*|[。！？!?；;]+"#)
            .filter { !["嗯。", "啊。", "呃。", "嗯", "啊", "呃"].contains($0) }
            .flatMap { sentence in
                sentence.count > 200 ? pieces(sentence, pattern: #"[^，、,]+[，、,]*|[，、,]+"#) : [sentence]
            }
        var blocks: [String] = []
        var paragraph: [String] = []
        var length = 0
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(paragraph.joined())
            paragraph.removeAll(keepingCapacity: true)
            length = 0
        }
        for sentence in sentences {
            let matchesBreak = paragraphStarts.contains { !$0.isEmpty && sentence.hasPrefix($0) }
            if paragraph.count == 5 || length + sentence.count > 230 || paragraph.count >= 3 && matchesBreak {
                flushParagraph()
            }
            if sentence.range(of: #"^第[一二三四五六七八九十]+[步项点、]"#, options: .regularExpression) != nil {
                flushParagraph()
                blocks.append("- " + sentence)
            } else if sentence.hasPrefix("结论：") || sentence.hasPrefix("明确结论：") {
                flushParagraph()
                blocks.append("**" + sentence + "**")
            } else {
                paragraph.append(sentence)
                length += sentence.count
            }
        }
        flushParagraph()
        let qualifier = estimatedTime ? "约 " : ""
        return (["### \(safeTitle)（\(qualifier)\(time(startMs))–\(time(endMs))）"] + blocks).joined(separator: "\n\n")
    }

    private static func pieces(_ text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [text] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let part = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            return part.isEmpty ? nil : part
        }
    }

    private static func time(_ milliseconds: Int) -> String {
        let seconds = max(0, milliseconds / 1_000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
