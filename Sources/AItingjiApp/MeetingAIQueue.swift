import AItingjiCore
import Foundation
import Observation

enum MeetingAIStage: Equatable {
    case transcription, organization, minutes

    var isLLM: Bool { self != .transcription }
}

enum MeetingAIStatus: Equatable {
    case idle, queued(Int), running, cancelling, failed(String), completed

    var activeLabel: String? {
        switch self {
        case .queued(let position): "排队中（第 \(position) 位）"
        case .cancelling: "正在取消…"
        default: nil
        }
    }
}

@MainActor @Observable
final class MeetingAIQueue {
    private struct Job {
        let stage: MeetingAIStage
        let task: Task<Void, Never>
        let start: AsyncStream<Void>.Continuation
    }

    private var jobs: [Meeting.ID: Job] = [:]
    private var pending: [Meeting.ID] = []
    private var running: Set<Meeting.ID> = []
    private var cancelling: Set<Meeting.ID> = []
    private var results: [Meeting.ID: [MeetingAIStage: MeetingAIStatus]] = [:]

    isolated deinit {
        for job in jobs.values {
            job.start.finish()
            job.task.cancel()
        }
    }

    var transcriptionCapacity = 1

    var isActive: Bool { !jobs.isEmpty }
    func stage(for id: Meeting.ID) -> MeetingAIStage? { jobs[id]?.stage }
    func ids(for stage: MeetingAIStage) -> Set<Meeting.ID> {
        Set(jobs.keys.filter { jobs[$0]?.stage == stage })
    }

    func status(for id: Meeting.ID, stage: MeetingAIStage) -> MeetingAIStatus {
        guard jobs[id]?.stage == stage else { return results[id]?[stage] ?? .idle }
        if cancelling.contains(id) { return .cancelling }
        if running.contains(id) { return .running }
        let lane = pending.filter { jobs[$0]?.stage.isLLM == stage.isLLM }
        return lane.firstIndex(of: id).map { .queued($0 + 1) } ?? .idle
    }

    @discardableResult
    func submit(
        _ id: Meeting.ID,
        stage: MeetingAIStage,
        operation: @escaping @MainActor () async -> MeetingAIStatus
    ) -> Task<Void, Never>? {
        guard jobs[id] == nil else { return nil }
        let (signal, start) = AsyncStream<Void>.makeStream()
        let task = Task { [weak self] in
            var iterator = signal.makeAsyncIterator()
            let admitted = await iterator.next() != nil
            guard let self else { return }
            let result: MeetingAIStatus
            if admitted && !Task.isCancelled {
                result = await operation()
            } else {
                result = .idle
            }
            results[id, default: [:]][stage] = result
            running.remove(id)
            cancelling.remove(id)
            pending.removeAll { $0 == id }
            jobs[id] = nil
            advance()
        }
        jobs[id] = Job(stage: stage, task: task, start: start)
        pending.append(id)
        advance()
        return task
    }

    func cancel(_ id: Meeting.ID, matching task: Task<Void, Never>? = nil) {
        guard let job = jobs[id], task == nil || task == job.task,
              cancelling.insert(id).inserted else { return }
        pending.removeAll { $0 == id }
        job.start.finish()
        job.task.cancel()
        advance()
    }

    func wait(for id: Meeting.ID) async {
        await jobs[id]?.task.value
    }

    private func advance() {
        for llm in [false, true] {
            let capacity = llm ? 4 : transcriptionCapacity
            let occupied = running.count { jobs[$0]?.stage.isLLM == llm }
            let admitted = pending.filter { jobs[$0]?.stage.isLLM == llm }.prefix(max(0, capacity - occupied))
            for id in admitted {
                pending.removeAll { $0 == id }
                running.insert(id)
                jobs[id]?.start.yield(())
                jobs[id]?.start.finish()
            }
        }
    }
}
