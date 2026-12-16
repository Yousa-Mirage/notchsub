import Foundation
import Network

/// Reports whether the system has a usable network path (`NWPathMonitor`). Only changes are reported; the first report is
/// the state at start.
///
/// A satisfied path doesn't prove the internet works (captive portals, VPN problems), so it is only a hint for when to try
/// again; the request that follows decides.
final class NetworkPathMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var last: Bool?

    /// `onChange` is called on a private queue.
    func start(_ onChange: @escaping @Sendable (_ available: Bool) -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let available = path.status == .satisfied
            let changed = lock.withLock {
                defer { self.last = available }
                return self.last != available
            }
            if changed { onChange(available) }
        }
        monitor.start(queue: DispatchQueue(label: "com.notchsub.network-path"))
    }

    deinit {
        monitor.cancel()
    }
}
