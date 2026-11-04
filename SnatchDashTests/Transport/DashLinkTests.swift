import Darwin
import Testing
@testable import SnatchDash

struct DashLinkTests {
    @Test func computesDirectedBroadcastForNonOctetMask() throws {
        let link = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 7,
            address: "192.168.50.18",
            netmask: "255.255.255.240"
        )

        #expect(link.broadcast == "192.168.50.31")
        #expect(link.contains(address: "192.168.50.17"))
        #expect(link.contains(address: "192.168.50.30"))
        #expect(!link.contains(address: "192.168.50.33"))
        #expect(!link.contains(address: "not-an-address"))
    }

    @Test func validatesSuppliedBroadcast() throws {
        let link = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 3,
            address: "10.42.3.9",
            netmask: "255.255.254.0",
            broadcast: "10.42.3.255"
        )
        #expect(link.broadcast == "10.42.3.255")

        #expect(throws: DashLinkError.self) {
            try DashLink(
                ssid: "dash",
                interfaceName: "test0",
                interfaceIndex: 3,
                address: "10.42.3.9",
                netmask: "255.255.254.0",
                broadcast: "10.42.2.255"
            )
        }
    }

    @Test(arguments: ["255.255.255.254", "255.255.255.255"])
    func rejectsSubnetsWithoutUsableBroadcast(netmask: String) {
        #expect(throws: DashLinkError.self) {
            try DashLink(
                ssid: "dash",
                interfaceName: "test0",
                interfaceIndex: 2,
                address: "10.1.2.4",
                netmask: netmask
            )
        }
    }

    @Test func rejectsLinkLocalAndInvalidAddressing() {
        #expect(throws: DashLinkError.self) {
            try DashLink(
                ssid: "dash",
                interfaceName: "test0",
                interfaceIndex: 2,
                address: "169.254.8.2",
                netmask: "255.255.0.0"
            )
        }
        #expect(throws: DashLinkError.self) {
            try DashLink(
                ssid: "dash",
                interfaceName: "test0",
                interfaceIndex: 2,
                address: "10.1.2.3",
                netmask: "255.0.255.0"
            )
        }
        #expect(throws: DashLinkError.self) {
            try DashLink(
                ssid: "dash",
                interfaceName: "test0",
                interfaceIndex: 2,
                address: "not-ipv4",
                netmask: "255.255.255.0"
            )
        }
    }

    @Test func discoveryDoesNotFallBackToAnotherInterface() {
        let missingName = "missing-\(getpid())"
        #expect(throws: DashLinkError.self) {
            try DashLink.discover(interfaceName: missingName, ssid: "dash")
        }
    }

    @Test func linksAreImmutableAddressingSnapshots() throws {
        let first = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 4,
            address: "172.20.10.2",
            netmask: "255.255.255.240"
        )
        let replacement = try DashLink(
            ssid: "dash",
            interfaceName: "test1",
            interfaceIndex: 5,
            address: "192.168.50.3",
            netmask: "255.255.255.0"
        )

        #expect(first.broadcast == "172.20.10.15")
        #expect(first.interfaceIndex == 4)
        #expect(replacement.broadcast == "192.168.50.255")
        #expect(replacement.interfaceIndex == 5)
        #expect(first != replacement)
    }
}
