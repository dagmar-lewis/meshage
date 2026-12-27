import Foundation
import MeshCore
import RelayCore

#if canImport(Darwin)
import Darwin
#endif

/// `--node` mode (or `MESHAGE_NODE=1`): run this binary as a personal,
/// headless, always-on node — the ONE relay image with sensible home-box
/// defaults, printing the URL + invite a phone needs to connect. A phone that
/// is offline (or off) still has an inbox here; nothing else on the network is
/// required.
enum NodeMode {
    static var isEnabled: Bool {
        CommandLine.arguments.contains("--node")
            || ProcessInfo.processInfo.environment["MESHAGE_NODE"] == "1"
    }

    /// Fill in the home-box defaults that no operator should have to type.
    /// Explicit `RELAY_*` environment variables always win.
    static func applyDefaults(_ config: inout RelayConfig) {
        let env = ProcessInfo.processInfo.environment
        if env["RELAY_DATA_DIR"].nonEmpty == nil {
            config.dataDir = defaultDataDir()
        }
        if env["RELAY_PUBLIC_URL"].nonEmpty == nil {
            config.publicURL = "http://\(lanAddress() ?? "127.0.0.1"):\(config.port)"
        }
    }

    static func defaultDataDir() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".meshage-node/data", isDirectory: true).path
    }

    /// Print everything the operator needs to point their phone at this node.
    static func printBanner(services: RelayServices) {
        let config = services.config
        let publicURL = config.effectivePublicURL
        let fingerprint = services.identity?.publicBundle.displayFingerprint ?? "unsigned"
        let invite = CardCodec.relayInvitePayload(for: publicURL)
        let lan = lanAddress()

        var lines: [String] = []
        lines.append("")
        lines.append("  Meshage always-on node")
        lines.append("  ───────────────────────────────────────────────────────")
        lines.append("  Relay URL      \(publicURL)")
        if let lan, let publicHost = config.publicHost, lan != publicHost {
            lines.append("  LAN address    http://\(lan):\(config.port)")
        }
        lines.append("  Health         \(publicURL)/health")
        lines.append("  Data           \(config.dataDir)")
        lines.append("  Identity       \(fingerprint)")
        lines.append("  Relay invite   \(invite)")
        lines.append("  ───────────────────────────────────────────────────────")
        lines.append("  On your phone: Add contact → scan the QR shown in Settings →")
        lines.append("  Relay → Share this relay (or paste the invite above).")
        lines.append("  Keep this process running (systemd, launchd, Docker --restart).")
        lines.append("")
        print(lines.joined(separator: "\n"))
        fflush(stdout)
    }

    /// First private IPv4 address of an up, non-loopback interface, if any.
    static func lanAddress() -> String? {
        #if canImport(Darwin)
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let sockaddr = current.pointee.ifa_addr,
               sockaddr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    sockaddr, socklen_t(sockaddr.pointee.sa_len),
                    &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
                ) == 0 {
                    let ip = String(cString: host)
                    if ip.hasPrefix("10.") || ip.hasPrefix("192.168.")
                        || ip.hasPrefix("172.") || ip.hasPrefix("100.") {
                        address = ip
                        break
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }
        return address
        #else
        return nil
        #endif
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        flatMap { $0.isEmpty ? nil : $0 }
    }
}
