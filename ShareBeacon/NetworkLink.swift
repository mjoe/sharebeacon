import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

/// The kind of interface the route to a share's host leaves the Mac through.
enum NetworkLinkKind: String, Sendable {
    case wired
    case wifi
    case tunnel
    case other
}

/// The local interface macOS routes a share's traffic through.
struct NetworkLink: Equatable, Sendable {
    let interfaceName: String
    let kind: NetworkLinkKind
    /// Link speed reported by the interface, or 0 when it reports none.
    let bitsPerSecond: UInt64

    var label: String {
        switch kind {
        case .wired:
            guard let speed = Self.speedLabel(bitsPerSecond) else { return "Ethernet" }
            return "Ethernet \(speed)"
        case .wifi:
            guard let speed = Self.speedLabel(bitsPerSecond) else { return "Wi-Fi" }
            return "Wi-Fi \(speed)"
        case .tunnel:
            return "VPN"
        case .other:
            return interfaceName
        }
    }

    var symbolName: String {
        switch kind {
        case .wired: return "cable.connector"
        case .wifi: return "wifi"
        case .tunnel: return "lock.shield"
        case .other: return "network"
        }
    }

    /// The link speed in a few characters, such as 2.5G or 10G, for the badge.
    var shortSpeed: String? {
        guard bitsPerSecond > 0 else { return nil }
        let gigabits = Double(bitsPerSecond) / 1_000_000_000
        if gigabits >= 1 {
            return "\(Self.trimmed(gigabits))G"
        }
        return "\(bitsPerSecond / 1_000_000)M"
    }

    private static func trimmed(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }

    static func speedLabel(_ bitsPerSecond: UInt64) -> String? {
        guard bitsPerSecond > 0 else { return nil }
        let gigabits = Double(bitsPerSecond) / 1_000_000_000
        if gigabits >= 1 {
            return "\(trimmed(gigabits)) Gb/s"
        }
        return "\(bitsPerSecond / 1_000_000) Mb/s"
    }

    /// Classifies an interface from its BSD name, its System Configuration
    /// type and, for a bridge, its display name.
    static func kind(
        interfaceName: String,
        systemType: String?,
        displayName: String? = nil
    ) -> NetworkLinkKind {
        let tunnelPrefixes = ["utun", "ipsec", "ppp", "tun", "tap", "wg"]
        if tunnelPrefixes.contains(where: interfaceName.hasPrefix) {
            return .tunnel
        }
        switch systemType {
        case "IEEE80211": return .wifi
        case "Ethernet": return .wired
        case "Bridge" where displayName?.contains("Thunderbolt") == true:
            // Thunderbolt Bridge is a cable like any other. It arrives as a
            // bridge over the Thunderbolt ports instead of as an Ethernet
            // adapter of its own, so the bridge itself is the wired link.
            return .wired
        default: return .other
        }
    }
}

/// Which link a share is expected to use. A share that expects a wired link is
/// flagged when macOS routes it through anything else.
enum LinkExpectation: String, Codable, CaseIterable, Sendable {
    case any
    case wired

    /// An unknown link is never flagged, because nothing can be said about it.
    func isSatisfied(by link: NetworkLink?) -> Bool {
        guard self == .wired, let link else { return true }
        return link.kind == .wired
    }
}

protocol NetworkLinkResolving: Sendable {
    func link(toHost host: String) -> NetworkLink?
    func link(forInterface name: String) -> NetworkLink?
    /// Up wired interfaces with an IPv4 address, for checking whether a host
    /// would answer over a cable the routing table does not prefer.
    func wiredIPv4Interfaces() -> [(interfaceName: String, ipv4Address: String)]
    /// Whether `host:port` answers a TCP connect bound to a local IPv4 address.
    func canReach(host: String, port: UInt16, fromIPv4Address: String, timeout: TimeInterval) -> Bool
}

/// Whether it is worth probing for a cable path. The session runs over
/// something else and a new connection would not take a cable either, so
/// the usual cable hint cannot fire.
enum CableReachability {
    static func shouldProbe(link: NetworkLink?, preferred: NetworkLink?) -> Bool {
        guard let link, link.kind != .wired else { return false }
        return preferred?.kind != .wired
    }
}

/// Asks the routing table which interface reaches a host.
///
/// Connecting a UDP socket sends nothing; it only makes the kernel pick a route
/// and a source address, which then names the interface SMB uses as well.
struct SystemNetworkLinkResolver: NetworkLinkResolving {
    func link(toHost host: String) -> NetworkLink? {
        guard let localAddress = Self.sourceAddress(toHost: host),
              let interface = Self.interface(owning: localAddress)
        else { return nil }
        return Self.link(interfaceName: interface.name, baudRate: interface.bitsPerSecond)
    }

    func link(forInterface name: String) -> NetworkLink? {
        guard let speed = Self.linkSpeeds()[name] else { return nil }
        return Self.link(interfaceName: name, baudRate: speed)
    }

    func wiredIPv4Interfaces() -> [(interfaceName: String, ipv4Address: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }

        let systems = Self.systemInterfaces()
        var result: [(interfaceName: String, ipv4Address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = list
        while let current = cursor {
            cursor = current.pointee.ifa_next
            guard let socketAddress = current.pointee.ifa_addr,
                  Int32(socketAddress.pointee.sa_family) == AF_INET
            else { continue }
            let name = String(cString: current.pointee.ifa_name)
            var storage = sockaddr_storage()
            memcpy(&storage, socketAddress, Int(socketAddress.pointee.sa_len))
            guard let address = Self.ipv4String(&storage), address != "127.0.0.1" else { continue }
            let system = systems[name]
            let kind = NetworkLink.kind(
                interfaceName: name,
                systemType: system?.type,
                displayName: system?.displayName
            )
            if kind == .wired {
                result.append((interfaceName: name, ipv4Address: address))
            }
        }
        return result.sorted { $0.interfaceName < $1.interfaceName }
    }

    func canReach(host: String, port: UInt16, fromIPv4Address: String, timeout: TimeInterval) -> Bool {
        guard let destination = Self.ipv4SocketAddress(host: host, port: port),
              var source = Self.ipv4SocketAddress(host: fromIPv4Address, port: 0)
        else { return false }

        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }

        let bound = withUnsafePointer(to: &source) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return false }

        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0 else { return false }
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)

        var target = destination
        let connected = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        guard poll(&request, 1, Int32(timeout * 1_000)) > 0 else { return false }

        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return false }
        return error == 0
    }

    private static func ipv4String(_ storage: UnsafeMutablePointer<sockaddr_storage>) -> String? {
        var address = storage.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func ipv4SocketAddress(host: String, port: UInt16) -> sockaddr_in? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }
        guard let address = result.pointee.ai_addr else { return nil }

        var socketAddress = sockaddr_in()
        let count = min(Int(result.pointee.ai_addrlen), MemoryLayout<sockaddr_in>.size)
        memcpy(&socketAddress, address, count)
        socketAddress.sin_port = port.bigEndian
        return socketAddress
    }

    private static func link(interfaceName: String, baudRate: UInt64) -> NetworkLink {
        let system = systemInterfaces()[interfaceName]
        let kind = NetworkLink.kind(
            interfaceName: interfaceName,
            systemType: system?.type,
            displayName: system?.displayName
        )
        let bitsPerSecond: UInt64
        if kind == .wifi {
            // Wi-Fi reports no fixed baud rate, so the current transmit rate stands in.
            bitsPerSecond = wifiTransmitRate(interfaceName: interfaceName)
        } else {
            bitsPerSecond = mediaSpeed(interfaceName: interfaceName)
                ?? usableBaudRate(baudRate)
        }
        return NetworkLink(interfaceName: interfaceName, kind: kind, bitsPerSecond: bitsPerSecond)
    }

    /// The negotiated speed of an interface.
    ///
    /// `ifi_baudrate` is 0xFFFFFFFF on an interface whose speed macOS does not
    /// expose, which a 10Gbase-T port does. Dividing that value by a billion
    /// made a 10 Gb link read as "4.3G", so the media word is asked instead.
    private static func mediaSpeed(interfaceName: String) -> UInt64? {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var request = ifmediareq()
        withUnsafeMutablePointer(to: &request.ifm_name) { name in
            name.withMemoryRebound(to: CChar.self, capacity: Int(IFNAMSIZ)) { buffer in
                _ = strlcpy(buffer, interfaceName, Int(IFNAMSIZ))
            }
        }
        // SIOCGIFMEDIA is not imported because its macro spelling embeds a
        // structure; 3224135992 is `_IOWR('i', 56, struct ifmediareq)`.
        guard ioctl(descriptor, 3_224_135_992, &request) == 0,
              request.ifm_status & IFM_AVALID != 0
        else { return nil }

        // IFM_TMASK from net/if_media.h.
        return speed(forMediaSubtype: request.ifm_active & 0x000f_001f)
    }

    /// A baud rate of 0xFFFFFFFF means "not reported", not 4.3 Gb/s.
    static func usableBaudRate(_ value: UInt64) -> UInt64 {
        value == UInt64(UInt32.max) ? 0 : value
    }

    /// Maps a media subtype from net/if_media.h to bits per second.
    static func speed(forMediaSubtype subtype: Int32) -> UInt64? {
        let megabits: UInt64
        switch subtype {
        case 3, 4, 5, 12, 13:
            megabits = 10
        case 6, 7, 8, 9, 10:
            megabits = 100
        case 11, 14, 15, 16, 24, 25:
            megabits = 1_000
        case 22:
            megabits = 2_500
        case 23:
            megabits = 5_000
        case 18, 19, 20, 21, 26, 33, 34, 35:
            megabits = 10_000
        case 37, 38, 43, 44, 45, 72, 73, 74:
            megabits = 40_000
        case 47, 48, 49, 50, 89, 90, 91:
            megabits = 100_000
        default:
            return nil
        }
        return megabits * 1_000_000
    }

    private static func sourceAddress(toHost host: String) -> Data? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "445", &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }

        var cursor: UnsafeMutablePointer<addrinfo>? = result
        while let current = cursor {
            cursor = current.pointee.ai_next
            let info = current.pointee
            guard let address = info.ai_addr else { continue }
            let descriptor = socket(info.ai_family, SOCK_DGRAM, IPPROTO_UDP)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            guard connect(descriptor, address, info.ai_addrlen) == 0 else { continue }

            var local = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let named = withUnsafeMutablePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(descriptor, $0, &length)
                }
            }
            guard named == 0 else { continue }
            if let bytes = addressBytes(&local) {
                return bytes
            }
        }
        return nil
    }

    private static func addressBytes(_ storage: UnsafeMutablePointer<sockaddr_storage>) -> Data? {
        switch Int32(storage.pointee.ss_family) {
        case AF_INET:
            return storage.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) }
            }
        case AF_INET6:
            return storage.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) }
            }
        default:
            return nil
        }
    }

    private static func interface(owning address: Data) -> (name: String, bitsPerSecond: UInt64)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return nil }
        defer { freeifaddrs(list) }

        var owner: String?
        var speeds: [String: UInt64] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = list
        while let current = cursor {
            cursor = current.pointee.ifa_next
            guard let socketAddress = current.pointee.ifa_addr else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let family = Int32(socketAddress.pointee.sa_family)
            if family == AF_LINK, let data = current.pointee.ifa_data {
                let linkData = data.assumingMemoryBound(to: if_data.self).pointee
                speeds[name] = UInt64(linkData.ifi_baudrate)
            } else if owner == nil, family == AF_INET || family == AF_INET6 {
                var storage = sockaddr_storage()
                memcpy(&storage, socketAddress, Int(socketAddress.pointee.sa_len))
                if addressBytes(&storage) == address {
                    owner = name
                }
            }
        }
        guard let owner else { return nil }
        return (owner, speeds[owner] ?? 0)
    }

    private static func linkSpeeds() -> [String: UInt64] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [:] }
        defer { freeifaddrs(list) }
        var speeds: [String: UInt64] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = list
        while let current = cursor {
            cursor = current.pointee.ifa_next
            guard let address = current.pointee.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_LINK,
                  let data = current.pointee.ifa_data
            else { continue }
            speeds[String(cString: current.pointee.ifa_name)] =
                UInt64(data.assumingMemoryBound(to: if_data.self).pointee.ifi_baudrate)
        }
        return speeds
    }

    private static func wifiTransmitRate(interfaceName: String) -> UInt64 {
        guard let megabits = CWWiFiClient.shared().interface(withName: interfaceName)?.transmitRate(),
              megabits > 0
        else { return 0 }
        return UInt64(megabits * 1_000_000)
    }

    private static func systemInterfaces() -> [String: (type: String?, displayName: String?)] {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var result: [String: (type: String?, displayName: String?)] = [:]
        for interface in interfaces {
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
            result[name] = (
                SCNetworkInterfaceGetInterfaceType(interface) as String?,
                SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?
            )
        }
        return result
    }
}
