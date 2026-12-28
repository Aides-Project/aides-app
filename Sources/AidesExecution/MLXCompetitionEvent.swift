#if DEBUG
/// Opt-in process-local markers for the synthetic Home competition runner.
/// No user content, identifiers or persistent global observer.
package enum MLXCompetitionEvent: Sendable {
    case queued(Int)
    case preempt
    case acquired
    case weights(Int64, Int64)
    case loaded
    case prefill(Int)
    case generated(Int)
    case visible
    case completion(Int, Int, cancelled: Bool)

    @TaskLocal package static var report: (@Sendable (MLXCompetitionEvent) -> Void)?
}
#endif
