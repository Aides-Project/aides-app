extension TaskProgress {
    /// Both the restart index and a live cursor must retain the same results.
    /// A direct answer can finish in three events, as can a short operation.
    package func needsProgressRow(hasOperations: Bool) -> Bool {
        status != .completed || sequence > 3 || hasOperations || operation != nil ||
            workers?.isEmpty == false || subagents?.isEmpty == false || missing > 0
    }
}
