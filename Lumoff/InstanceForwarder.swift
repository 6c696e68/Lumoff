import AppKit

/// Keeps one working copy of Lumoff. macOS can start a second copy when the app
/// exists in two places; that copy hands its URL to the first one.
@MainActor
final class InstanceForwarder {
    private static let commandName = Notification.Name("app.lumoff.mac.command")
    private var observer: NSObjectProtocol?

    /// True when a copy that started earlier is already running.
    let isSecondary: Bool

    init() {
        let current = NSRunningApplication.current
        let others = NSRunningApplication
            .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != current.processIdentifier && !$0.isTerminated }
        isSecondary = others.contains { other in
            Self.startedEarlier(
                (other.launchDate, other.processIdentifier),
                than: (current.launchDate, current.processIdentifier)
            )
        }
    }

    /// Orders two copies by launch date, then by process ID, so exactly one is first.
    nonisolated static func startedEarlier(_ lhs: (Date?, pid_t), than rhs: (Date?, pid_t)) -> Bool {
        let left = lhs.0 ?? .distantFuture
        let right = rhs.0 ?? .distantFuture
        return left == right ? lhs.1 < rhs.1 : left < right
    }

    func forward(_ url: URL) {
        DistributedNotificationCenter.default().postNotificationName(
            Self.commandName, object: url.absoluteString, userInfo: nil, deliverImmediately: true
        )
    }

    func receive(_ handler: @escaping @MainActor (LumoffCommand) -> Void) {
        guard observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.commandName, object: nil, queue: .main
        ) { notification in
            guard let text = notification.object as? String,
                  let url = URL(string: text),
                  let command = LumoffCommand(url: url) else { return }
            MainActor.assumeIsolated { handler(command) }
        }
    }
}
