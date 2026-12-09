import Foundation

public actor HTTPOriginRequestCoordinator {
    public static let shared = HTTPOriginRequestCoordinator()

    private struct Waiter {
        let id: UUID
        let limit: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private var active: [String: Int] = [:]
    private var waiting: [String: [Waiter]] = [:]

    public init() {}

    public func perform<Result: Sendable>(
        for url: URL,
        operation: @Sendable () async throws -> Result
    ) async throws -> Result {
        let path = url.path
        let channel: String
        let limit: Int
        if path.hasSuffix("/audio/transcriptions") {
            channel = "asr"
            limit = 1
        } else if path.hasSuffix("/chat/completions") || path.hasSuffix("/responses") {
            channel = "llm"
            limit = 4
        } else {
            channel = "other"
            limit = 1
        }
        return try await perform(key: Self.originKey(for: url) + "/" + channel, limit: limit, operation: operation)
    }

    public func perform<Result: Sendable>(
        key: String,
        limit: Int,
        operation: @Sendable () async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        if waiting[key, default: []].isEmpty && active[key, default: 0] < max(1, limit) {
            active[key, default: 0] += 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    waiting[key, default: []].append(Waiter(id: id, limit: max(1, limit), continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancel(key: key, id: id) }
            }
        }
        defer {
            active[key, default: 0] -= 1
            advance(key)
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func cancel(key: String, id: UUID) {
        guard let index = waiting[key]?.firstIndex(where: { $0.id == id }) else { return }
        waiting[key]?.remove(at: index).continuation.resume(throwing: CancellationError())
        advance(key)
    }

    private func advance(_ key: String) {
        while let first = waiting[key]?.first, active[key, default: 0] < first.limit {
            waiting[key]?.removeFirst()
            active[key, default: 0] += 1
            first.continuation.resume()
        }
        if waiting[key]?.isEmpty == true { waiting[key] = nil }
        if active[key] == 0 { active[key] = nil }
    }

    private static func originKey(for url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let defaultPort = scheme == "https" ? 443 : 80
        return "\(scheme)://\(host):\(url.port ?? defaultPort)"
    }
}
