import Foundation

public enum GlossaryCategory: String, CaseIterable, Identifiable, Sendable {
    case people, projects, terms, products, devices, locations, customers

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .people: "人"
        case .projects: "项目"
        case .terms: "事物"
        case .products: "产品"
        case .devices: "设备"
        case .locations: "地点"
        case .customers: "客户"
        }
    }

    public init(storedValue: String) {
        let value = storedValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = Self(rawValue: value) ?? Self.allCases.first { $0.label == value } ?? .terms
    }
}

public enum GlossaryDocument {
    private struct Entry: Codable {
        var canonicalName: String
        var category: String
        var aliases: [String] = []
        var misheardHints: [String] = []
        var asrHotword: Bool = false
        var notes: String = ""
        var isActive: Bool = true

        enum CodingKeys: String, CodingKey {
            case canonicalName = "canonical_name", category, aliases, notes
            case misheardHints = "misheard_hints", asrHotword = "asr_hotword", isActive = "is_active"
        }

        init(_ entry: TerminologyEntry) {
            canonicalName = entry.canonicalName
            category = entry.category
            aliases = entry.aliases
            misheardHints = entry.misheardHints
            asrHotword = entry.asrHotword
            notes = entry.notes
            isActive = entry.isActive
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            canonicalName = try values.decode(String.self, forKey: .canonicalName)
            category = try values.decodeIfPresent(String.self, forKey: .category) ?? ""
            aliases = try values.decodeIfPresent([String].self, forKey: .aliases) ?? []
            misheardHints = try values.decodeIfPresent([String].self, forKey: .misheardHints) ?? []
            asrHotword = try values.decodeIfPresent(Bool.self, forKey: .asrHotword) ?? false
            notes = try values.decodeIfPresent(String.self, forKey: .notes) ?? ""
            isActive = try values.decodeIfPresent(Bool.self, forKey: .isActive) ?? true
        }
    }

    private struct Document: Codable {
        var entries: [Entry]
    }

    public static func decode(_ data: Data) throws -> [TerminologyEntry] {
        try JSONDecoder().decode(Document.self, from: data).entries.map { entry in
            let name = entry.canonicalName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            return TerminologyEntry(
                id: UUID().uuidString,
                canonicalName: name,
                aliases: cleaned(entry.aliases, excluding: name),
                category: GlossaryCategory(storedValue: entry.category).rawValue,
                notes: entry.notes,
                isActive: entry.isActive,
                misheardHints: cleaned(entry.misheardHints, excluding: name),
                asrHotword: entry.asrHotword
            )
        }
    }

    public static func encode(_ entries: [TerminologyEntry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Document(entries: entries.map(Entry.init)))
    }

    private static func cleaned(_ values: [String], excluding name: String) -> [String] {
        var seen: Set<String> = [name.lowercased()]
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}

public enum GlossarySeed {
    public static let appliedKey = "glossary_seed_v1_applied"

    public static func apply(to database: Database, data: Data? = nil) throws {
        let settings = AppSettingRepository(database: database)
        let terminology = TerminologyRepository(database: database)
        try database.transaction {
            guard try settings.get(appliedKey) != "1" else { return }
            let entries = try GlossaryDocument.decode(data ?? bundledData())
            let existing = Dictionary(grouping: try terminology.list()) { $0.canonicalName.lowercased() }
            for entry in entries {
                let matches = existing[entry.canonicalName.lowercased(), default: []]
                if matches.isEmpty {
                    try terminology.upsert(entry)
                } else {
                    for original in matches {
                        var updated = original
                        if updated.category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            updated.category = entry.category
                        }
                        if updated.misheardHints.isEmpty { updated.misheardHints = entry.misheardHints }
                        // The migration's zero default marks previously unconfigured hotwords.
                        updated.asrHotword = updated.asrHotword || entry.asrHotword
                        if updated != original { try terminology.upsert(updated) }
                    }
                }
            }
            try settings.set(appliedKey, value: "1")
        }
    }

    private static func bundledData() throws -> Data {
        if let packagedURL = Bundle.main.url(forResource: "curated-master-glossary", withExtension: "json") {
            return try Data(contentsOf: packagedURL)
        }
        guard let url = Bundle.module.url(forResource: "curated-master-glossary", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try Data(contentsOf: url)
    }
}
