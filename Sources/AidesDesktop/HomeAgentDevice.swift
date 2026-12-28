import AidesCore
import AppKit

/// Only the live desktop supplies system centers. A device transition can
/// invalidate a projection even if the host revision has not changed.
@MainActor
struct HomeAgentDevice {
    let application: NotificationCenter
    let workspace: NotificationCenter
    let interactive: @MainActor () -> Bool
    let now: @MainActor () -> Date

    static var system: Self {
        Self(application: .default, workspace: NSWorkspace.shared.notificationCenter,
             interactive: { AppleDesktopSession.current == .interactive }, now: { .now })
    }

    enum Barrier: Sendable { case sleep, display, session }
    enum Event: Sendable {
        case suspend(Barrier), resume(Barrier), recheck, verify
    }

    /// Observe on the main queue so a sleep signal masks the UI before a
    /// pending network response can be applied. Lifetime follows the lease.
    final class Observers {
        private var tokens = [(NotificationCenter, NSObjectProtocol)]()

        @MainActor func add(_ center: NotificationCenter, _ name: Notification.Name,
                            action: @escaping @MainActor @Sendable () -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { action() }
            }
            tokens.append((center, token))
        }

        deinit {
            for (center, token) in tokens { center.removeObserver(token) }
        }
    }

    func observe(_ handle: @escaping @MainActor @Sendable (Event) -> Void) -> Observers {
        let observations = Observers()
        observations.add(workspace, NSWorkspace.willSleepNotification) { handle(.suspend(.sleep)) }
        observations.add(workspace, NSWorkspace.didWakeNotification) { handle(.resume(.sleep)) }
        observations.add(workspace, NSWorkspace.screensDidSleepNotification) { handle(.suspend(.display)) }
        observations.add(workspace, NSWorkspace.screensDidWakeNotification) { handle(.resume(.display)) }
        observations.add(workspace, NSWorkspace.sessionDidResignActiveNotification) { handle(.suspend(.session)) }
        observations.add(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { handle(.resume(.session)) }
        observations.add(application, NSApplication.didResignActiveNotification) { handle(.verify) }
        observations.add(application, NSApplication.didBecomeActiveNotification) { handle(.recheck) }
        observations.add(application, .NSSystemTimeZoneDidChange) { handle(.recheck) }
        observations.add(application, .NSSystemClockDidChange) { handle(.recheck) }
        return observations
    }
}
