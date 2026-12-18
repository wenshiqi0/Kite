import Network

struct DefaultNetworkRoute: Equatable {
    let interfaces: [NWInterface]
    let gateways: Set<NWEndpoint>

    init(_ path: NWPath) {
        interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
        gateways = Set(path.gateways)
    }
}

@MainActor
final class ConnectionNetworkMonitor<Route: Equatable> {
    private let changed: (Bool) -> Void
    private var route: Route?
    private var reported = false
    private var stopped = false
    private var monitor: NWPathMonitor?

    init(changed: @escaping (Bool) -> Void) {
        self.changed = changed
    }

    func update(availableRoute: Route?) {
        guard !stopped, !reported || route != availableRoute else { return }
        reported = true
        route = availableRoute
        changed(availableRoute != nil)
    }

    func stop() {
        stopped = true
        monitor?.cancel()
        monitor = nil
    }

    deinit { monitor?.cancel() }
}

extension ConnectionNetworkMonitor where Route == DefaultNetworkRoute {
    static func system(changed: @escaping (Bool) -> Void) -> ConnectionNetworkMonitor {
        let observer = ConnectionNetworkMonitor(changed: changed)
        let monitor = NWPathMonitor()
        observer.monitor = monitor
        monitor.pathUpdateHandler = { [weak observer] path in
            // Network.framework delivers in order on the queue supplied to start.
            MainActor.assumeIsolated {
                observer?.update(availableRoute: path.status == .satisfied ? DefaultNetworkRoute(path) : nil)
            }
        }
        monitor.start(queue: .main)
        return observer
    }
}
