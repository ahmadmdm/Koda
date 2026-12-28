import Foundation
import Network
import Observation

/// The current network path, so screens can show saved content instantly and refresh when the
/// connection comes back instead of leaving an error on screen.
@MainActor
@Observable
final class NetworkStatus {
    static let shared = NetworkStatus()

    private(set) var isOnline = true
    private(set) var isExpensive = false
    private(set) var isConstrained = false
    private(set) var isWiFi = false
    /// Bumped on every path change (Wi-Fi ↔ mobile, a rejoin, airplane mode off): a screen
    /// waiting to retry after a refusal watches this, since the verdict was on the old address.
    private(set) var generation = 0

    @ObservationIgnored private var lastPath: NWPath?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let queue = DispatchQueue(label: "com.koda.network")

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let expensive = path.isExpensive
            let wifi = path.usesInterfaceType(.wifi)
            AppLog.event(.network, "path \(path.status) wifi=\(wifi) cellular=\(path.usesInterfaceType(.cellular)) expensive=\(expensive) constrained=\(path.isConstrained)")
            Task { @MainActor in
                if let previous = self?.lastPath, previous != path {
                    InnerTube.shared.networkDidChange()
                    self?.generation &+= 1
                }
                self?.lastPath = path
                self?.isOnline = online
                self?.isExpensive = expensive
                self?.isConstrained = path.isConstrained
                self?.isWiFi = wifi
            }
        }
        monitor.start(queue: queue)
    }
}
