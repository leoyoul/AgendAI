import AItingjiCore
import XCTest
@testable import AItingjiApp

final class WorkItemDeletionConfirmationTests: XCTestCase {
    func testRequestWaitsForConfirmationAndDeletesOnlyRequestedItems() {
        var confirmation = WorkItemDeletionConfirmation()
        var remaining: Set<WorkItem.ID> = ["selected", "other"]

        confirmation.request(["selected"])

        XCTAssertTrue(confirmation.isPresented)
        XCTAssertEqual(remaining, ["selected", "other"])
        XCTAssertTrue(confirmation.confirm { ids in
            remaining.subtract(ids)
            return true
        })
        XCTAssertEqual(remaining, ["other"])
        XCTAssertTrue(confirmation.ids.isEmpty)
        XCTAssertFalse(confirmation.isPresented)
    }

    func testCancelCannotDeleteEvenIfConfirmationArrivesLater() {
        var confirmation = WorkItemDeletionConfirmation()
        var remaining: Set<WorkItem.ID> = ["one", "two"]
        confirmation.request(remaining)
        confirmation.cancel()

        XCTAssertFalse(confirmation.confirm { ids in
            remaining.subtract(ids)
            return true
        })
        XCTAssertEqual(remaining, ["one", "two"])
        XCTAssertFalse(confirmation.isPresented)
    }

    func testNewRequestReplacesPreviousTargets() {
        var confirmation = WorkItemDeletionConfirmation()
        var deleted: Set<WorkItem.ID> = []
        confirmation.request(["old"])
        confirmation.request(["new", "second"])

        XCTAssertTrue(confirmation.confirm { ids in
            deleted = ids
            return true
        })
        XCTAssertEqual(deleted, ["new", "second"])
    }

    func testFailedDeletionDoesNotReportSuccessOrForgetTargets() {
        var confirmation = WorkItemDeletionConfirmation()
        confirmation.request(["one"])

        XCTAssertFalse(confirmation.confirm { _ in false })
        XCTAssertEqual(confirmation.ids, ["one"])
    }

    func testEmptyRequestCannotDelete() {
        var confirmation = WorkItemDeletionConfirmation()
        var didDelete = false
        confirmation.request([])

        XCTAssertFalse(confirmation.isPresented)
        XCTAssertFalse(confirmation.confirm { _ in
            didDelete = true
            return true
        })
        XCTAssertFalse(didDelete)
    }
}
