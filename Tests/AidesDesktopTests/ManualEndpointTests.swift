import Foundation
import Testing
@testable import AidesDesktop

struct ManualEndpointTests {
    @Test func numericTargetsAreFilteredBeforeRequestingAPassword() {
        let special = [
            "0.1.2.3", "100.64.0.1", "100.127.255.255", "127.0.0.1", "168.63.129.16", "169.254.169.254",
            "192.0.0.8", "192.0.2.1", "192.88.99.1", "198.18.0.1", "198.19.255.255", "198.51.100.1",
            "203.0.113.4", "224.0.0.1", "255.255.255.255", "::1", "::ffff:192.168.0.1", "fe80::123",
            "2001::1", "2001:1ff::1", "2001:db8::123", "2002::1", "3fff::1", "fd00:ec2::254"
        ]
        let lan = ["10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.0.1", "fd00:ec2::253", "fc00::1"]
        let publicIPs = ["100.63.255.255", "100.128.0.1", "168.63.129.17", "2001:200::1", "2600::1"]
        for host in special + lan + publicIPs {
            let authority = host.contains(":") ? "[" + host + "]" : host
            for privateNetwork in [false, true] {
                let allowed = privateNetwork ? lan.contains(host) : publicIPs.contains(host)
                let folder = ComponentStorageProfile.validDAVRoot("https://" + authority + "/Docs/", privateNetwork:privateNetwork)
                #expect(folder == allowed, "WebDAV \(host), private \(privateNetwork)")
                for profile in [ComponentMailProfile.imap, .smtp] {
                    let server = ComponentMailProfile.Server(host:host, port:profile.sending ? "465" : "993")
                    let address = profile.endpoint(server, privateNetwork:privateNetwork)
                    #expect((address != nil) == allowed, "\(profile) \(host), private \(privateNetwork)")
                }
            }
        }
    }
}
