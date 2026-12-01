import Foundation

// MARK: - TXT record parsing (pure, testable on Linux)

/// Parses an NSD/mDNS TXT record's `key=value` pairs. Records are a
/// sequence of length-prefixed strings; keys are case-insensitive.
/// Invalid entries are skipped, never fatal.
public enum CompanionDiscoveryTXT {
    public static func parse(_ records: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in records {
            result[key.lowercased()] = value
        }
        return result
    }

    /// Parses the raw wire format: one byte length prefix per string,
    /// each string `key=value` (or a bare key).
    public static func parse(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var offset = data.startIndex
        while offset < data.endIndex {
            let length = Int(data[offset])
            offset = data.index(after: offset)
            guard length > 0, data.distance(from: offset, to: data.endIndex) >= length else {
                break
            }
            let end = data.index(offset, offsetBy: length)
            let entry = String(decoding: data[offset..<end], as: UTF8.self)
            offset = end
            if let equals = entry.firstIndex(of: "=") {
                let key = entry[..<equals].lowercased()
                let value = String(entry[entry.index(after: equals)...])
                result[key] = value
            } else if !entry.isEmpty {
                result[entry.lowercased()] = ""
            }
        }
        return result
    }

    /// Builds an endpoint from a service name, host, port and TXT record.
    /// Returns nil when the record carries no device id.
    public static func endpoint(
        serviceName: String,
        host: String,
        port: Int,
        txt: [String: String]
    ) -> CompanionEndpoint? {
        let parsed = parse(txt)
        guard let deviceID = parsed["id"], !deviceID.isEmpty else { return nil }
        return CompanionEndpoint(
            host: host,
            port: port,
            deviceID: deviceID,
            model: parsed["model"],
            lastSeen: Date()
        )
    }
}

// MARK: - Stored endpoints (UserDefaults)

/// The endpoint the user last paired with. Stored in UserDefaults so the
/// Mac can wake the phone by direct connect without re-discovering it.
public enum CompanionStoredEndpoint {
    private static let key = "MotoMirror.companion.endpoint"

    public static func load(from defaults: UserDefaults = .standard) -> CompanionEndpoint? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(CompanionEndpoint.self, from: data)
    }

    public static func save(_ endpoint: CompanionEndpoint, to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(endpoint) else { return }
        defaults.set(data, forKey: key)
    }

    public static func clear(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

// MARK: - Discovery

/// Discovers companion phones three ways:
/// 1. mDNS/NSD `_motomirror._tcp` (same LAN) — NetServiceBrowser on macOS.
/// 2. The stored endpoint from the last pairing.
/// 3. Tailscale peers (the existing `TailscaleDiscovery` helper) — a phone
///    on the tailnet answers on its tailnet IP even when it is not on the
///    same LAN.
///
/// On Linux the NetServiceBrowser path is compiled out; the stored endpoint
/// path still works.
public final class CompanionDiscovery: NSObject, @unchecked Sendable {
    public static let serviceType = "_motomirror._tcp"
    public static let serviceDomain = "local."

    private let lock = NSLock()
    private var discovered: [String: CompanionEndpoint] = [:]
    private var onChange: (@Sendable ([CompanionEndpoint]) -> Void)?

    #if os(macOS)
    private var browser: NetServiceBrowser?
    private var resolving: [NetService] = []
    #endif

    public override init() {
        super.init()
    }

    /// Starts browsing for `_motomirror._tcp` services (macOS only).
    /// Delivers the current endpoint list to `onChange` whenever it changes.
    public func start(onChange: @escaping @Sendable ([CompanionEndpoint]) -> Void) {
        lock.lock()
        self.onChange = onChange
        lock.unlock()
        #if os(macOS)
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.includesPeerToPeer = true
        self.browser = browser
        browser.searchForServices(ofType: Self.serviceType, inDomain: Self.serviceDomain)
        #endif
        // The stored endpoint is always available, even without browsing.
        if let stored = CompanionStoredEndpoint.load() {
            addDiscovered(stored)
        }
    }

    public func stop() {
        #if os(macOS)
        browser?.stop()
        browser = nil
        for service in resolving {
            service.stop()
        }
        resolving.removeAll()
        #endif
    }

    /// All endpoints currently known (LAN + stored).
    public func endpoints() -> [CompanionEndpoint] {
        lock.lock()
        defer { lock.unlock() }
        return Array(discovered.values)
    }

    /// Adds an endpoint found out-of-band (for example from a Tailscale
    /// peer scan, or a host the user typed in).
    public func addDiscovered(_ endpoint: CompanionEndpoint) {
        lock.lock()
        if let deviceID = endpoint.deviceID {
            discovered[deviceID] = endpoint
        } else {
            discovered["\(endpoint.host):\(endpoint.port)"] = endpoint
        }
        let endpoints = Array(discovered.values)
        let handler = onChange
        lock.unlock()
        handler?(endpoints)
    }
}

#if os(macOS)
extension CompanionDiscovery: NetServiceBrowserDelegate {
    public func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        service.delegate = self
        resolving.append(service)
        service.resolve(withTimeout: 5)
    }

    public func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        // Removal is best-effort: keep the last-known endpoint (the phone
        // may just have slept) and let the connect path decide liveness.
    }
}

extension CompanionDiscovery: NetServiceDelegate {
    public func netServiceDidResolveAddress(_ sender: NetService) {
        defer {
            resolving.removeAll { $0 === sender }
        }
        guard let host = sender.hostName else { return }
        let txt = sender.txtRecordData().map { CompanionDiscoveryTXT.parse($0) } ?? [:]
        guard let endpoint = CompanionDiscoveryTXT.endpoint(
            serviceName: sender.name,
            host: host,
            port: Int(sender.port),
            txt: txt
        ) else {
            return
        }
        addDiscovered(endpoint)
    }

    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.removeAll { $0 === sender }
    }
}
#endif
