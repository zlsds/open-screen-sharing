import Darwin
import XCTest

final class NetworkConfigurationTests: XCTestCase {
    private let home = ComputerAddress(host: "192.168.173.208")
    private let lan = IPv4Subnet(address: 0xc0a8_ad11, netmask: 0xffff_ff00)
    private let away = IPv4Subnet(address: 0xc0a8_0111, netmask: 0xffff_ff00)

    func testAnyLocalSubnetPreservesLAN() {
        let saved = NetworkConfiguration()
        let effective = saved.effectiveConfiguration(for: home) { [self.away, self.lan] }
        XCTAssertEqual(effective, saved)
        XCTAssertEqual(effective.bands, 4)
    }

    func testRoutedPrivateIPv4UsesInternetHDOnlyForCurrentConnection() {
        let saved = NetworkConfiguration(internetBandwidthMbps: 23)
        let effective = saved.effectiveConfiguration(for: home) { [self.away] }
        XCTAssertEqual(effective.quality, .internet)
        XCTAssertTrue(effective.internetHighDefinition)
        XCTAssertTrue(effective.schedulesPresentation)
        XCTAssertFalse(effective.usesCoreDevice)
        XCTAssertEqual(effective.bands, 1)
        XCTAssertEqual(effective.maximumBitrate, 23_000_000)
        XCTAssertEqual(saved.quality, .localNetwork)
        XCTAssertFalse(saved.internetHighDefinition)
        XCTAssertEqual(saved.effectiveConfiguration(for: home) { [self.lan] }, saved)
        XCTAssertEqual(NetworkConfiguration().effectiveConfiguration(for: home) { [] }.maximumBitrate, 15_000_000)
    }

    func testEnumerationFailureAndExplicitInternetSettingsArePreserved() {
        let saved = NetworkConfiguration()
        XCTAssertEqual(saved.effectiveConfiguration(for: home) { nil }, saved)
        for hd in [false, true] {
            let internet = NetworkConfiguration(quality: .internet, internetHighDefinition: hd, internetBandwidthMbps: 23)
            XCTAssertEqual(
                internet.effectiveConfiguration(for: home) {
                    XCTFail("enumerated interfaces for an explicit Internet setting")
                    return []
                }, internet)
        }
    }

    func testOnlyPrivateIPv4LiteralsUseSubnetDetection() {
        let saved = NetworkConfiguration()
        for host in ["10.20.30.40", "172.16.0.1", "172.31.255.254", "192.168.173.208", "[::ffff:192.168.173.208]"] {
            let address = ComputerAddress(host: host)
            XCTAssertEqual(saved.effectiveConfiguration(for: address) { [] }.quality, .internet, host)
        }
        for host in ["172.15.255.254", "172.32.0.1", "100.64.0.1", "127.0.0.1", "169.254.5.8", "fd00::1", "server.local"] {
            let address = ComputerAddress(host: host)
            XCTAssertEqual(
                saved.effectiveConfiguration(for: address) {
                    XCTFail("enumerated interfaces for \(host)")
                    return []
                }, saved, host)
        }
    }

    func testInterfaceFiltering() {
        let active = UInt32(IFF_UP | IFF_RUNNING)
        XCTAssertTrue(IPv4Subnet.isPhysicalInterface("en0", flags: active))
        XCTAssertFalse(IPv4Subnet.isPhysicalInterface("en0", flags: UInt32(IFF_RUNNING)))
        XCTAssertFalse(IPv4Subnet.isPhysicalInterface("en0", flags: UInt32(IFF_UP)))
        XCTAssertFalse(IPv4Subnet.isPhysicalInterface("lo0", flags: active | UInt32(IFF_LOOPBACK)))
        XCTAssertFalse(IPv4Subnet.isPhysicalInterface("gif0", flags: active | UInt32(IFF_POINTOPOINT)))
        for name in ["utun4", "ipsec2", "ppp0"] {
            XCTAssertFalse(IPv4Subnet.isPhysicalInterface(name, flags: active), name)
        }
    }

    func testCompactDarwinNetmask() {
        var mask = sockaddr_in()
        mask.sin_len = 7
        mask.sin_family = sa_family_t(AF_INET)
        mask.sin_addr.s_addr = UInt32(0xffff_ff00).bigEndian
        withUnsafePointer(to: &mask) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(IPv4Subnet.ipv4Value($0, allowsCompactMask: true), 0xffff_ff00)
                XCTAssertNil(IPv4Subnet.ipv4Value($0))
            }
        }
    }
}

