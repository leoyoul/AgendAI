import Foundation

public enum ASRClientError: Error, Equatable, Sendable {
    case missingModel
    case invalidBaseURL
    case invalidResponseStatus(Int, String)
    case missingText
}

private struct AudioSliceTranscriptionError: LocalizedError {
    let index: Int
    let total: Int
    let underlying: any Error

    var errorDescription: String? {
        "第 \(index)/\(total) 段转写失败：\(underlying.localizedDescription)"
    }
}

private struct ASRSliceWork: Sendable {
    let track: Int
    let index: Int
    let file: WAVAudioSegmentReader.UploadFile
    let frames: Range<UInt64>
}

public struct OpenAICompatibleASRClient<Uploader: HTTPDataUploading>: ASRClient {
    private static var maximumSliceBytes: Int { 20_000_000 }
    private static var maximumSliceSeconds: UInt64 { 300 }
    public var source: ModelSource
    public var uploader: Uploader
    public let hotwordPrompt: String
    private let retryUploads: Bool
    private let onHotwordEvent: (@Sendable (String) async -> Void)?

    public init(
        source: ModelSource,
        uploader: Uploader,
        hotwordPrompt: String = "",
        retryUploads: Bool = true,
        onHotwordEvent: (@Sendable (String) async -> Void)? = nil
    ) {
        self.source = source
        self.uploader = uploader
        self.retryUploads = retryUploads
        self.hotwordPrompt = hotwordPrompt.unicodeScalars.count <= ASRHotwordPromptBuilder.hardLimit ? hotwordPrompt : ""
        self.onHotwordEvent = onHotwordEvent
    }

    public func transcribe(chunk: AudioChunk) async throws -> ASRSegment {
        let wavData = WAVEncoder.encode(chunk: chunk)
        let quiet = !hotwordPrompt.isEmpty && PCMAudioLevel(pcm: wavData.dropFirst(WAVEncoder.headerByteCount)).isQuiet
        let decoded = try await transcribeWAV(wavData, quiet: quiet, filename: "chunk-\(chunk.sequence).wav", format: "json")
        guard let text = decoded.resolvedText else {
            throw ASRClientError.missingText
        }
        return ASRSegment(startMs: chunk.startMs, endMs: chunk.endMs, text: text)
    }

    public func transcribeAudioFile(
        at fileURL: URL,
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [ASRSegment] {
        let file = try WAVAudioSegmentReader.UploadFile(url: fileURL)
        let sliceFrames = min(
            file.sampleRate * Self.maximumSliceSeconds,
            UInt64((Self.maximumSliceBytes - WAVEncoder.headerByteCount) / 2)
        )
        let count = Int((file.frameCount + sliceFrames - 1) / sliceFrames)
        var result: [ASRSegment] = []
        for index in 0..<count {
            try Task.checkCancellation()
            await progress?(index + 1, count)
            let start = UInt64(index) * sliceFrames
            let end = min(start + sliceFrames, file.frameCount)
            do {
                result += try await transcribeFrames(start..<end, from: file, filename: "recording-\(index + 1).wav")
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                throw AudioSliceTranscriptionError(index: index + 1, total: count, underlying: error)
            }
        }
        return result
    }

    public func transcribeAudioFiles(
        at urls: [URL],
        meeting: String,
        scheduler: ASRSliceScheduler,
        supplement: ModelSource?,
        resolveSupplement: @escaping @Sendable (ModelSource) async throws -> ModelSource = SupplementaryASR.resolve,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void
    ) async throws -> [[ASRSegment]] {
        var work: [ASRSliceWork] = []
        for (track, url) in urls.enumerated() {
            let file = try WAVAudioSegmentReader.UploadFile(url: url)
            let size = min(file.sampleRate * Self.maximumSliceSeconds,
                           UInt64((Self.maximumSliceBytes - WAVEncoder.headerByteCount) / 2))
            var start: UInt64 = 0
            var index = 0
            while start < file.frameCount {
                let end = min(start + size, file.frameCount)
                work.append(ASRSliceWork(track: track, index: index, file: file, frames: start..<end))
                start = end
                index += 1
            }
        }

        let total = work.count
        await progress(0, total)
        return try await withThrowingTaskGroup(of: (Int, [ASRSegment]).self) { group in
            for (position, slice) in work.enumerated() {
                group.addTask {
                    let filename = "recording-\(slice.index + 1).wav"
                    let remote: ASRSliceScheduler.Operation?
                    if let supplement {
                        remote = {
                            let source = try await resolveSupplement(supplement)
                            let seconds = Double(slice.frames.count) / Double(slice.file.sampleRate)
                            let timeout = max(30, min(75, seconds * 0.4 + 20))
                            let session = SupplementaryASR.session(timeout: timeout)
                            defer { session.finishTasksAndInvalidate() }
                            return try await withThrowingTaskGroup(of: [ASRSegment].self) { race in
                                race.addTask {
                                    try await OpenAICompatibleASRClient<URLSessionDataUploader>(
                                        source: source, uploader: URLSessionDataUploader(session: session),
                                        hotwordPrompt: hotwordPrompt, retryUploads: false, onHotwordEvent: onHotwordEvent
                                    ).transcribeFrames(slice.frames, from: slice.file, filename: filename)
                                }
                                race.addTask {
                                    try await Task.sleep(for: .seconds(timeout))
                                    throw URLError(.timedOut)
                                }
                                defer { race.cancelAll() }
                                guard let segments = try await race.next() else { throw CancellationError() }
                                return segments
                            }
                        }
                    } else {
                        remote = nil
                    }
                    do {
                        let segments = try await scheduler.run(meeting: meeting, local: {
                            try await transcribeFrames(slice.frames, from: slice.file, filename: filename)
                        }, remote: remote)
                        return (position, segments)
                    } catch {
                        try Task.checkCancellation()
                        throw AudioSliceTranscriptionError(index: position + 1, total: total, underlying: error)
                    }
                }
            }
            var results = Array(repeating: [ASRSegment](), count: work.count)
            var completed = 0
            for try await (position, segments) in group {
                results[position] = segments
                completed += 1
                await progress(completed, work.count)
            }

            var tracks = Array(repeating: [ASRSegment](), count: urls.count)
            for (position, slice) in work.enumerated() {
                tracks[slice.track] += results[position]
            }
            return tracks
        }
    }

    private func transcribeFrames(
        _ frames: Range<UInt64>,
        from file: WAVAudioSegmentReader.UploadFile,
        filename: String
    ) async throws -> [ASRSegment] {
        try Task.checkCancellation()
        let decoded: TranscriptionResponse
        do {
            let format = source.selectedModel?.lowercased() == "whisper-1" ? "verbose_json" : "json"
            let (wav, level) = try file.wavData(for: frames, measureLevel: !hotwordPrompt.isEmpty)
            decoded = try await transcribeWAV(wav, quiet: level?.isQuiet == true, filename: filename, format: format)
        } catch ASRClientError.invalidResponseStatus(413, _) where retryUploads && UInt64(frames.count) > file.sampleRate * 2 {
            let midpoint = frames.lowerBound + UInt64(frames.count) / 2
            let first = try await transcribeFrames(frames.lowerBound..<midpoint, from: file, filename: filename)
            let second = try await transcribeFrames(midpoint..<frames.upperBound, from: file, filename: filename)
            return first + second
        }
        let start = file.milliseconds(at: frames.lowerBound)
        let duration = file.milliseconds(at: frames.upperBound) - start
        guard let segments = decoded.resolvedSegments(fallbackDurationMs: duration) else {
            throw ASRClientError.missingText
        }
        return segments.map {
            ASRSegment(startMs: start + $0.startMs, endMs: start + $0.endMs, text: $0.text)
        }
    }

    private func transcribeWAV(_ wav: Data, quiet: Bool, filename: String, format: String) async throws -> TranscriptionResponse {
        if quiet && !hotwordPrompt.isEmpty {
            await onHotwordEvent?("ASR 热词已跳过：\(filename) 为静音或低电平。")
        }
        let prompt = quiet || hotwordPrompt.isEmpty ? nil : hotwordPrompt
        let result = try await uploadWAVData(wav, filename: filename, responseFormat: format, prompt: prompt)
        if let prompt {
            let outputs = [result.resolvedText, result.joinedSegmentText].compactMap { $0 }
            if outputs.contains(where: { ASRHotwordPromptBuilder.isEcho($0, of: prompt) }) {
                await onHotwordEvent?("ASR 热词复读已拦截：\(filename) 改为无热词重试。")
                return try await uploadWAVData(wav, filename: filename, responseFormat: format, prompt: nil)
            }
        }
        return result
    }

    private func uploadWAVData(
        _ wavData: Data, filename: String, responseFormat: String, prompt: String?
    ) async throws -> TranscriptionResponse {
        guard let model = source.selectedModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
            throw ASRClientError.missingModel
        }
        let base = source.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: base),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty else {
            throw ASRClientError.invalidBaseURL
        }
        components.path = "/" + [components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")), "audio/transcriptions"]
            .filter { !$0.isEmpty }.joined(separator: "/")
        guard let url = components.url else { throw ASRClientError.invalidBaseURL }

        let boundary = "AItingjiBoundary-\(UUID().uuidString)"
        var fields = MultipartFormData(boundary: boundary)
            .addingField(name: "model", value: model)
            .addingField(name: "language", value: "zh")
            .addingField(name: "temperature", value: "0")
            .addingField(name: "response_format", value: responseFormat)
        if let prompt { fields = fields.addingField(name: "prompt", value: prompt) }
        let body = fields.addingFile(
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

        let request = HTTPUploadRequest(url: url, headers: headers, body: body)
        let response = try await (retryUploads ? uploadWithRetry(request) : uploadOnce(request))
        return try JSONDecoder().decode(TranscriptionResponse.self, from: response.data)
    }

    private func uploadWithRetry(_ request: HTTPUploadRequest) async throws -> HTTPUploadResponse {
        for delay in [1, 2] {
            do {
                return try await uploadOnce(request)
            } catch where Self.isRetryable(error) {
                try await Task.sleep(for: .seconds(delay))
            }
        }
        return try await uploadOnce(request)
    }

    private func uploadOnce(_ request: HTTPUploadRequest) async throws -> HTTPUploadResponse {
        try Task.checkCancellation()
        let response = try await uploader.upload(request: request)
        try Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else {
            let message = String(decoding: response.data, as: UTF8.self)
            throw ASRClientError.invalidResponseStatus(response.statusCode, message)
        }
        return response
    }

    private static func isRetryable(_ error: any Error) -> Bool {
        if case ASRClientError.invalidResponseStatus(let status, _) = error {
            return status == 408 || status == 429 || (500...599).contains(status)
        }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .resourceUnavailable:
            return true
        default:
            return false
        }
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
        func milliseconds(_ seconds: Double) -> Int {
            Int(min(Double(clampedFallbackEndMs), seconds * 1_000).rounded())
        }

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
                        startMs = milliseconds(start)
                    } else {
                        startMs = previousEndMs
                    }

                    let rawEndMs: Int
                    if let end = item.end {
                        rawEndMs = milliseconds(end)
                    } else if index + 1 < nonEmptySegments.count,
                              let nextStart = nonEmptySegments[index + 1].start {
                        rawEndMs = milliseconds(nextStart)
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

    var joinedSegmentText: String? {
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
