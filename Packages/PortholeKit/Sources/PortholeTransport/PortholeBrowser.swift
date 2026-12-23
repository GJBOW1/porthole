import Foundation
import Network
import Synchronization

public struct DiscoveredMac: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(serviceName)|\(fingerprint ?? "")" }
    public var serviceName: String
    public var displayName: String
    public var fingerprint: String?
    public var endpoint: NWEndpoint

    public init(serviceName: String, displayName: String, fingerprint: String?, endpoint: NWEndpoint) {
        self.serviceName = serviceName
        self.displayName = displayName
        self.fingerprint = fingerprint
        self.endpoint = endpoint
    }
}

/// Discovers nearby Porthole hosts advertising `_porthole._tcp` on the local network via Bonjour.
public final class PortholeBrowser: Sendable {
    private let queue = DispatchQueue(label: "com.greggbowen.porthole.browser", qos: .utility)
    private let browserMutex: Mutex<NWBrowser?> = Mutex(nil)
    private let onUpdate: @Sendable ([DiscoveredMac]) -> Void

    public init(onUpdate: @escaping @Sendable ([DiscoveredMac]) -> Void) {
        self.onUpdate = onUpdate
    }

    public func start() {
        stop()
        let params = NWParameters()
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: PortholeListenerConfiguration.bonjourServiceType,
            domain: nil
        )
        let browser = NWBrowser(for: descriptor, using: params)
        let callback = self.onUpdate

        browser.browseResultsChangedHandler = { results, _ in
            var discovered: [DiscoveredMac] = []
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint else { continue }
                var fp: String?
                var display = name
                if case .bonjour(let txt) = result.metadata {
                    let dict = txt.dictionary
                    fp = dict["fp"]
                    if let n = dict["name"], !n.isEmpty {
                        display = n
                    }
                }
                discovered.append(DiscoveredMac(
                    serviceName: name,
                    displayName: display,
                    fingerprint: fp,
                    endpoint: result.endpoint
                ))
            }
            discovered.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            callback(discovered)
        }

        browserMutex.withLock { $0 = browser }
        browser.start(queue: queue)
    }

    public func stop() {
        browserMutex.withLock { browser in
            browser?.browseResultsChangedHandler = nil
            browser?.cancel()
            browser = nil
        }
    }
}
