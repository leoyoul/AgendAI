import Foundation

/// Schedules slices from all active transcription jobs on one primary and one supplementary lane.
public actor ASRSliceScheduler {
    public typealias Operation = @Sendable () async throws -> [ASRSegment]

    private struct Slice {
        let meeting: String
        let local: Operation
        var remote: Operation?
        let continuation: CheckedContinuation<[ASRSegment], Error>
        var localFailure: Result<[ASRSegment], Error>? = nil
    }

    private let hedgeDelay: Duration
    private let cooldown: Duration
    private let clock = ContinuousClock()
    private var retryAfter: ContinuousClock.Instant?
    private var slices: [UUID: Slice] = [:]
    private var pending: [UUID] = []
    private var local: (id: UUID, task: Task<Void, Never>)?
    private var remote: (id: UUID, task: Task<Void, Never>)?
    private var hedgeTimer: Task<Void, Never>?
    private var hedgeReady = false
    private var lastLocalMeeting: String?

    public init(hedgeDelay: Duration = .seconds(12), cooldown: Duration = .seconds(50)) {
        self.hedgeDelay = hedgeDelay
        self.cooldown = cooldown
    }

    public func run(meeting: String, local: @escaping Operation, remote: Operation?) async throws -> [ASRSegment] {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                slices[id] = Slice(meeting: meeting, local: local, remote: remote, continuation: continuation)
                pending.append(id)
                advance()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let slice = slices.removeValue(forKey: id) else { return }
        pending.removeAll { $0 == id }
        if local?.id == id { local?.task.cancel() }
        if remote?.id == id { remote?.task.cancel() }
        slice.continuation.resume(throwing: CancellationError())
        advance()
    }

    private func advance() {
        if local == nil {
            let next = pending.first { slices[$0]?.meeting != lastLocalMeeting } ?? pending.first
            if let next, let slice = slices[next] {
                lastLocalMeeting = slice.meeting
                start(next, operation: slice.local, supplementary: false)
            }
        }

        if remote == nil, retryAfter.map({ $0 <= clock.now }) ?? true {
            let eligible = pending.filter { slices[$0]?.remote != nil }
            let localMeeting = local.flatMap { slices[$0.id]?.meeting }
            let next = eligible.first { slices[$0]?.meeting != localMeeting } ?? eligible.first
            if let next, let operation = slices[next]?.remote {
                start(next, operation: operation, supplementary: true)
            }
        }

        if local == nil, hedgeReady, let id = remote?.id, let slice = slices[id], slice.localFailure == nil {
            start(id, operation: slice.local, supplementary: false)
        }
    }

    private func start(_ id: UUID, operation: @escaping Operation, supplementary: Bool) {
        pending.removeAll { $0 == id }
        let task = Task {
            let result: Result<[ASRSegment], Error>
            do {
                let segments = try await operation()
                if supplementary && segments.isEmpty { throw ASRClientError.missingText }
                result = .success(segments)
            } catch {
                result = .failure(error)
            }
            finish(id, result: result, supplementary: supplementary)
        }
        if supplementary {
            remote = (id, task)
            hedgeReady = false
            hedgeTimer = Task { [hedgeDelay] in
                do { try await Task.sleep(for: hedgeDelay) } catch { return }
                guard remote?.id == id else { return }
                hedgeReady = true
                advance()
            }
        } else {
            local = (id, task)
        }
    }

    private func finish(_ id: UUID, result: Result<[ASRSegment], Error>, supplementary: Bool) {
        if supplementary {
            remote = nil
            hedgeTimer?.cancel()
            hedgeTimer = nil
            hedgeReady = false
        } else {
            local = nil
        }
        if let slice = slices[id] {
            switch result {
            case .failure where supplementary:
                retryAfter = clock.now.advanced(by: cooldown)
                slices[id]?.remote = nil
                if let localFailure = slice.localFailure {
                    slices[id] = nil
                    slice.continuation.resume(with: localFailure)
                } else if local?.id != id {
                    pending.insert(id, at: 0)
                }
            case .failure where remote?.id == id:
                // The live supplementary attempt can still complete the slice.
                slices[id]?.localFailure = result
                hedgeReady = false
            default:
                slices[id] = nil
                if local?.id == id { local?.task.cancel() }
                if remote?.id == id {
                    retryAfter = clock.now.advanced(by: cooldown)
                    remote?.task.cancel()
                }
                slice.continuation.resume(with: result)
            }
        }
        advance()
    }
}
