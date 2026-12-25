import AidesCore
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
            return try endpoint.select([literal])
        }
        guard getaddrinfo(name, String(endpoint.port), &hints, &info) == 0, let first = info
        else { throw ServiceTransportError.connection }
        defer { freeaddrinfo(first) }
        var addresses = [SocketAddress]()
        while let answer = info?.pointee {
            if let value = address(answer.ai_addr) { addresses.append(value) }
            info = answer.ai_next
        }
        return try endpoint.select(addresses)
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
            return ServiceAddressPolicy.permitsIPv4(n, privateNetwork: privateNetwork)
        case .v6(let ip):
            let bytes = withUnsafeBytes(of: ip.address.sin6_addr) { Array($0) }
            guard ip.address.sin6_scope_id == 0 else { return false }
            return ServiceAddressPolicy.permitsIPv6(bytes, privateNetwork: privateNetwork)
        default: return false
        }
    }
}
