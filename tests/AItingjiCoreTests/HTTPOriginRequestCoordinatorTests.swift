import AItingjiCore
import Foundation
import Testing

private actor RequestGate {
    var arrivals: Set<String> = []
    var waiters: [CheckedContinuation<Void, Never>] = []

    func block(_ id: String) async {
        arrivals.insert(id)
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        let snapshot = waiters
        waiters.removeAll()
        for waiter in snapshot { waiter.resume() }
    }
}

@Test("Cancelling a waiting HTTP request removes it before the active request completes")
func cancellingWaitingRequestReleasesItImmediately() async throws {
    let coordinator = HTTPOriginRequestCoordinator()
    let gate = RequestGate()
    let url = try #require(URL(string: "http://127.0.0.1:18001/v1/audio/transcriptions"))
    let a = Task { try await coordinator.perform(for: url) { await gate.block("A") } }
    while await gate.arrivals.isEmpty { await Task.yield() }
    let b = Task { try await coordinator.perform(for: url) { Issue.record("B should never execute") } }
    try await Task.sleep(for: .milliseconds(20))
    b.cancel()
    await #expect(throws: CancellationError.self) { try await b.value }
    #expect(await gate.arrivals == ["A"])
    await gate.release()
    try await a.value
    let c = try await coordinator.perform(for: url) { "C" }
    #expect(c == "C")
}
