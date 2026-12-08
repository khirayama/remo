import Combine
import Foundation
import Network

extension Notification.Name {
    /// Posted when the device goes from offline back to online, so cached
    /// failures (place names) can be retried.
    static let remoConnectivityRestored = Notification.Name("remo.connectivityRestored")
}

/// Whether the device currently has a usable network path.
///
/// Location capture does not need this: Core Location records fixes from GNSS
/// while the device is offline or in airplane mode. The monitor exists so the
/// UI can say that recording continues on GPS alone, and so geocoder failures
/// can be retried once the network returns.
@MainActor
final class ConnectivityMonitor: ObservableObject {
    static let shared = ConnectivityMonitor()

    @Published private(set) var isOnline = true

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.remo.connectivity")
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.update(isOnline: online)
            }
        }
        monitor.start(queue: queue)
    }

    private func update(isOnline online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        if online { NotificationCenter.default.post(name: .remoConnectivityRestored, object: nil) }
    }

    deinit { monitor.cancel() }
}
