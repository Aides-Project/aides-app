import Darwin
import NIOCore

enum ServiceAddress {
    /// Reject the entire answer if any address crosses the trust boundary. Dial the
    /// numeric result, never hand the name to a second resolver or a proxy.
    static func resolve(_ endpoint: ServiceEndpoint) throws -> SocketAddress {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var info: UnsafeMutablePointer<addrinfo>?
        let name = endpoint.host.contains(":") ? endpoint.host : endpoint.host + "."
        if let literal = try? SocketAddress(ipAddress: endpoint.host, port: endpoint.port) {
            try verify([literal], privateNetwork: endpoint.privateNetwork)
            return literal
        }
        guard getaddrinfo(name, String(endpoint.port), &hints, &info) == 0, let first = info
        else { throw ServiceTransportError.connection }
        defer { freeaddrinfo(first) }
        var addresses = [SocketAddress]()
        while let answer = info?.pointee {
            if let value = address(answer.ai_addr) { addresses.append(value) }
            info = answer.ai_next
        }
        try verify(addresses, privateNetwork: endpoint.privateNetwork)
        guard let result = addresses.first else { throw ServiceTransportError.address }
        return result
    }

    private static func address(_ pointer: UnsafePointer<sockaddr>?) -> SocketAddress? {
        guard let pointer else { return nil }
        switch Int32(pointer.pointee.sa_family) {
        case AF_INET: return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { SocketAddress($0.pointee) }
        case AF_INET6: return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { SocketAddress($0.pointee) }
        default: return nil
        }
    }

    static func verify(_ addresses: [SocketAddress], privateNetwork: Bool) throws {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard !addresses.isEmpty, getifaddrs(&list) == 0, let first = list else { throw ServiceTransportError.address }
        defer { freeifaddrs(first) }
        var local = Set<String>()
        while let interface = list?.pointee {
            if let ip = address(interface.ifa_addr)?.ipAddress { local.insert(ip) }
            list = interface.ifa_next
        }
        for candidate in addresses {
            guard let ip = candidate.ipAddress, !local.contains(ip), permitted(candidate, privateNetwork: privateNetwork)
            else { throw ServiceTransportError.address }
        }
    }

    private static func permitted(_ address: SocketAddress, privateNetwork: Bool) -> Bool {
        switch address {
        case .v4(let ip):
            let n = UInt32(bigEndian: ip.address.sin_addr.s_addr)
            func within(_ network: UInt32, _ bits: Int) -> Bool { (n ^ network) >> (32 - bits) == 0 }
            if privateNetwork {
                return within(0x0a000000, 8) || within(0xac100000, 12) || within(0xc0a80000, 16)
            }
            // Exclude special-use ranges and the Azure platform virtual address.
            return !(within(0, 8) || within(0x0a000000, 8) || within(0x64400000, 10) ||
                     within(0x7f000000, 8) || n == 0xa83f8110 || within(0xa9fe0000, 16) ||
                     within(0xac100000, 12) || within(0xc0000000, 24) || within(0xc0000200, 24) ||
                     within(0xc0586300, 24) || within(0xc0a80000, 16) || within(0xc6120000, 15) ||
                     within(0xc6336400, 24) || within(0xcb007100, 24) || n >= 0xe0000000)
        case .v6(let ip):
            let bytes = withUnsafeBytes(of: ip.address.sin6_addr) { Array($0) }
            guard ip.address.sin6_scope_id == 0 else { return false }
            if privateNetwork {
                return bytes[0] & 0xfe == 0xfc && address.ipAddress != "fd00:ec2::254"
            }
            guard bytes[0] & 0xe0 == 0x20 else { return false }
            return !((bytes.starts(with: [0x20, 1]) && bytes[2] < 2) ||
                     bytes.starts(with: [0x20, 1, 0x0d, 0xb8]) || bytes.starts(with: [0x20, 2]) ||
                     (bytes[0] == 0x3f && bytes[1] & 0xf0 == 0xf0))
        default: return false
        }
    }
}
