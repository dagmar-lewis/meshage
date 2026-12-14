import MeshCore
import Foundation

/// Bonjour advertise + browse for `lan` mode (PLAN §3): zero-config direct chat
/// on the same Wi-Fi. TXT carries the fingerprint prefix so known contacts can
/// be matched without connecting; NSNetService resolves host/port for dialing.
@MainActor
final class BonjourService: NSObject, ObservableObject {
    static let shared = BonjourService()

    private var advertiser: NetService?
    private var browser: NetServiceBrowser?
    private var resolving: [NetService] = []

    /// LAN endpoints discovered for a fingerprint prefix → full endpoint.
    @Published private(set) var discovered: [String: Endpoint] = [:]

    var onContactDiscovered: ((String, Endpoint) -> Void)?

    // MARK: Advertise

    func startAdvertising(alias: String, fingerprintHex: String, port: Int) {
        stopAdvertising()
        let prefix = String(fingerprintHex.prefix(8))
        let service = NetService(domain: "local.", type: "\(ChatProtocol.bonjourService).", name: "\(alias)~\(prefix)", port: Int32(port))
        let fullFP = fingerprintHex.data(using: .utf8) ?? Data()
        service.setTXTRecord(NetService.data(fromTXTRecord: ["fp": fullFP]))
        service.delegate = self
        advertiser = service
        service.publish()
    }

    func stopAdvertising() {
        advertiser?.stop()
        advertiser = nil
    }

    // MARK: Browse

    func startBrowsing() {
        stopBrowsing()
        let browser = NetServiceBrowser()
        browser.delegate = self
        self.browser = browser
        browser.searchForServices(ofType: "\(ChatProtocol.bonjourService).", inDomain: "local.")
    }

    func stopBrowsing() {
        browser?.stop()
        browser = nil
    }
}

extension BonjourService: NetServiceDelegate, NetServiceBrowserDelegate {
    // Advertiser
    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        // LAN advertising failure is non-fatal (relay still works).
    }

    // Browser
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        // Contact left the LAN — endpoint cache entries are best-effort.
    }

    // Resolver (both sides)
    func netServiceDidResolveAddress(_ sender: NetService) {
        defer { resolving.removeAll { $0 == sender } }

        let txtData = sender.txtRecordData().flatMap { NetService.dictionary(fromTXTRecord: $0) }
        guard let fpData = txtData?["fp"] as? Data,
              let fpHex = String(data: fpData, encoding: .utf8) else { return }

        // First resolved IPv4/IPv6 address.
        guard let address = sender.addresses?.first else { return }
        let endpoint = Self.endpoint(fromAddress: address, fpPrefix: fpHex)
        guard let endpoint else { return }

        let name = sender.name
        let aliasPart = name.split(separator: "~").first.map(String.init) ?? name
        discovered[fpHex] = endpoint

        // Match to a known contact by fingerprint prefix.
        onContactDiscovered?(fpHex, endpoint)
        _ = aliasPart
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.removeAll { $0 == sender }
    }

    /// sockaddr → Endpoint (host string + port). Resolution of the full
    /// fingerprint happens in the dialer via TLS pinning.
    static func endpoint(fromAddress address: Data, fpPrefix: String) -> Endpoint? {
        var host: String?
        var port: Int?
        address.withUnsafeBytes { (pointer: UnsafeRawBufferPointer) in
            guard pointer.count >= MemoryLayout<sockaddr_in>.size else { return }
            let sockaddr = pointer.bindMemory(to: sockaddr_in.self).baseAddress!.pointee
            port = Int(UInt16(bigEndian: sockaddr.sin_port))
            if sockaddr.sin_family == sa_family_t(AF_INET) {
                var inAddr = sockaddr.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &inAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    host = String(cString: buffer)
                }
            }
        }
        guard let h = host, let p = port else { return nil }
        return Endpoint(kind: .lan, host: h, port: p)
    }
}
