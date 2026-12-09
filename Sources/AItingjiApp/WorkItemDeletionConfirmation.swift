import AItingjiCore

struct WorkItemDeletionConfirmation {
    var ids: Set<WorkItem.ID> = []
    var isPresented = false

    mutating func request(_ ids: Set<WorkItem.ID>) {
        self.ids = ids
        isPresented = !ids.isEmpty
    }

    mutating func cancel() {
        ids.removeAll()
        isPresented = false
    }

    mutating func confirm(_ delete: (Set<WorkItem.ID>) -> Bool) -> Bool {
        guard !ids.isEmpty, delete(ids) else { return false }
        cancel()
        return true
    }
}
