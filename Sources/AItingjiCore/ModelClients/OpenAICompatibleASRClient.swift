import Foundation

public enum ASRClientError: Error, Equatable, Sendable {
    case missingModel
    case invalidBaseURL
    case invalidResponseStatus(Int, String)
    case missingText
}

public struct OpenAICompatibleASRClient<Uploader: HTTPDataUploading>: ASRClient {
    public var source: ModelSource
    public var uploader: Uploader

    public init(source: ModelSource, uploader: Uploader) {
        self.source = source
        self.uploader = uploader
    }

    public func transcribe(chunk: AudioChunk) async throws -> ASRSegment {
        let wavData = WAVEncoder.encode(chunk: chunk)
        let decoded = try await uploadWAVData(wavData, filename: "chunk-\(chunk.sequence).wav")
        guard let text = decoded.resolvedText else {
            throw ASRClientError.missingText
        }
        return ASRSegment(startMs: chunk.startMs, endMs: chunk.endMs, text: text)
    }

    /// 将完整录音 WAV 一次性上传至 OpenAI 兼容转写接口。
    /// 若接口返回带 `start`/`end` 时间戳的 `segments`，会自动拆分为多个片段；
    /// 否则回退为覆盖整段录音时长的单段转写文本。
    public func transcribeAudioFile(at fileURL: URL, durationMs: Int) async throws -> [ASRSegment] {
        let wavData = try Data(contentsOf: fileURL)
        let filename = fileURL.lastPathComponent.isEmpty ? "recording.wav" : fileURL.lastPathComponent
        let decoded = try await uploadWAVData(wavData, filename: filename)
        guard let segments = decoded.resolvedSegments(fallbackDurationMs: durationMs) else {
            throw ASRClientError.missingText
        }
        return segments
    }

    private func uploadWAVData(_ wavData: Data, filename: String) async throws -> TranscriptionResponse {
        guard let model = source.selectedModel, !model.isEmpty else {
            throw ASRClientError.missingModel
        }
        guard let url = URL(string: source.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/audio/transcriptions") else {
            throw ASRClientError.invalidBaseURL
        }

        let boundary = "AItingjiBoundary-\(UUID().uuidString)"
        let body = MultipartFormData(boundary: boundary)
            .addingField(name: "model", value: model)
            .addingField(name: "language", value: "zh")
            .addingField(name: "temperature", value: "0")
            .addingField(name: "response_format", value: "json")
            .addingFile(
                name: "file",
                filename: filename,
                contentType: "audio/wav",
                data: wavData
            )
            .data()

        var headers = ["Content-Type": "multipart/form-data; boundary=\(boundary)"]
        if !source.apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(source.apiKey)"
        }

        let response = try await uploader.upload(
            request: HTTPUploadRequest(url: url, headers: headers, body: body)
        )
        guard (200..<300).contains(response.statusCode) else {
            let message = String(decoding: response.data, as: UTF8.self)
            throw ASRClientError.invalidResponseStatus(response.statusCode, message)
        }

        return try JSONDecoder().decode(TranscriptionResponse.self, from: response.data)
    }
}

private struct TranscriptionResponse: Decodable {
    var text: String?
    var segments: [TranscriptionResponseSegment]?

    var resolvedText: String? {
        if let text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
            if let segmentText = joinedSegmentText {
                return segmentText
            }
            return ""
        }
        return joinedSegmentText
    }

    func resolvedSegments(fallbackDurationMs: Int) -> [ASRSegment]? {
        let clampedFallbackEndMs = max(0, fallbackDurationMs)

        if let rawSegments = segments {
            let nonEmptySegments = rawSegments.compactMap { segment -> (text: String, start: Double?, end: Double?)? in
                guard let trimmed = segment.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else {
                    return nil
                }
                let validStart = segment.start.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                let validEnd = segment.end.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                return (trimmed, validStart, validEnd)
            }

            let hasUsableTimestamps = nonEmptySegments.contains { $0.start != nil || $0.end != nil }
            if hasUsableTimestamps && !nonEmptySegments.isEmpty {
                var result: [ASRSegment] = []
                result.reserveCapacity(nonEmptySegments.count)
                var previousEndMs = 0

                for (index, item) in nonEmptySegments.enumerated() {
                    let startMs: Int
                    if let start = item.start {
                        startMs = max(0, Int((start * 1_000).rounded()))
                    } else {
                        startMs = previousEndMs
                    }

                    let rawEndMs: Int
                    if let end = item.end {
                        rawEndMs = Int((end * 1_000).rounded())
                    } else if index + 1 < nonEmptySegments.count,
                              let nextStart = nonEmptySegments[index + 1].start {
                        rawEndMs = Int((nextStart * 1_000).rounded())
                    } else {
                        rawEndMs = clampedFallbackEndMs
                    }

                    var endMs = max(startMs, rawEndMs)
                    if nonEmptySegments.count == 1 && startMs == 0 && endMs == 0 && clampedFallbackEndMs > 0 {
                        endMs = clampedFallbackEndMs
                    }
                    previousEndMs = endMs
                    result.append(ASRSegment(startMs: startMs, endMs: endMs, text: item.text))
                }
                return result
            }
        }

        guard let text = resolvedText else {
            return nil
        }
        guard !text.isEmpty else {
            return []
        }
        return [ASRSegment(startMs: 0, endMs: clampedFallbackEndMs, text: text)]
    }

    private var joinedSegmentText: String? {
        let parts = segments?
            .compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        guard !parts.isEmpty else {
            return nil
        }
        return parts.joined(separator: " ")
    }
}

private struct TranscriptionResponseSegment: Decodable {
    var text: String?
    var start: Double?
    var end: Double?
}

extension ASRClientError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingModel:
            return "ASR 模型未选择，请先选择模型。"
        case .invalidBaseURL:
            return "ASR 服务地址无效，请检查 baseURL。"
        case .invalidResponseStatus(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "ASR 服务返回错误 \(statusCode)。"
            }
            return "ASR 服务返回错误 \(statusCode)：\(trimmed)"
        case .missingText:
            return "ASR 返回格式缺少 text 字段。"
        }
    }
}
