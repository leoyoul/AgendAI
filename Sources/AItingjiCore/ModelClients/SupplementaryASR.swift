import Foundation

public enum SupplementaryASR {
    public static let sourceID = "supplementary-m4-asr"
    public static let model = "Qwen3-ASR-1.7B-8bit"

    public static func configuredSource() -> ModelSource {
        ModelSource(id: sourceID, type: .supplementaryASR, name: "补充转写",
                    baseURL: "", selectedModel: model, enabled: false)
    }

    public static func session(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    public static func serviceURL(_ baseURL: String) -> URL? {
        guard let components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return components.url
    }

    public static func resolve(_ source: ModelSource) async throws -> ModelSource {
        guard let endpoint = serviceURL(source.baseURL) else { throw URLError(.badURL) }
        let probe = session(timeout: 1.5)
        defer { probe.finishTasksAndInvalidate() }
        var request = URLRequest(url: endpoint.appendingPathComponent("models"), timeoutInterval: 1.5)
        request.setValue("Bearer \(source.apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await probe.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode(Models.self, from: data),
              list.data.contains(where: { $0.id == model }) else {
            throw URLError(.cannotConnectToHost)
        }
        var resolved = source
        resolved.baseURL = endpoint.absoluteString
        resolved.selectedModel = model
        return resolved
    }

    private struct Models: Decodable {
        struct Entry: Decodable { let id: String }
        let data: [Entry]
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
